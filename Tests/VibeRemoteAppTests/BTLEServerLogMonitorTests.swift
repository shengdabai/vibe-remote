import Foundation
import XCTest
@testable import VibeRemoteApp
import VibeRemoteCore

final class BTLEServerLogMonitorTests: XCTestCase {
    func testDisconnectCannotClearUnexpectedEOFBeforeNotification() {
        let monitor = BTLEServerLogMonitor(profileInstalled: { true }, makeLogProcess: {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            return process
        })
        let notified = expectation(description: "EOF is still reported after Bluetooth disconnect")
        let delegate = LogDelegate(onStop: { notified.fulfill() })
        monitor.delegate = delegate
        XCTAssertTrue(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        // Keep the main queue's EOF callback pending until after the simulated automatic refresh.
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while monitor.activeGeneration != nil && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertNil(monitor.activeGeneration)
        monitor.stopForDisconnect()
        XCTAssertFalse(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        wait(for: [notified], timeout: 2)
        withExtendedLifetime(delegate) {}
    }

    func testDisconnectBeforeEOFEntersQueueStillBlocksAutoRestartAndNotifiesOnce() {
        let stdinPipe = Pipe()
        let readabilityHit = DispatchSemaphore(value: 0)
        let allowEOFEnqueue = DispatchSemaphore(value: 0)
        var childProcess: Process?
        let monitor = BTLEServerLogMonitor(
            profileInstalled: { true },
            makeLogProcess: {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "read _"]
                process.standardInput = stdinPipe
                childProcess = process
                return process
            },
            beforeReadabilityQueue: {
                readabilityHit.signal()
                allowEOFEnqueue.wait()
            }
        )
        var stopCount = 0
        let notified = expectation(description: "Unexpected stop is reported once")
        let delegate = LogDelegate(onStop: {
            stopCount += 1
            if stopCount == 1 {
                notified.fulfill()
            } else {
                XCTFail("Expected exactly one unexpected-stop callback, got \(stopCount)")
            }
        })
        monitor.delegate = delegate
        XCTAssertTrue(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        XCTAssertNotNil(monitor.activeGeneration)

        // Terminate the child cleanly so it exits while readabilityHandler is held before entering monitor.queue.
        try? stdinPipe.fileHandleForWriting.close()
        childProcess?.waitUntilExit()
        XCTAssertEqual(readabilityHit.wait(timeout: .now() + 2), .success)

        // Bluetooth disconnect runs before the readabilityHandler EOF block reaches monitor.queue.
        monitor.stopForDisconnect()
        allowEOFEnqueue.signal()

        XCTAssertFalse(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        wait(for: [notified], timeout: 2)
        // Drain main queue once more to confirm the late EOF callback does not emit a duplicate notification.
        let drain = expectation(description: "Drain main queue")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { drain.fulfill() }
        wait(for: [drain], timeout: 1)
        XCTAssertEqual(stopCount, 1)
        withExtendedLifetime(delegate) {}
    }

    func testLogGateBlocksRepeatDeviceCommandWhenChildExitsBeforeEOFEntersQueue() {
        let stdinPipe = Pipe()
        let allowEOFEnqueue = DispatchSemaphore(value: 0)
        var childProcess: Process?
        let monitor = BTLEServerLogMonitor(
            profileInstalled: { true },
            makeLogProcess: {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "read _"]
                process.standardInput = stdinPipe
                childProcess = process
                return process
            },
            beforeReadabilityQueue: {
                allowEOFEnqueue.wait()
            }
        )
        let delegate = LogDelegate(onStop: {})
        monitor.delegate = delegate
        XCTAssertTrue(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        guard let gen = monitor.activeGeneration else {
            allowEOFEnqueue.signal()
            return XCTFail("Expected active log generation")
        }

        var now: TimeInterval = 100
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .logCompatibility
        policy.logRecoveryLayerBOptIn = true
        policy.deviceControlAvailable = true
        _ = policy.setWorkMode(.homeVoice)
        _ = policy.setControlTarget(.device(id: "tv", name: "客厅电视", kind: "android"))

        let fsm = GestureStateMachine(clock: { now })
        fsm.repeatEnabled = true

        var emittedEffects: [PolicyEffect] = []
        var clearedCount = 0
        let gate = LogGestureGate(monitor: monitor) {
            clearedCount += 1
            fsm.clearActivePresses(source: .btleServerLog)
            policy.clearHeldBindings(for: .btleServerLog)
        }

        for ev in fsm.applySnapshot([.up], source: .btleServerLog, eventTimestamp: now) {
            XCTAssertTrue(gate.dispatch(ev, isLogTier: true, expectedGeneration: gen) { event in
                emittedEffects.append(contentsOf: policy.handleGesture(event).effects)
            })
        }

        now += 0.5
        let tickEvents = fsm.tick()
        XCTAssertEqual(tickEvents.count, 1)

        // Child exits right before the repeatTick is committed; EOF is still blocked before monitor.queue.
        try? stdinPipe.fileHandleForWriting.close()
        childProcess?.waitUntilExit()

        for ev in tickEvents {
            XCTAssertFalse(gate.dispatch(ev, isLogTier: true, expectedGeneration: gen) { event in
                emittedEffects.append(contentsOf: policy.handleGesture(event).effects)
            })
        }
        allowEOFEnqueue.signal()

        XCTAssertEqual(clearedCount, 1)
        XCTAssertFalse(emittedEffects.contains {
            if case .deviceControl = $0 { return true }
            return false
        })
        now += 0.5
        XCTAssertTrue(fsm.tick().isEmpty)
        monitor.stop()
        withExtendedLifetime(delegate) {}
    }

    func testLogStopDuringOKReleaseClearsDirectConfirmBindingAndUnpins() {
        let stdinPipe = Pipe()
        var childProcess: Process?
        let monitor = BTLEServerLogMonitor(
            profileInstalled: { true },
            makeLogProcess: {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "read _"]
                process.standardInput = stdinPipe
                childProcess = process
                return process
            }
        )
        let delegate = LogDelegate(onStop: {})
        monitor.delegate = delegate
        XCTAssertTrue(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        guard let gen = monitor.activeGeneration else {
            return XCTFail("Expected active log generation")
        }

        var now: TimeInterval = 200
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .logCompatibility
        policy.logRecoveryLayerBOptIn = true
        policy.accessibilityTrusted = true
        policy.allowAllRemoteApprovals = true
        policy.strictSafetyMode = false
        _ = policy.setWorkMode(.codingOnly)
        let target = TargetSnapshot(
            bundleID: "com.apple.Terminal",
            pid: 42,
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: false,
            isTerminalInput: true,
            appDisplayName: "Terminal",
            windowID: 7
        )
        _ = policy.updateTarget(target, runningBundleIDs: ["com.apple.Terminal"])

        let fsm = GestureStateMachine(clock: { now })
        var directOKPinned = false
        var emittedEffects: [PolicyEffect] = []

        func commit(_ ev: GestureEvent) {
            let res = policy.handleGesture(ev)
            if case .down(let btn, _, _) = ev, btn == .ok, policy.hasActiveDirectConfirmHold {
                directOKPinned = true
            }
            emittedEffects.append(contentsOf: res.effects)
            if !policy.hasActiveDirectConfirmHold {
                directOKPinned = false
            }
        }

        let gate = LogGestureGate(monitor: monitor) {
            fsm.clearActivePresses(source: .btleServerLog)
            policy.clearHeldBindings(for: .btleServerLog)
            if !policy.hasActiveDirectConfirmHold {
                directOKPinned = false
            }
        }

        for ev in fsm.applySnapshot([.ok], source: .btleServerLog, eventTimestamp: now) {
            XCTAssertTrue(gate.dispatch(ev, isLogTier: true, expectedGeneration: gen, commit: commit))
        }
        XCTAssertTrue(policy.hasActiveDirectConfirmHold)
        XCTAssertTrue(directOKPinned)

        now += 0.85
        for ev in fsm.tick() {
            XCTAssertTrue(gate.dispatch(ev, isLogTier: true, expectedGeneration: gen, commit: commit))
        }
        XCTAssertTrue(policy.isApprovalHoldReady)

        // FSM removes .ok on release, then log monitor stops before the release event is dispatched.
        now += 0.05
        let releaseEvents = fsm.applySnapshot([], source: .btleServerLog, eventTimestamp: now)
        XCTAssertFalse(releaseEvents.isEmpty)

        try? stdinPipe.fileHandleForWriting.close()
        childProcess?.waitUntilExit()

        for ev in releaseEvents {
            XCTAssertFalse(gate.dispatch(ev, isLogTier: true, expectedGeneration: gen, commit: commit))
        }

        XCTAssertFalse(policy.hasActiveDirectConfirmHold)
        XCTAssertFalse(policy.isApprovalHoldReady)
        XCTAssertFalse(directOKPinned)
        XCTAssertFalse(emittedEffects.contains {
            if case .sendConfirmReturn = $0 { return true }
            return false
        })
        monitor.stop()
        withExtendedLifetime(delegate) {}
    }

    private final class LogDelegate: BTLEServerLogMonitorDelegate {
        let onStop: () -> Void
        init(onStop: @escaping () -> Void) { self.onStop = onStop }
        func logMonitorDidStopUnexpectedly() { onStop() }
        func logMonitorDidPauseRedacted() { XCTFail("Expected EOF without a redaction") }
        func logMonitorDidDecodeButtons(_ buttons: Set<RemoteButton>, peripheralUUID: String) {
            XCTFail("The test child emits no button data")
        }
    }
}
