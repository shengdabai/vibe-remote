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
            fsm.invalidateActivePresses(source: .btleServerLog)
            policy.clearHeldBindings(for: .btleServerLog)
        }

        for ev in fsm.applySnapshot([.up], source: .btleServerLog, eventTimestamp: now) {
            let effects = gate.dispatch(ev, isLogTier: true, expectedGeneration: gen) { event in
                policy.handleGesture(event).effects
            }
            XCTAssertNotNil(effects)
            emittedEffects.append(contentsOf: effects ?? [])
        }

        now += 0.5
        let tickEvents = fsm.tick()
        XCTAssertEqual(tickEvents.count, 1)

        // Child exits right before the repeatTick is committed; EOF is still blocked before monitor.queue.
        try? stdinPipe.fileHandleForWriting.close()
        childProcess?.waitUntilExit()

        for ev in tickEvents {
            let effects = gate.dispatch(ev, isLogTier: true, expectedGeneration: gen) { event in
                policy.handleGesture(event).effects
            }
            XCTAssertNil(effects)
            emittedEffects.append(contentsOf: effects ?? [])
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

        func evaluate(_ ev: GestureEvent) -> [PolicyEffect] {
            let res = policy.handleGesture(ev)
            if case .down(let btn, _, _) = ev, btn == .ok, policy.hasActiveDirectConfirmHold {
                directOKPinned = true
            }
            if !policy.hasActiveDirectConfirmHold {
                directOKPinned = false
            }
            return res.effects
        }

        let gate = LogGestureGate(monitor: monitor) {
            fsm.invalidateActivePresses(source: .btleServerLog)
            policy.clearHeldBindings(for: .btleServerLog)
            if !policy.hasActiveDirectConfirmHold {
                directOKPinned = false
            }
        }

        for ev in fsm.applySnapshot([.ok], source: .btleServerLog, eventTimestamp: now) {
            let effects = gate.dispatch(ev, isLogTier: true, expectedGeneration: gen, commit: evaluate)
            XCTAssertNotNil(effects)
            emittedEffects.append(contentsOf: effects ?? [])
        }
        XCTAssertTrue(policy.hasActiveDirectConfirmHold)
        XCTAssertTrue(directOKPinned)

        now += 0.85
        for ev in fsm.tick() {
            let effects = gate.dispatch(ev, isLogTier: true, expectedGeneration: gen, commit: evaluate)
            XCTAssertNotNil(effects)
            emittedEffects.append(contentsOf: effects ?? [])
        }
        XCTAssertTrue(policy.isApprovalHoldReady)

        // FSM removes .ok on release, then log monitor stops before the release event is dispatched.
        now += 0.05
        let releaseEvents = fsm.applySnapshot([], source: .btleServerLog, eventTimestamp: now)
        XCTAssertFalse(releaseEvents.isEmpty)

        try? stdinPipe.fileHandleForWriting.close()
        childProcess?.waitUntilExit()

        for ev in releaseEvents {
            let effects = gate.dispatch(ev, isLogTier: true, expectedGeneration: gen, commit: evaluate)
            XCTAssertNil(effects)
            emittedEffects.append(contentsOf: effects ?? [])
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

    func testHeldOKAcrossLogDisconnectAndReconnectCannotBecomeFreshConfirmUntilReleased() {
        var now: TimeInterval = 300
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .logCompatibility
        policy.logRecoveryLayerBOptIn = true
        policy.accessibilityTrusted = true
        policy.allowAllRemoteApprovals = true
        policy.strictSafetyMode = false
        _ = policy.setWorkMode(.codingOnly)
        let target = TargetSnapshot(
            bundleID: "com.apple.Terminal",
            pid: 99,
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: false,
            isTerminalInput: true,
            appDisplayName: "Terminal",
            windowID: 12
        )
        _ = policy.updateTarget(target, runningBundleIDs: ["com.apple.Terminal"])

        let fsm = GestureStateMachine(clock: { now })
        for ev in fsm.applySnapshot([.ok], source: .btleServerLog, eventTimestamp: now) {
            _ = policy.handleGesture(ev)
        }
        XCTAssertTrue(policy.hasActiveDirectConfirmHold)

        // Simulate disconnect / log restart while OK remains physically held.
        fsm.invalidateActivePresses(source: .btleServerLog)
        policy.clearHeldBindings(for: .btleServerLog)
        XCTAssertFalse(policy.hasActiveDirectConfirmHold)

        // Reconnected log stream emits a snapshot with OK still held.
        now += 0.1
        let heldAgain = fsm.applySnapshot([.ok], source: .btleServerLog, eventTimestamp: now)
        XCTAssertTrue(heldAgain.isEmpty)
        XCTAssertFalse(policy.hasActiveDirectConfirmHold)

        // Holding past 0.8s AND past the 10s ordinary stuck-key timeout AND past the 30ms debounce window
        // must STILL stay suppressed until released.
        now += 15.0
        _ = fsm.tick()
        now += 0.5
        let heldAfterTimeout = fsm.applySnapshot([.ok], source: .btleServerLog, eventTimestamp: now)
        XCTAssertTrue(heldAfterTimeout.isEmpty)
        XCTAssertFalse(policy.hasActiveDirectConfirmHold)

        now += 1.0
        XCTAssertTrue(fsm.tick().isEmpty)
        var releaseEffects: [PolicyEffect] = []
        for ev in fsm.applySnapshot([], source: .btleServerLog, eventTimestamp: now) {
            releaseEffects.append(contentsOf: policy.handleGesture(ev).effects)
        }
        XCTAssertFalse(releaseEffects.contains {
            if case .sendConfirmReturn = $0 { return true }
            return false
        })

        // Reverse order: 10s ordinary hold timeout happens FIRST, THEN disconnect occurs, THEN reconnect past debounce.
        now += 0.2
        _ = fsm.applySnapshot([.back], source: .btleServerLog, eventTimestamp: now)
        now += 12.0
        _ = fsm.tick() // removes .back from activePresses via maxOrdinaryHoldSeconds
        fsm.invalidateActivePresses(source: .btleServerLog) // must still suppress .back from physicalPressed
        now += 0.5 // well outside 30ms debounce window
        let backHeldAfterReconnect = fsm.applySnapshot([.back], source: .btleServerLog, eventTimestamp: now)
        XCTAssertTrue(backHeldAfterReconnect.isEmpty)
        now += 1.0
        XCTAssertTrue(fsm.tick().isEmpty)
        var backReleaseEffects: [PolicyEffect] = []
        for ev in fsm.applySnapshot([], source: .btleServerLog, eventTimestamp: now) {
            backReleaseEffects.append(contentsOf: policy.handleGesture(ev).effects)
        }
        XCTAssertFalse(backReleaseEffects.contains {
            if case .sendCtrlC = $0 { return true }
            return false
        })

        // After an explicit release, a fresh OK long-press keeps direct-ok pinned until sendConfirmReturn executes.
        now += 0.1
        var directOKPinned = false
        var confirmedWithValidPin = false
        for ev in fsm.applySnapshot([.ok], source: .btleServerLog, eventTimestamp: now) {
            _ = policy.handleGesture(ev)
            if case .down(let btn, _, _) = ev, btn == .ok, policy.hasActiveDirectConfirmHold {
                directOKPinned = true
            }
        }
        XCTAssertTrue(directOKPinned)
        now += 0.85
        for ev in fsm.tick() {
            _ = policy.handleGesture(ev)
        }
        XCTAssertTrue(policy.isApprovalHoldReady)
        now += 0.05
        for ev in fsm.applySnapshot([], source: .btleServerLog, eventTimestamp: now) {
            // Mirrors evaluateGestureWithPin -> commitGestureEffects: unpin runs AFTER effects execute.
            let effects = policy.handleGesture(ev).effects
            for eff in effects {
                if case .sendConfirmReturn = eff {
                    XCTAssertTrue(directOKPinned, "direct-ok must remain pinned while sendConfirmReturn executes")
                    confirmedWithValidPin = true
                    directOKPinned = false
                }
            }
            if !policy.hasActiveDirectConfirmHold {
                directOKPinned = false
            }
        }
        XCTAssertTrue(confirmedWithValidPin)
        XCTAssertFalse(directOKPinned)
    }

    func testOverlappingDeviceCommandsWithLogLaunchGateDoNotDeadlockAndInvokeGate() throws {
        let stdinPipe = Pipe()
        let monitor = BTLEServerLogMonitor(
            profileInstalled: { true },
            makeLogProcess: {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "read _"]
                process.standardInput = stdinPipe
                return process
            }
        )
        let delegate = LogDelegate(onStop: {})
        monitor.delegate = delegate
        XCTAssertTrue(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        guard let gen = monitor.activeGeneration else {
            return XCTFail("Expected active log generation")
        }

        // Side-effect-free stub worker that never reads or writes user device config.
        let stubURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibe-stub-\(UUID().uuidString).py")
        try """
        import json, sys, time
        if "slow" in sys.argv:
            time.sleep(3.0)
        print(json.dumps({'ok': True, 'speech': 'stub-ok'}))
        """
            .write(to: stubURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: stubURL) }

        let client = DeviceControlClient(scriptPathOverride: stubURL.path)
        let done = expectation(description: "Overlapping device commands finish without deadlocking")
        done.expectedFulfillmentCount = 6
        let countLock = NSLock()
        var gateCalls = 0
        var okResults = 0
        let firstGateEntered = DispatchSemaphore(value: 0)
        let launchGate: @Sendable (@escaping () -> Bool) -> Bool = { launch in
            monitor.performIfActive(expectedGeneration: gen) {
                let isFirst: Bool = countLock.withLock {
                    gateCalls += 1
                    return gateCalls == 1
                }
                if isFirst { firstGateEntered.signal() }
                return launch()
            } ?? false
        }
        // Enqueue overlapping commands OUTSIDE monitor.queue while concurrently querying monitor state.
        for i in 0..<6 {
            client.executeCommand("stub:noop", logGeneration: gen, launchGate: launchGate) { res in
                if res.ok { countLock.withLock { okResults += 1 } }
                done.fulfill()
            }
            if i == 1 {
                _ = firstGateEntered.wait(timeout: .now() + 2)
            }
            XCTAssertEqual(monitor.activeGeneration, gen)
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(countLock.withLock { gateCalls }, 6)
        XCTAssertEqual(countLock.withLock { okResults }, 6)

        // Cancelling log work for `gen` must terminate in-flight log work without cancelling independent BLE ATVV voice work (logGeneration == nil).
        let logCancelledDone = expectation(description: "In-flight log work is terminated by cancelLogWork")
        let voiceDone = expectation(description: "Independent ATVV voice work survives log cancellation")
        let slowStarted = DispatchSemaphore(value: 0)
        var logWorkOK = true
        var voiceOK = false
        client.executeCommand("stub:slow", logGeneration: gen, launchGate: { launch in
            let started = launch()
            if started { slowStarted.signal() }
            return started
        }) { res in
            logWorkOK = res.ok
            logCancelledDone.fulfill()
        }
        client.executeCommand("stub:voice", logGeneration: nil) { res in
            voiceOK = res.ok
            voiceDone.fulfill()
        }
        XCTAssertEqual(slowStarted.wait(timeout: .now() + 2), .success)
        client.cancelLogWork(generation: gen)
        wait(for: [logCancelledDone, voiceDone], timeout: 5)
        XCTAssertFalse(logWorkOK)
        XCTAssertTrue(voiceOK)

        try? stdinPipe.fileHandleForWriting.close()
        monitor.stop()
        withExtendedLifetime(delegate) {}
    }

    func testLogGateReturnsEffectsOutsideMonitorQueueSoReenteringActiveCheckCannotDeadlock() {
        let stdinPipe = Pipe()
        let monitor = BTLEServerLogMonitor(
            profileInstalled: { true },
            makeLogProcess: {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", "read _"]
                process.standardInput = stdinPipe
                return process
            }
        )
        let delegate = LogDelegate(onStop: {})
        monitor.delegate = delegate
        XCTAssertTrue(monitor.start(enrolledPeripheralUUID: UUID().uuidString))
        guard let gen = monitor.activeGeneration else {
            return XCTFail("Expected active log generation")
        }

        let gate = LogGestureGate(monitor: monitor, clearLogHoldState: {})
        let effects = gate.dispatch(.shortPress(button: .up, source: .btleServerLog, generation: 1, holdDuration: 0.05), isLogTier: true, expectedGeneration: gen) { _ in
            [PolicyEffect.deviceControl(command: "iphone:up", title: "iPhone 上")]
        }
        XCTAssertEqual(effects?.count, 1)
        // Side-effect execution happens outside monitor.queue, so nested RunLoop ticks querying activeGeneration / isActive never deadlock.
        XCTAssertEqual(monitor.activeGeneration, gen)
        XCTAssertTrue(monitor.isActive(generation: gen))

        try? stdinPipe.fileHandleForWriting.close()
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
