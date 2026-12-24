import XCTest
@testable import VibeRemoteCore

final class ExplicitVoiceModeTests: XCTestCase {
    private func press(_ button: RemoteButton) -> GestureEvent {
        .shortPress(button: button, source: .iohid, generation: 1, holdDuration: 0.1)
    }

    func testSavedAutoMigratesToDictationAndMissingFocusNeverStartsCommand() {
        XCTAssertEqual(RemoteWorkMode.explicitPreference(nil), .codingOnly)
        XCTAssertEqual(RemoteWorkMode.explicitPreference("auto"), .codingOnly)
        XCTAssertEqual(RemoteWorkMode.explicitPreference("homeVoice"), .homeVoice)
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.workMode = RemoteWorkMode.explicitPreference("auto")
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.codingFocusUnresolved))

        _ = policy.handleGesture(press(.input))
        let session = policy.authorizeIncomingVoiceStream()
        XCTAssertEqual(session?.destination, .homeVoice)
        _ = policy.handleGesture(press(.input))
        XCTAssertEqual(policy.workMode, .codingOnly)
        XCTAssertNil(policy.activeVoiceSession)
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.codingFocusUnresolved))
    }

    func testSelectingExternalTargetUsesExplicitCommandMode() {
        let policy = ActionPolicyEngine()
        policy.workMode = .codingOnly
        _ = policy.setControlTarget(.device(id: "test", name: "Test", kind: "android"))
        XCTAssertEqual(policy.workMode, .homeVoice)
        policy.qualificationTier = .native
        _ = policy.handleGesture(press(.input))
        XCTAssertEqual(policy.activeControlTarget, .localMac)
        XCTAssertEqual(policy.workMode, .codingOnly)
    }

    func testPhysicalMediaIsTypedAndIndependentOfAllVoiceBackends() {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.workMode = .homeVoice
        for available in [true, false] {
            policy.homeVoiceAvailable = available
            policy.deviceControlAvailable = available
            for (button, key): (RemoteButton, LocalMediaKey) in [
                (.left, .previous), (.right, .next), (.up, .volumeUp),
                (.down, .volumeDown), (.volumeUp, .volumeUp), (.volumeDown, .volumeDown),
                (.mute, .mute), (.ok, .playPause), (.ok, .playPause), (.ok, .playPause)
            ] {
                XCTAssertEqual(policy.handleGesture(press(button)).effects, [.localMedia(key)])
            }
        }
        _ = policy.setArmed(false)
        XCTAssertFalse(policy.handleGesture(press(.ok)).effects.contains(.localMedia(.playPause)))
    }

    func testLogVolumeRecoversOnlyWithVerifiedZeroOSTransmission() {
        let policy = ActionPolicyEngine()
        policy.logRecoveryLayerBOptIn = true
        policy.workMode = .homeVoice
        var remote = DeviceFingerprint()
        remote.peripheralUUID = "11111111-2222-3333-4444-555555555555"
        remote.firmwareRevision = "1.0"
        var voice = VoiceProbeStats()
        voice.frameCount = 300
        voice.measuredDurationSeconds = 6
        let trial = ButtonTrialStats(presses: 3, releases: 3)
        var report = QualificationReport(
            timestampISO8601: "2026-12-11T00:00:00Z", osVersion: "27.2",
            source: .btleServerLog, leakObservationVerified: true, fingerprint: remote,
            buttonTrials: Dictionary(uniqueKeysWithValues: RemoteButton.ordinaryButtons.map { ($0.rawValue, trial) }),
            voiceStats: voice, tier: .logCompatibility
        )
        let media: [(RemoteButton, LocalMediaKey)] = [(.mute, .mute), (.volumeUp, .volumeUp), (.volumeDown, .volumeDown)]
        func pressLog(_ button: RemoteButton) -> PolicyResult {
            policy.handleGesture(.shortPress(button: button, source: .btleServerLog, generation: 1, holdDuration: 0.1))
        }
        // Legacy log reports are never sufficient for replay after the observer upgrade.
        XCTAssertEqual(QualificationReport.validate(report).tier, .voiceOnly)
        var observation = LogPassthroughObservation()
        XCTAssertFalse(observation.allowsReplay)
        observation.finish()
        report.logPassthroughObservation = observation
        policy.qualificationTier = QualificationReport.validate(report).tier
        XCTAssertEqual(policy.qualificationTier, .logCompatibility)
        for (button, key) in media {
            XCTAssertEqual(pressLog(button).effects, [.localMedia(key)])
        }
        policy.hasInFlightRemoteVoice = true
        let interrupt = pressLog(.mute)
        XCTAssertTrue(interrupt.effects.contains(.interruptRemoteVoice(resetASR: false)))
        XCTAssertFalse(interrupt.effects.contains(.localMedia(.mute)))
        policy.hasInFlightRemoteVoice = false

        for (button, key) in media {
            report.buttonTrials[button.rawValue]?.osLeaksObserved = 1
            policy.qualificationTier = QualificationReport.validate(report).tier
            XCTAssertEqual(policy.qualificationTier, .voiceOnly)
            XCTAssertFalse(pressLog(button).effects.contains(.localMedia(key)))
            report.buttonTrials[button.rawValue]?.osLeaksObserved = 0
        }
        report.fingerprint.firmwareRevision = nil
        XCTAssertTrue(QualificationReport.validate(report).failures.contains("log_firmware_revision_missing_requalify"))
        report.fingerprint.firmwareRevision = remote.firmwareRevision
        report.leakObservationVerified = false
        policy.qualificationTier = QualificationReport.validate(report).tier
        XCTAssertEqual(policy.qualificationTier, .voiceOnly)
        XCTAssertFalse(pressLog(.mute).effects.contains(.localMedia(.mute)))
    }

    func testWholeRunObservationRejectsSystemKeysRegardlessOfLogArrival() {
        for beforeLog in [true, false] {
            var audit = LogPassthroughObservation()
            if beforeLog { audit.recordSystemKey() }
            // Log processing does not start, clear, or narrow the OS observation window.
            XCTAssertFalse(audit.allowsReplay)
            if !beforeLog { audit.recordSystemKey() }
            audit.finish()
            XCTAssertFalse(audit.allowsReplay)
            XCTAssertEqual(audit.systemKeyEvents, 1)
        }
    }

    func testLogReplayNeedsMatchingOSAndLiveFirmware() {
        var saved = DeviceFingerprint()
        saved.peripheralUUID = "11111111-2222-3333-4444-555555555555"
        saved.firmwareRevision = "1.0"
        let report = QualificationReport(timestampISO8601: "2026-12-11T00:00:00Z", osVersion: "27.2",
            source: .btleServerLog, fingerprint: saved, buttonTrials: [:], voiceStats: VoiceProbeStats(), tier: .logCompatibility)
        XCTAssertTrue(report.matchesLogReplayEnvironment(osVersion: "27.2", live: saved))
        XCTAssertFalse(report.matchesLogReplayEnvironment(osVersion: "27.3", live: saved))
        var live = saved
        for revision in [nil, "1.1"] {
            live.firmwareRevision = revision
            XCTAssertFalse(report.matchesLogReplayEnvironment(osVersion: "27.2", live: live))
        }
        live.firmwareRevision = saved.firmwareRevision
        live.peripheralUUID = "22222222-3333-4444-5555-666666666666"
        XCTAssertFalse(report.matchesLogReplayEnvironment(osVersion: "27.2", live: live))
    }

    func testVoiceOnlyCanStopFromMenuButNotFromUnqualifiedRemote() {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .voiceOnly
        policy.hasInFlightRemoteVoice = true
        XCTAssertFalse(policy.handleGesture(press(.mute)).effects.contains(.interruptRemoteVoice(resetASR: false)))
        XCTAssertTrue(policy.voiceStopHint.contains("菜单栏"))
        XCTAssertTrue(policy.interruptVoice().effects.contains(.interruptRemoteVoice(resetASR: false)))
    }

    func testDictationModeKeepsIndependentPhysicalControls() {
        let policy = ActionPolicyEngine()
        policy.workMode = .codingOnly
        policy.qualificationTier = .native
        XCTAssertEqual(policy.handleGesture(press(.volumeUp)).effects, [.localMedia(.volumeUp)])
        XCTAssertEqual(policy.handleGesture(press(.mute)).effects, [.localMedia(.mute)])
        // Power button must never trigger IR/device control in dictation mode (anti-ghost guard).
        XCTAssertTrue(policy.handleGesture(press(.power)).effects.isEmpty)
        policy.powerButtonControlsDevice = true
        XCTAssertTrue(policy.handleGesture(press(.power)).effects.isEmpty)
        XCTAssertTrue(policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.80, source: .iohid, generation: 1)).effects.isEmpty)
    }

    func testPowerButtonAntiGhostGuardDefaultOffAndCooldown() {
        var now: TimeInterval = 500
        let gestures = GestureStateMachine(clock: { now })
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .native
        policy.workMode = .homeVoice
        // Default: powerButtonControlsDevice is false -> stray Power presses never trigger AC/TV IR.
        XCTAssertFalse(policy.powerButtonControlsDevice)
        XCTAssertTrue(policy.handleGesture(press(.power)).effects.isEmpty)
        XCTAssertTrue(policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.80, source: .iohid, generation: 1)).effects.isEmpty)

        // When explicitly enabled in homeVoice mode, 5s anti-chatter cooldown prevents burst toggles.
        policy.powerButtonControlsDevice = true
        let first = policy.handleGesture(press(.power))
        XCTAssertTrue(first.effects.contains(.deviceControl(command: "power:toggle", title: "电源开关")))
        now += 1.0
        let chatter = policy.handleGesture(press(.power))
        XCTAssertFalse(chatter.effects.contains(.deviceControl(command: "power:toggle", title: "电源开关")))
        now += 4.5
        let afterCooldown = policy.handleGesture(press(.power))
        XCTAssertTrue(afterCooldown.effects.contains(.deviceControl(command: "power:toggle", title: "电源开关")))

        // Holding Power past 0.80s triggers longPressTriggered and does NOT emit shortPress on release.
        now += 6.0
        for ev in gestures.applySnapshot([.power], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        let tickEvents = gestures.tick()
        XCTAssertTrue(tickEvents.contains(where: { if case .longPressTriggered(button: .power, _, _, _) = $0 { return true }; return false }))
        let tickEffects = tickEvents.flatMap { policy.handleGesture($0).effects }
        XCTAssertTrue(tickEffects.contains(.deviceControl(command: "tv:power", title: "电视电源开关")))
        now += 0.1
        let releaseEffects = gestures.applySnapshot([], source: .iohid).flatMap { policy.handleGesture($0).effects }
        XCTAssertFalse(releaseEffects.contains(.deviceControl(command: "power:toggle", title: "电源开关")))

        // External target selected: Power short press respects opt-in + cooldown, and long press never toggles TV.
        _ = policy.setControlTarget(.device(id: "android_primary", name: "Primary Android", kind: "android"))
        now += 6.0
        policy.powerButtonControlsDevice = false
        XCTAssertTrue(policy.handleGesture(press(.power)).effects.isEmpty)
        XCTAssertTrue(policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.80, source: .iohid, generation: 2)).effects.isEmpty)
        policy.powerButtonControlsDevice = true
        let extFirst = policy.handleGesture(press(.power))
        XCTAssertTrue(extFirst.effects.contains(.deviceControl(command: "android_primary:power", title: "Primary Android 电源")))
        now += 1.0
        XCTAssertTrue(policy.handleGesture(press(.power)).effects.isEmpty)
        now += 5.0
        let extLong = policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.80, source: .iohid, generation: 2))
        XCTAssertFalse(extLong.effects.contains(.deviceControl(command: "tv:power", title: "电视电源开关")))
        XCTAssertTrue(extLong.effects.isEmpty)
    }

    func testLegacyProcessCheckExcludesSelfAndRejectsOldSeizers() {
        let own = "  42 /example/current/vibe-remote-probe"
        XCTAssertFalse(HIDObservationLock.hasLegacyHIDProcess(in: own, excluding: 42))
        for row in ["  77 /example/old/vibe-remote-probe", "  87 /some folder/VibeRemoteApp",
                    "  90 VibeRemoteProbe"] {
            XCTAssertTrue(HIDObservationLock.hasLegacyHIDProcess(in: own + "\n" + row, excluding: 42))
        }
    }

    func testRestartCannotTurnOldPowerDownIntoDeviceAction() {
        var now: TimeInterval = 100
        let gestures = GestureStateMachine(clock: { now })
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .logCompatibility
        policy.logRecoveryLayerBOptIn = true
        let source = InputSourceKind.btleServerLog
        for event in gestures.applySnapshot([.power], source: source) { _ = policy.handleGesture(event) }
        // An EOF or a restart invalidates existing key-down state before receiving the new snapshot.
        gestures.invalidateActiveGestures()
        now += 0.2
        let effects = gestures.applySnapshot([], source: source).flatMap { policy.handleGesture($0).effects }
        XCTAssertFalse(effects.contains(.deviceControl(command: "power:toggle", title: "电源开关")))
    }

    func testOlderLogObservationVersionCannotPermitReplay() throws {
        let old = Data(#"{"methodVersion":3,"systemKeyEvents":0,"completed":true}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(LogPassthroughObservation.self, from: old).allowsReplay)
    }

    func testHIDLockExcludesAnotherAcquisitionUntilOwnerFinishes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let location = dir.appendingPathComponent("hid-observation.lock")
        var audit = HIDObservationLock.acquire(at: location)
        XCTAssertNotNil(audit)
        XCTAssertNil(HIDObservationLock.acquire(at: location))
        audit = nil
        XCTAssertNotNil(HIDObservationLock.acquire(at: location))
    }

    func testMuteConsumesActiveVoiceWithoutMusicOrForegroundKeys() throws {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.workMode = .homeVoice
        let session = try XCTUnwrap(policy.authorizeIncomingVoiceStream())
        policy.beginVoiceTranscription(sessionID: session.sessionID)
        let generation = policy.targetGeneration
        let result = policy.handleGesture(press(.mute))
        XCTAssertTrue(result.effects.contains(.stopVoiceCapture(cancel: true)))
        XCTAssertTrue(result.effects.contains(.interruptRemoteVoice(resetASR: true)))
        XCTAssertFalse(result.effects.contains(.cancelPendingDeviceControl))
        XCTAssertFalse(result.effects.contains(.localMedia(.mute)))
        XCTAssertNil(policy.pendingTranscriptionSession)
        XCTAssertEqual(policy.targetGeneration, generation)

        policy.hasInFlightRemoteVoice = true
        XCTAssertTrue(policy.handleGesture(press(.mute)).effects.contains(.interruptRemoteVoice(resetASR: false)))
        policy.hasInFlightRemoteVoice = false
        XCTAssertTrue(policy.handleGesture(press(.mute)).effects.contains(.localMedia(.mute)))
    }

    func testMuteDownDuringVoiceDoesNotToggleMuteIfVoiceFinishesBeforeRelease() {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.workMode = .homeVoice
        policy.hasInFlightRemoteVoice = true

        _ = policy.handleGesture(.down(button: .mute, source: .iohid, generation: 9))
        // Voice completes between Mute down and Mute release.
        policy.hasInFlightRemoteVoice = false
        let release = policy.handleGesture(.shortPress(button: .mute, source: .iohid, generation: 9, holdDuration: 0.1))
        XCTAssertFalse(release.effects.contains(.localMedia(.mute)))
        XCTAssertFalse(release.effects.contains {
            if case .deviceControl = $0 { return true }
            return false
        })

        // Next fresh idle press still toggles Mac mute normally.
        _ = policy.handleGesture(.down(button: .mute, source: .iohid, generation: 10))
        let idleRelease = policy.handleGesture(.shortPress(button: .mute, source: .iohid, generation: 10, holdDuration: 0.1))
        XCTAssertTrue(idleRelease.effects.contains(.localMedia(.mute)))
    }
}
