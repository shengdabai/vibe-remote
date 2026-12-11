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
                _ = firstGateEntered.wait(timeout: .now() + 10)
            }
            XCTAssertEqual(monitor.activeGeneration, gen)
        }
        wait(for: [done], timeout: 15)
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
        XCTAssertEqual(slowStarted.wait(timeout: .now() + 10), .success)
        client.cancelLogWork(through: gen)
        wait(for: [logCancelledDone, voiceDone], timeout: 10)
        XCTAssertFalse(logWorkOK)
        XCTAssertTrue(voiceOK)

        try? stdinPipe.fileHandleForWriting.close()
        monitor.stop()
        withExtendedLifetime(delegate) {}
    }

    func testCodexLaunchGateAndLogGestureSyncDoNotDeadlockAndCancelLogWorkPreservesATVV() throws {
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

        let stubURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibe-codex-stub-\(UUID().uuidString).py")
        try """
        import json, sys, time
        if any("slow" in a for a in sys.argv):
            time.sleep(3.0)
        print(json.dumps({'ok': True, 'speech': 'stub-reply'}))
        """
            .write(to: stubURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: stubURL) }

        let codex = CodexVoiceClient(scriptPathOverride: stubURL.path)
        let gateEntered = DispatchSemaphore(value: 0)
        let gateRelease = DispatchSemaphore(value: 0)
        let askDone = expectation(description: "Codex ask with log launchGate completes without deadlock")
        var askOK = false

        codex.ask(
            text: "quick",
            audible: false,
            logGeneration: gen,
            launchGate: { launch in
                gateEntered.signal()
                _ = gateRelease.wait(timeout: .now() + 10)
                return monitor.performIfActive(expectedGeneration: gen, launch) ?? false
            },
            completion: { ok, _ in
                askOK = ok
                askDone.fulfill()
            }
        )
        XCTAssertEqual(gateEntered.wait(timeout: .now() + 10), .success)
        // While Codex worker holds codex.stateLock and is about to enter monitor.queue,
        // log gesture dispatch reads codex.hasActiveWork OUTSIDE monitor.queue (never inside commit),
        // then enters monitor.queue cleanly without AB-BA deadlock.
        let gate = LogGestureGate(monitor: monitor, clearLogHoldState: {})
        let gestureDone = expectation(description: "Log gesture dispatch finishes alongside Codex launchGate")
        DispatchQueue.global(qos: .userInitiated).async {
            let activeBeforeGate = codex.hasActiveWork
            _ = gate.dispatch(.shortPress(button: .up, source: .btleServerLog, generation: 1, holdDuration: 0.05), isLogTier: true, expectedGeneration: gen) { _ in
                activeBeforeGate ? [PolicyEffect.updateHUD] : []
            }
            gestureDone.fulfill()
        }
        gateRelease.signal()
        wait(for: [askDone, gestureDone], timeout: 10)
        XCTAssertTrue(askOK)

        // Cancelling log work through `gen` terminates an in-flight log-tagged Codex ask
        // without preventing a subsequent independent ATVV ask (`logGeneration == nil`).
        let slowStarted = DispatchSemaphore(value: 0)
        codex.ask(
            text: "slow task",
            audible: false,
            logGeneration: gen,
            launchGate: { launch in
                let ok = launch()
                if ok { slowStarted.signal() }
                return ok
            },
            completion: { _, _ in
                XCTFail("Cancelled log-originated Codex ask must not deliver completion")
            }
        )
        XCTAssertEqual(slowStarted.wait(timeout: .now() + 10), .success)
        codex.cancelLogWork(through: gen)
        XCTAssertFalse(codex.hasActiveWork)

        let atvvDone = expectation(description: "Independent ATVV Codex ask succeeds after log cancellation")
        var atvvOK = false
        codex.ask(text: "independent", audible: false, logGeneration: nil) { ok, _ in
            atvvOK = ok
            atvvDone.fulfill()
        }
        wait(for: [atvvDone], timeout: 10)
        XCTAssertTrue(atvvOK)

        try? stdinPipe.fileHandleForWriting.close()
        monitor.stop()
        withExtendedLifetime(delegate) {}
    }

    func testLogNDJSONLineBufferRejectsSplitRedactedAndTrailingBytes() {
        let uuid = UUID().uuidString
        let parser = BTLEServerLogParser(enrolledPeripheralUUID: uuid)
        var lineBuffer = LogNDJSONLineBuffer()

        let splitLine = #"{"subsystem":"com.apple.bluetooth","eventMessage":"Updated input report for ID #1 <private>","processImagePath":"/usr/sbin/BTLEServer","timestamp":"2026-12-11 14:40:00.000000+0800"}"# + "\n"
        let bytes = Array(splitLine.utf8)
        let mid = bytes.count / 2

        let firstEvents = lineBuffer.append(bytes[0..<mid], parser: parser)
        XCTAssertTrue(firstEvents.isEmpty)
        XCTAssertTrue(lineBuffer.hasTrailingBytes)
        XCTAssertFalse(lineBuffer.canFinalize(readerInvalidated: false, processRunning: true, pipeQuiet: true))

        let secondEvents = lineBuffer.append(bytes[mid..<bytes.count], parser: parser)
        XCTAssertEqual(secondEvents.count, 1)
        if case .redactedDetected = secondEvents[0] {
            // expected
        } else {
            XCTFail("Expected .redactedDetected on second chunk")
        }
        XCTAssertFalse(lineBuffer.hasTrailingBytes)
        XCTAssertFalse(lineBuffer.canFinalize(readerInvalidated: true, processRunning: true, pipeQuiet: true))

        // Clean complete non-redacted line allows finalization only when pipe is quiet and buffer is empty.
        var cleanBuffer = LogNDJSONLineBuffer()
        let cleanLine = #"{"eventMessage":"unrelated bluetooth log"}"# + "\n"
        _ = cleanBuffer.append(Array(cleanLine.utf8), parser: parser)
        XCTAssertFalse(cleanBuffer.hasTrailingBytes)
        XCTAssertTrue(cleanBuffer.canFinalize(readerInvalidated: false, processRunning: true, pipeQuiet: true))
        XCTAssertFalse(cleanBuffer.canFinalize(readerInvalidated: false, processRunning: true, pipeQuiet: false))
    }

    func testHomeVoiceWriteGateRejectionDoesNotRetryOnStaleErrno() throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("vr-hv-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockPath = dir.appendingPathComponent("a.sock").path

        let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { close(serverFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            let utf8 = Array(sockPath.utf8) + [0]
            raw.copyBytes(from: utf8.prefix(raw.count))
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(chmod(sockPath, 0o600), 0)
        XCTAssertEqual(listen(serverFD, 4), 0)

        let acceptQueue = DispatchQueue(label: "test.hv.accept")
        acceptQueue.async {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD >= 0 {
                Thread.sleep(forTimeInterval: 0.2)
                close(clientFD)
            }
        }

        let client = HomeVoiceClient(socketPath: sockPath)
        let delivery = HomeVoiceDelivery()
        var gateCalls = 0
        let startTime = ProcessInfo.processInfo.systemUptime
        let done = expectation(description: "HomeVoice ask exits immediately when writeGate rejects even with stale EAGAIN")
        client.ask(
            text: "test stale errno",
            audible: false,
            delivery: delivery,
            logGeneration: 1,
            writeGate: { _ in
                gateCalls += 1
                errno = EAGAIN
                return nil
            },
            completion: { ok, _ in
                XCTAssertFalse(ok)
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 3)
        let elapsed = ProcessInfo.processInfo.systemUptime - startTime
        XCTAssertEqual(gateCalls, 1)
        XCTAssertFalse(delivery.wasSent)
        XCTAssertLessThan(elapsed, 2.0)
    }

    func testStopForOptOutRevokesActiveGenerationAndLargeCodexOutputDoesNotDeadlockPipe() throws {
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
        let revokedGen = monitor.stopForOptOut()
        XCTAssertGreaterThanOrEqual(revokedGen, gen)
        XCTAssertFalse(monitor.isActive(generation: gen))
        XCTAssertNil(monitor.performIfActive(expectedGeneration: gen) { true })

        // Verify stopForOptOut() after an unexpected EOF (before main thread drains) preserves the queued failure notification.
        let eofNotified = expectation(description: "stopForOptOut preserves queued unexpected EOF notification")
        let eofDelegate = LogDelegate(onStop: { eofNotified.fulfill() })
        let eofMonitor = BTLEServerLogMonitor(
            profileInstalled: { true },
            makeLogProcess: {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
                return process
            }
        )
        eofMonitor.delegate = eofDelegate
        XCTAssertTrue(eofMonitor.start(enrolledPeripheralUUID: UUID().uuidString))
        let deadline = Date().addingTimeInterval(2.0)
        // Wait until the monitor's own EOF handler has actually torn down and advanced lastStoppedGeneration
        // (while the main thread has not yet pumped RunLoop to consume the queued notification).
        while eofMonitor.lastStoppedGeneration == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertGreaterThan(eofMonitor.lastStoppedGeneration, 0)
        _ = eofMonitor.stopForOptOut()
        wait(for: [eofNotified], timeout: 3)
        XCTAssertFalse(eofMonitor.start(enrolledPeripheralUUID: UUID().uuidString))

        // Verify CodexVoiceClient drains large stdout (~180 KiB) AND large stderr (~180 KiB) concurrently without pipe deadlock.
        let bigStubURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibe-big-codex-\(UUID().uuidString).py")
        try """
        import json, sys
        payload = json.dumps({"ok": True, "speech": "ok", "full_text": "X" * 180000}) + "\\n"
        half_out = len(payload) // 2
        sys.stdout.write(payload[:half_out])
        sys.stdout.flush()
        sys.stderr.write("E" * 180000)
        sys.stderr.flush()
        sys.stdout.write(payload[half_out:])
        sys.stdout.flush()
        """
            .write(to: bigStubURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: bigStubURL) }

        let codex = CodexVoiceClient(scriptPathOverride: bigStubURL.path)
        let done = expectation(description: "Large stderr + bounded JSON Codex reply finishes without pipe deadlock")
        var gotOK = false
        codex.ask(text: "big reply", audible: false, logGeneration: nil) { ok, _ in
            gotOK = ok
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(gotOK)

        try? stdinPipe.fileHandleForWriting.close()
        monitor.stop()
        eofMonitor.stop()
        withExtendedLifetime((delegate, eofDelegate)) {}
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
