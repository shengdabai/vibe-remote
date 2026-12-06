import Foundation
import XCTest
@testable import VibeRemoteCore

final class GestureAndPolicyTests: XCTestCase {
    private var now: TimeInterval = 100.0
    private func ghosttyTarget(title: String = "claude-code", isSecure: Bool = false) -> TargetSnapshot {
        TargetSnapshot(bundleID: "com.mitchellh.ghostty", pid: 4242, windowTitle: title, focusedElementFingerprint: "AXTextArea||", focusResolved: true, isSecureField: isSecure)
    }

    private func cursorTarget() -> TargetSnapshot {
        TargetSnapshot(bundleID: "com.todesktop.230313mzl4w4u92", pid: 5252, windowTitle: "workspace", focusedElementFingerprint: "AXTextArea||", focusResolved: true, isSecureField: false)
    }

    func testFakeClockDebounceLongPressRepeatMic310sAndModeInvalidation() {
        now = 100.0
        let fsm = GestureStateMachine(clock: { self.now })

        // Short press on OK
        XCTAssertEqual(fsm.applySnapshot([.ok], source: .iohid), [.down(button: .ok, source: .iohid, generation: 1)])
        now += 0.10
        let shortEvents = fsm.applySnapshot([], source: .iohid)
        XCTAssertEqual(shortEvents.count, 1)
        if case .shortPress(let btn, _, _, let dur) = shortEvents[0] {
            XCTAssertEqual(btn, .ok)
            XCTAssertEqual(dur, 0.10, accuracy: 0.001)
        } else {
            XCTFail("Expected shortPress")
        }

        // Bounce within 30ms is suppressed
        now += 0.01
        XCTAssertEqual(fsm.applySnapshot([.ok], source: .iohid), [])

        // Long press on OK (>=0.80s) triggers once and NEVER repeats
        now += 0.10
        XCTAssertEqual(fsm.applySnapshot([.ok], source: .iohid), [.down(button: .ok, source: .iohid, generation: 1)])
        now += 0.85
        XCTAssertEqual(fsm.tick(), [.longPressTriggered(button: .ok, threshold: 0.80, source: .iohid, generation: 1)])
        now += 0.50
        XCTAssertEqual(fsm.tick(), [])
        let rel = fsm.applySnapshot([], source: .iohid)
        if case .longPressReleased(let btn, let dur, _, _) = rel[0] {
            XCTAssertEqual(btn, .ok)
            XCTAssertEqual(dur, 1.35, accuracy: 0.001)
        } else {
            XCTFail("Expected longPressReleased")
        }

        // Mic hold > 10s MUST NOT be killed by ordinary 10s stuck-key limit!
        _ = fsm.handleEdge(button: .mic, isDown: true, source: .coreBluetoothATVV)
        now += 25.0
        XCTAssertEqual(fsm.tick(), [])
        let micRel = fsm.handleEdge(button: .mic, isDown: false, source: .coreBluetoothATVV)
        if case .shortPress(let btn, _, _, let dur) = micRel[0] {
            XCTAssertEqual(btn, .mic)
            XCTAssertEqual(dur, 25.0, accuracy: 0.001)
        } else {
            XCTFail("Expected mic shortPress after 25s hold, got \(micRel)")
        }

        // Mode change invalidates active physical press so releasing Up does NOT fire a second action
        _ = fsm.applySnapshot([.up], source: .iohid)
        fsm.invalidateActiveGestures()
        XCTAssertEqual(fsm.applySnapshot([], source: .iohid), [.upAfterCancel(button: .up, source: .iohid, generation: 1)])
    }

    func testTextSanitizerStripsControlCharsAndTerminalNewlines() {
        let dirty = "  git status\nrm -rf /\u{0007}\u{202E}  \r\n"
        XCTAssertEqual(TextSanitizer.sanitizeForTerminal(dirty), "git status rm -rf /")

        let composer = "第一行\n第二行\n"
        XCTAssertEqual(TextSanitizer.sanitizeForDesktopComposer(composer), "第一行\n第二行")
    }

    func testLayerAApprovalDownBindingLogDenialBlockAndModalIsolation() {
        now = 200.0
        let fsm = GestureStateMachine(clock: { self.now })
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        _ = policy.updateTarget(ghosttyTarget())

        // 1. OK pressed BEFORE request appeared CANNOT approve newly arrived request!
        let prePress = fsm.applySnapshot([.ok], source: .iohid)
        _ = prePress.map { policy.handleGesture($0) }
        let req1 = ApprovalRequest(requestID: "req-1", sessionID: "s1", toolName: "Read", summary: "README.md", risk: .low, createdAt: now, expiresAt: now + 20)
        let presentRes = policy.presentApprovalRequest(req1)
        XCTAssertTrue(presentRes.effects.contains(.invalidateActiveGestures))
        fsm.invalidateActiveGestures()
        now += 0.10
        let staleRelease = fsm.applySnapshot([], source: .iohid)
        for ev in staleRelease {
            let res = policy.handleGesture(ev)
            XCTAssertFalse(res.effects.contains(.resolveApproval(requestID: "req-1", decision: .allow)))
        }

        // 2. Log-recovery Back CANNOT deny Layer A
        let logBack = policy.handleGesture(.shortPress(button: .back, source: .btleServerLog, generation: fsm.currentGeneration, holdDuration: 0.1))
        XCTAssertFalse(logBack.effects.contains(.resolveApproval(requestID: "req-1", decision: .deny)))

        // 3. Long Back during approval overlay MUST NOT leak Ctrl+C to Ghostty!
        let longBackDuringModal = policy.handleGesture(.longPressTriggered(button: .back, threshold: 0.80, source: .iohid, generation: fsm.currentGeneration))
        XCTAssertFalse(longBackDuringModal.effects.contains(.sendCtrlC(target: ghosttyTarget())))

        // 4. Fresh native OK down -> release approves low risk
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.10
        var approved = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-1", decision: .allow)) {
                approved = true
            }
        }
        XCTAssertTrue(approved)

        // 5. Strict safety mode: elevated & destructive require >= 0.80s hold; queue promotion blocks stale OK press
        policy.strictSafetyMode = true
        let req2 = ApprovalRequest(requestID: "req-2", sessionID: "s1", toolName: "Bash", summary: "swift test", risk: .elevated, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req2)
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        // req-3 arrives while req-2 is active -> queued FIFO, then req-2 is withdrawn while OK was held
        let req3 = ApprovalRequest(requestID: "req-3", sessionID: "s1", toolName: "Bash", summary: "ls -la", risk: .elevated, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req3)
        XCTAssertEqual(policy.overlay, .approval(req2))
        XCTAssertEqual(policy.pendingApprovalQueue, [req3])
        _ = policy.expireOrWithdrawApproval(requestID: "req-2")
        XCTAssertEqual(policy.overlay, .approval(req3))
        fsm.invalidateActiveGestures()
        for ev in fsm.applySnapshot([], source: .iohid) {
            let res = policy.handleGesture(ev)
            XCTAssertFalse(res.effects.contains(.resolveApproval(requestID: "req-3", decision: .allow)))
        }
        // Now fresh >= 0.80s hold on req-3 approves req-3
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        var approved3 = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-3", decision: .allow)) {
                approved3 = true
            }
        }
        XCTAssertTrue(approved3)

        // 6. Strict mode (allowAllRemoteApprovals == false) blocks destructive/unknown remote approval
        policy.allowAllRemoteApprovals = false
        let req4 = ApprovalRequest(requestID: "req-4", sessionID: "s1", toolName: "Bash", summary: "rm -rf /tmp/x", risk: .destructive, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req4)
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.90
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        for ev in fsm.applySnapshot([], source: .iohid) {
            XCTAssertFalse(policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-4", decision: .allow)))
        }
        _ = policy.expireOrWithdrawApproval(requestID: "req-4")

        // 7. Full-terminal approval mode (default allowAllRemoteApprovals == true):
        //    short press OK does NOT approve destructive/unknown, while fresh hold OK >= 0.80s sets isApprovalHoldReady and approves on release
        policy.allowAllRemoteApprovals = true
        let req5 = ApprovalRequest(requestID: "req-5", sessionID: "s1", toolName: "Bash", summary: "rm -rf /tmp/x", risk: .destructive, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req5)
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.10
        for ev in fsm.applySnapshot([], source: .iohid) {
            XCTAssertFalse(policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-5", decision: .allow)))
        }
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        XCTAssertTrue(policy.isApprovalHoldReady)
        var approved5 = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-5", decision: .allow)) {
                approved5 = true
            }
        }
        XCTAssertTrue(approved5)
        XCTAssertFalse(policy.isApprovalHoldReady)

        // 8. Holding OK >= 0.80s on a low-risk request also approves cleanly
        now += 0.10
        let req6 = ApprovalRequest(requestID: "req-6", sessionID: "s1", toolName: "Read", summary: "README.md", risk: .low, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req6)
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        var approved6 = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-6", decision: .allow)) {
                approved6 = true
            }
        }
        XCTAssertTrue(approved6)

        // 8b. Default frictionless mode (strictSafetyMode == false):
        //     short press OK immediately approves elevated & destructive, and long press Mute does NOT lock!
        policy.strictSafetyMode = false
        policy.remoteLockGestureEnabled = false
        now += 0.10
        let reqFast = ApprovalRequest(requestID: "req-fast", sessionID: "s1", toolName: "Bash", summary: "deploy", risk: .destructive, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(reqFast)
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.10
        var fastApproved = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-fast", decision: .allow)) {
                fastApproved = true
            }
        }
        XCTAssertTrue(fastApproved)
        let muteHold = policy.handleGesture(.longPressTriggered(button: .mute, threshold: 0.80, source: .iohid, generation: fsm.currentGeneration))
        XCTAssertTrue(policy.armed)
        XCTAssertTrue(muteHold.effects.isEmpty)

        // 9. Expanded catalog covers all 16 terminals/IDEs and Ctrl+C toast names the active terminal
        XCTAssertEqual(AppSurfaceProfile.defaultCatalog.count, 16)
        for bid in ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.github.wez.wezterm", "net.kovidgoyal.kitty", "com.microsoft.VSCode", "dev.zed.Zed", "com.apple.dt.Xcode"] {
            XCTAssertNotNil(AppSurfaceProfile.defaultCatalog[bid], "Missing \(bid)")
        }
        let appleTerm = TargetSnapshot(bundleID: "com.apple.Terminal", pid: 7777, windowTitle: "zsh", focusedElementFingerprint: "AXTextArea||", focusResolved: true, isSecureField: false)
        _ = policy.updateTarget(appleTerm)
        let ctrlCRes = policy.handleGesture(.longPressTriggered(button: .back, threshold: 0.80, source: .iohid, generation: fsm.currentGeneration))
        XCTAssertTrue(ctrlCRes.effects.contains(.sendCtrlC(target: appleTerm)))
        XCTAssertTrue(ctrlCRes.effects.contains(.showToast(message: "⌃C 中断 → Terminal")))
    }

    func testConfirmedInsertionRequiredBeforeArmingReturnAndABAValidation() {
        now = 300.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        let cursor = cursorTarget()
        let ghostty = ghosttyTarget()
        _ = policy.updateTarget(cursor)

        // 1. Transcription returns insertDraft token (after beginVoiceTranscription); BEFORE confirmation, OK does NOT send Return
        let auth = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: auth.sessionID)
        XCTAssertFalse(policy.isRecording)
        let trRes = policy.handleCompletedTranscription(sessionID: auth.sessionID, rawText: "hello", targetAtStart: cursor, focusGenerationAtStart: auth.focusGeneration)
        guard case .insertDraft(let token, _, _) = trRes.effects.first else {
            return XCTFail("Expected insertDraft")
        }
        XCTAssertNil(policy.stagedDraft)

        // Unconfirmed clipboard paste keeps stagedDraft nil (no blind Return!)
        _ = policy.confirmDraftInserted(token: token, verifiedAXInsertion: false, pastedUnconfirmed: true)
        XCTAssertNil(policy.stagedDraft)
        let okAfterUnconfirmed = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertFalse(okAfterUnconfirmed.effects.contains(.sendReturn(target: cursor)))

        // Confirmed AX insertion arms stagedDraft, allowing one-shot Return
        let auth2 = policy.authorizeIncomingVoiceStream()!
        let trRes2 = policy.handleCompletedTranscription(sessionID: auth2.sessionID, rawText: "hello", targetAtStart: cursor, focusGenerationAtStart: auth2.focusGeneration)
        guard case .insertDraft(let token2, _, _) = trRes2.effects.first else {
            return XCTFail("Expected insertDraft")
        }
        _ = policy.confirmDraftInserted(token: token2, verifiedAXInsertion: true, pastedUnconfirmed: false)
        XCTAssertNotNil(policy.stagedDraft)
        let okAfterConfirmed = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(okAfterConfirmed.effects.contains(.sendReturn(target: cursor)))

        // 2. A -> B -> A focus bounce MUST reject stale ASR completion!
        let authABA = policy.authorizeIncomingVoiceStream()!
        _ = policy.updateTarget(ghostty)
        _ = policy.updateTarget(cursor)
        let staleABA = policy.handleCompletedTranscription(sessionID: authABA.sessionID, rawText: "stale", targetAtStart: authABA.target, focusGenerationAtStart: authABA.focusGeneration)
        XCTAssertFalse(staleABA.effects.contains(where: { if case .insertDraft = $0 { return true }; return false }))

        // 3. Expired TUI mode MUST expire before handling Up/Down
        _ = policy.updateTarget(ghostty)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        now += 15.5
        let afterDeadline = policy.handleGesture(.shortPress(button: .up, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertFalse(policy.tuiArrowMode)
        XCTAssertTrue(afterDeadline.effects.contains(.scroll(direction: .up, target: ghostty, useTerminalScrollbackBinding: true)))

        // 4. Back during pending ASR cancels transcription (does NOT send Esc, and rejects late ASR)
        let authCancel = policy.authorizeIncomingVoiceStream()!
        XCTAssertNil(policy.authorizeIncomingVoiceStream())
        policy.beginVoiceTranscription(sessionID: authCancel.sessionID)
        let cancelBack = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertFalse(cancelBack.effects.contains(.sendEscape(target: cursor)))
        let lateAfterCancel = policy.handleCompletedTranscription(sessionID: authCancel.sessionID, rawText: "late", targetAtStart: cursor, focusGenerationAtStart: authCancel.focusGeneration)
        XCTAssertFalse(lateAfterCancel.effects.contains(where: { if case .insertDraft = $0 { return true }; return false }))

        // 5. AX secure field locks Layer A & blocks drafting
        _ = policy.updateTarget(ghosttyTarget(isSecure: true))
        XCTAssertNil(policy.authorizeIncomingVoiceStream())
    }

    func testLogCompatibilityGatingAndUnqualifiedFailClosed() {
        now = 400.0
        let policy = ActionPolicyEngine(clock: { self.now })
        let target = ghosttyTarget()
        _ = policy.updateTarget(target)

        // Default notQualified blocks Layer B actions including Home, YouTube, Mute-long
        XCTAssertFalse(policy.handleGesture(.shortPress(button: .up, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.scroll(direction: .up, target: target, useTerminalScrollbackBinding: true)))
        XCTAssertEqual(policy.overlay, .none)
        _ = policy.handleGesture(.shortPress(button: .home, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertEqual(policy.overlay, .none)

        // logCompatibility without opt-in blocks Layer B
        policy.qualificationTier = .logCompatibility
        XCTAssertFalse(policy.handleGesture(.shortPress(button: .up, source: .btleServerLog, generation: 1, holdDuration: 0.1)).effects.contains(.scroll(direction: .up, target: target, useTerminalScrollbackBinding: true)))

        // With explicit opt-in, Layer B works
        policy.logRecoveryLayerBOptIn = true
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .up, source: .btleServerLog, generation: 1, holdDuration: 0.1)).effects.contains(.scroll(direction: .up, target: target, useTerminalScrollbackBinding: true)))
    }

    func testHomeVoiceAutoRoutingWakePrefixDedicatedModeAndQuickActions() {
        now = 500.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native

        // 1. Auto mode routes Mic to Home Voice when focused app is non-coding (e.g., Finder)
        let finder = TargetSnapshot(bundleID: "com.apple.finder", pid: 99, windowTitle: "Finder", focusedElementFingerprint: "", focusResolved: true, isSecureField: false)
        _ = policy.updateTarget(finder)
        let authHome = policy.authorizeIncomingVoiceStream()
        XCTAssertEqual(authHome?.destination, .homeVoice)
        policy.beginVoiceTranscription(sessionID: authHome!.sessionID)
        let homeTr = policy.handleCompletedTranscription(sessionID: authHome!.sessionID, rawText: "今天天气怎么样", targetAtStart: authHome!.target, focusGenerationAtStart: authHome!.focusGeneration)
        XCTAssertTrue(homeTr.effects.contains(.homeVoiceAsk(text: "今天天气怎么样", audible: true)))

        // 2. Wake prefix ("Hey Assistant, ...") routes to Home Voice even when focused inside Ghostty!
        let ghostty = ghosttyTarget()
        _ = policy.updateTarget(ghostty)
        let authCoding = policy.authorizeIncomingVoiceStream()
        XCTAssertEqual(authCoding?.destination, .codingDraft)
        policy.beginVoiceTranscription(sessionID: authCoding!.sessionID)
        let wakeRes = policy.handleCompletedTranscription(sessionID: authCoding!.sessionID, rawText: "Hey Assistant，暂停播放", targetAtStart: authCoding!.target, focusGenerationAtStart: authCoding!.focusGeneration)
        XCTAssertTrue(wakeRes.effects.contains(.homeVoiceAsk(text: "暂停播放", audible: true)))

        // 2b. Identifiers & non-delimited phrases ("assistant_helper", "assistant.swift", "语音助手模块") MUST NOT trigger wake!
        for safeCodePhrase in ["assistant_helper", "assistant.swift", "语音助手模块"] {
            let authCode = policy.authorizeIncomingVoiceStream()!
            policy.beginVoiceTranscription(sessionID: authCode.sessionID)
            let codeRes = policy.handleCompletedTranscription(sessionID: authCode.sessionID, rawText: safeCodePhrase, targetAtStart: authCode.target, focusGenerationAtStart: authCode.focusGeneration)
            XCTAssertFalse(codeRes.effects.contains(where: { if case .homeVoiceAsk = $0 { return true }; return false }), "Unexpected wake for \(safeCodePhrase)")
        }
        _ = policy.setArmed(false)
        _ = policy.setArmed(true)

        // 2c. Unresolved coding focus in auto mode falls back to Home Voice when available,
        // and rejects with .codingFocusUnresolved when Home Voice is unavailable
        let unresolvedGhostty = TargetSnapshot(bundleID: "com.mitchellh.ghostty", pid: 4242, windowTitle: "", focusedElementFingerprint: "", focusResolved: false, isSecureField: false)
        _ = policy.updateTarget(unresolvedGhostty)
        let fallbackHome = policy.authorizeIncomingVoiceStream()
        XCTAssertEqual(fallbackHome?.destination, .homeVoice)
        policy.cancelActiveVoiceAuthorization(sessionID: fallbackHome!.sessionID)
        policy.homeVoiceAvailable = false
        policy.deviceControlAvailable = false
        XCTAssertEqual(policy.authorizeIncomingVoiceStream(), nil)
        policy.homeVoiceAvailable = true
        policy.deviceControlAvailable = true
        _ = policy.updateTarget(ghostty)

        // 2d. Layer A approval modal blocks voice start AND cancels in-flight voice
        let inFlight = policy.authorizeIncomingVoiceStream()!
        let req = ApprovalRequest(requestID: "req-v", sessionID: "s", toolName: "Read", summary: "a.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        let presentRes = policy.presentApprovalRequest(req)
        XCTAssertTrue(presentRes.effects.contains(.stopVoiceCapture(cancel: true)))
        XCTAssertNil(policy.authorizeIncomingVoiceStream())
        let lateDuringApproval = policy.handleCompletedTranscription(sessionID: inFlight.sessionID, rawText: "hello", targetAtStart: inFlight.target, focusGenerationAtStart: inFlight.focusGeneration)
        XCTAssertFalse(lateDuringApproval.effects.contains(where: { if case .insertDraft = $0 { return true }; return false }))
        _ = policy.expireOrWithdrawApproval(requestID: "req-v")

        // 3. Dedicated Home Voice mode via Input short press + isolation of YouTube & long-Back Ctrl+C
        let fsm = GestureStateMachine(clock: { self.now })
        let inputRes = policy.handleGesture(.shortPress(button: .input, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertEqual(policy.workMode, .homeVoice)
        XCTAssertTrue(inputRes.effects.contains(.invalidateActiveGestures))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .youtube, source: .iohid, generation: 1, holdDuration: 0.1)).effects.isEmpty)
        XCTAssertEqual(policy.overlay, .none)
        let longBackHome = policy.handleGesture(.longPressTriggered(button: .back, threshold: 0.80, source: .iohid, generation: 1))
        XCTAssertFalse(longBackHome.effects.contains(where: { if case .sendCtrlC = $0 { return true }; return false }))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .right, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.homeVoiceAsk(text: "下一首", audible: false)))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.homeVoiceAsk(text: "暂停播放", audible: false)))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .volumeUp, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.homeVoiceAsk(text: "音量调大一点", audible: false)))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .mute, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.homeVoiceSmartMuteOrPause))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .power, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.deviceControl(command: "power:toggle", title: "电源开关")))
        policy.powerButtonControlsDevice = false
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .power, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.homeVoiceToggleFarFieldPause))
        policy.powerButtonControlsDevice = true
        let longPower = policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.80, source: .iohid, generation: 1))
        XCTAssertTrue(longPower.effects.contains(.deviceControl(command: "tv:power", title: "电视电源开关")))
        let backHome = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(backHome.effects.contains(.homeVoiceStandDown))
        XCTAssertEqual(policy.workMode, .auto)

        // 4. Physical Input long press driven through real GestureStateMachine opens tabbed .homeQuickActions
        for ev in fsm.applySnapshot([.input], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        for ev in fsm.applySnapshot([], source: .iohid) { _ = policy.handleGesture(ev) }
        guard case .homeQuickActions(let idx, let actions) = policy.overlay else {
            return XCTFail("Expected homeQuickActions overlay from physical Input long press")
        }
        XCTAssertEqual(idx, 0)
        XCTAssertEqual(actions[idx].category, "📺 电视")
        // Pressing OK on a deviceControl item runs .deviceControl and keeps panel open for consecutive ops
        let okTV = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(okTV.effects.contains(.deviceControl(command: "tv:on", title: actions[0].title)))
        XCTAssertNotEqual(policy.overlay, .none)

        // Down stays inside current category; Right hops across 📺 电视 -> 🖥 屏幕 -> ❄️ 空调 -> 🏠 快捷
        _ = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 1, holdDuration: 0.1))
        if case .homeQuickActions(let nextIdx, _) = policy.overlay {
            XCTAssertEqual(actions[nextIdx].deviceCommand, "tv:off")
        } else {
            XCTFail("Expected overlay to stay open after Down")
        }
        _ = policy.handleGesture(.shortPress(button: .right, source: .iohid, generation: 1, holdDuration: 0.1))
        if case .homeQuickActions(let screenIdx, _) = policy.overlay {
            XCTAssertEqual(actions[screenIdx].category, "🖥 屏幕")
            XCTAssertEqual(actions[screenIdx].deviceCommand, "secondary:off")
        } else {
            XCTFail("Expected screen category")
        }
        _ = policy.handleGesture(.shortPress(button: .right, source: .iohid, generation: 1, holdDuration: 0.1))
        if case .homeQuickActions(let acIdx, _) = policy.overlay {
            XCTAssertEqual(actions[acIdx].category, "❄️ 空调")
            XCTAssertEqual(actions[acIdx].deviceCommand, "ac_aux:cool:26")
        } else {
            XCTFail("Expected AC category")
        }
        _ = policy.handleGesture(.shortPress(button: .right, source: .iohid, generation: 1, holdDuration: 0.1))
        if case .homeQuickActions(let hvIdx, _) = policy.overlay {
            XCTAssertEqual(actions[hvIdx].category, "🏠 快捷")
        } else {
            XCTFail("Expected Home Quick category")
        }
        let okQuick = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertEqual(policy.overlay, .none)
        XCTAssertTrue(okQuick.effects.contains(.homeVoiceAsk(text: "暂停播放", audible: true)))

        // 5. Coding-only mode ignores Home Voice media keys, cancels pending Home Voice, yet still opens Device Panel on long Input
        _ = policy.updateTarget(finder)
        let pendingHome = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: pendingHome.sessionID)
        let switchRes = policy.setWorkMode(.codingOnly)
        XCTAssertTrue(switchRes.effects.contains(.stopVoiceCapture(cancel: true)))
        XCTAssertTrue(switchRes.effects.contains(.cancelPendingHomeVoice))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .volumeUp, source: .iohid, generation: 1, holdDuration: 0.1)).effects.isEmpty)
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .input, source: .iohid, generation: 1, holdDuration: 0.1)).effects.isEmpty)

        policy.homeVoiceAvailable = false
        now += 0.10
        for ev in fsm.applySnapshot([.input], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        for ev in fsm.applySnapshot([], source: .iohid) { _ = policy.handleGesture(ev) }
        if case .homeQuickActions = policy.overlay {
            _ = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 1, holdDuration: 0.1))
            XCTAssertEqual(policy.overlay, .none)
        } else {
            XCTFail("Expected device panel to open on long Input even in codingOnly without homeVoice")
        }
    }

    func testConcurrentLayerAApprovalQueueingAndFreshBindSafety() {
        let now: TimeInterval = 500.0
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .native

        let r1 = ApprovalRequest(requestID: "req-1", sessionID: "s1", toolName: "Read", summary: "a.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        let r2 = ApprovalRequest(requestID: "req-2", sessionID: "s2", toolName: "Read", summary: "b.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        let r3 = ApprovalRequest(requestID: "req-3", sessionID: "s3", toolName: "Read", summary: "c.swift", risk: .low, createdAt: now, expiresAt: now + 20)

        let p1 = policy.presentApprovalRequest(r1)
        XCTAssertEqual(policy.overlay, .approval(r1))
        XCTAssertTrue(p1.effects.contains(.cancelPendingHomeVoice))

        // Holding OK down on r1 BEFORE r2 arrives
        _ = policy.handleGesture(.down(button: .ok, source: .iohid, generation: 1))

        // r2 and r3 queue behind r1 instead of clobbering r1!
        let p2 = policy.presentApprovalRequest(r2)
        XCTAssertEqual(policy.overlay, .approval(r1))
        XCTAssertEqual(policy.pendingApprovalQueue, [r2])
        XCTAssertEqual(p2.effects, [.updateHUD])
        _ = policy.presentApprovalRequest(r3)
        XCTAssertEqual(policy.pendingApprovalQueue, [r2, r3])

        // Withdrawing queued r2 removes it cleanly without touching active r1
        _ = policy.expireOrWithdrawApproval(requestID: "req-2")
        XCTAssertEqual(policy.overlay, .approval(r1))
        XCTAssertEqual(policy.pendingApprovalQueue, [r3])

        // Resolving r1 promotes r3, and any stale down must not authorize r3 until fresh OK press
        let res1 = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(res1.effects.contains(.resolveApproval(requestID: "req-1", decision: .allow)))
        XCTAssertEqual(policy.overlay, .approval(r3))
        XCTAssertTrue(policy.pendingApprovalQueue.isEmpty)

        // Attempt short press on r3 with old generation without down -> refused!
        let staleShort = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertFalse(staleShort.effects.contains(where: { if case .resolveApproval = $0 { return true }; return false }))

        // Fresh press on r3 approves r3 and returns to .none
        _ = policy.handleGesture(.down(button: .ok, source: .iohid, generation: 2))
        let res3 = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 2, holdDuration: 0.1))
        XCTAssertTrue(res3.effects.contains(.resolveApproval(requestID: "req-3", decision: .allow)))
        XCTAssertEqual(policy.overlay, .none)
    }

    func testApprovalExpiryPreservesFIFOAndBlocksStaleBackRelease() {
        var now: TimeInterval = 600.0
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .native

        // 1. A expires while B is queued -> C arriving MUST preserve FIFO (promote B before C)
        let reqA = ApprovalRequest(requestID: "req-A", sessionID: "s1", toolName: "Read", summary: "a.swift", risk: .low, createdAt: now, expiresAt: now + 5)
        let reqB = ApprovalRequest(requestID: "req-B", sessionID: "s2", toolName: "Read", summary: "b.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(reqA)
        _ = policy.presentApprovalRequest(reqB)
        XCTAssertEqual(policy.overlay, .approval(reqA))
        XCTAssertEqual(policy.pendingApprovalQueue, [reqB])

        now += 6.0
        let reqC = ApprovalRequest(requestID: "req-C", sessionID: "s3", toolName: "Read", summary: "c.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(reqC)
        XCTAssertEqual(policy.overlay, .approval(reqB))
        XCTAssertEqual(policy.pendingApprovalQueue, [reqC])

        // 2. Back pressed while B is active, B expires before release -> C is promoted and Back release does NOT deny C!
        _ = policy.handleGesture(.down(button: .back, source: .iohid, generation: 1))
        now += 15.0 // B expired (620), C still valid (626) -> total 621
        let staleBack = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertEqual(policy.overlay, .approval(reqC))
        XCTAssertFalse(staleBack.effects.contains(where: { if case .resolveApproval = $0 { return true }; return false }))

        // Fresh Back down + shortPress on C DOES deny C
        _ = policy.handleGesture(.down(button: .back, source: .iohid, generation: 2))
        let denyC = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 2, holdDuration: 0.1))
        XCTAssertTrue(denyC.effects.contains(.resolveApproval(requestID: "req-C", decision: .deny)))
        XCTAssertEqual(policy.overlay, .none)

        // 3. Secure input & lock emit .passthroughApproval for active AND queued requests so clients never hang until timeout
        let reqD = ApprovalRequest(requestID: "req-D", sessionID: "s4", toolName: "Read", summary: "d.swift", risk: .low, createdAt: now, expiresAt: now + 30)
        let reqE = ApprovalRequest(requestID: "req-E", sessionID: "s5", toolName: "Read", summary: "e.swift", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqD)
        _ = policy.presentApprovalRequest(reqE)
        XCTAssertEqual(policy.pendingApprovalQueue, [reqE])
        let secRes = policy.setSecureInput(true)
        XCTAssertTrue(secRes.effects.contains(.passthroughApproval(requestID: "req-D")))
        XCTAssertTrue(secRes.effects.contains(.passthroughApproval(requestID: "req-E")))
        XCTAssertEqual(policy.overlay, .none)
        XCTAssertTrue(policy.pendingApprovalQueue.isEmpty)
        _ = policy.setSecureInput(false)
        let reqF = ApprovalRequest(requestID: "req-F", sessionID: "s6", toolName: "Read", summary: "f.swift", risk: .low, createdAt: now, expiresAt: now + 30)
        let reqG = ApprovalRequest(requestID: "req-G", sessionID: "s7", toolName: "Read", summary: "g.swift", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqF)
        _ = policy.presentApprovalRequest(reqG)
        XCTAssertEqual(policy.overlay, .approval(reqF))
        let lockRes = policy.setArmed(false)
        XCTAssertTrue(lockRes.effects.contains(.passthroughApproval(requestID: "req-F")))
        XCTAssertTrue(lockRes.effects.contains(.passthroughApproval(requestID: "req-G")))
        XCTAssertEqual(policy.overlay, .none)
        XCTAssertTrue(policy.pendingApprovalQueue.isEmpty)
        _ = policy.setArmed(true)
    }

    func testPreToolUseDisableWithdrawsActiveAndQueuedPreToolRequestsOnly() {
        let now: TimeInterval = 700.0
        let policy = ActionPolicyEngine(clock: { now })
        policy.qualificationTier = .native

        let preActive = ApprovalRequest(
            requestID: "pre-1", sessionID: "s1", toolName: "Bash", summary: "ls -la",
            risk: .elevated, createdAt: now, expiresAt: now + 20, source: "cursor", hookMode: "pre_tool_use", workspace: "tmp/a"
        )
        let permQueued = ApprovalRequest(
            requestID: "perm-1", sessionID: "s2", toolName: "Read", summary: "README.md",
            risk: .low, createdAt: now, expiresAt: now + 20, source: "claude", hookMode: "permission_request", workspace: "tmp/b"
        )
        let preQueued = ApprovalRequest(
            requestID: "pre-2", sessionID: "s3", toolName: "Write", summary: "foo.swift",
            risk: .elevated, createdAt: now, expiresAt: now + 20, source: "agy", hookMode: "pre_tool_use", workspace: "tmp/c"
        )

        _ = policy.presentApprovalRequest(preActive)
        _ = policy.presentApprovalRequest(permQueued)
        _ = policy.presentApprovalRequest(preQueued)
        XCTAssertEqual(policy.overlay, .approval(preActive))
        XCTAssertEqual(policy.pendingApprovalQueue, [permQueued, preQueued])

        // Toggling PreToolUse OFF withdraws pre-1 and pre-2 while promoting perm-1!
        let (withdrawn, offRes) = policy.setPreToolUseApprovalEnabled(false)
        XCTAssertEqual(Set(withdrawn), Set(["pre-1", "pre-2"]))
        XCTAssertTrue(offRes.effects.contains(.invalidateActiveGestures))
        XCTAssertEqual(policy.overlay, .approval(permQueued))
        XCTAssertTrue(policy.pendingApprovalQueue.isEmpty)

        // New PreToolUse requests are ignored while disabled
        let preLate = ApprovalRequest(
            requestID: "pre-3", sessionID: "s4", toolName: "Bash", summary: "pwd",
            risk: .elevated, createdAt: now, expiresAt: now + 20, source: "cursor", hookMode: "pre_tool_use"
        )
        XCTAssertTrue(policy.presentApprovalRequest(preLate).effects.isEmpty)
        XCTAssertEqual(policy.overlay, .approval(permQueued))

        // Queued permission_request perm-1 still resolves normally
        _ = policy.handleGesture(.down(button: .ok, source: .iohid, generation: 1))
        let allowPerm = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(allowPerm.effects.contains(.resolveApproval(requestID: "perm-1", decision: .allow)))
        XCTAssertEqual(policy.overlay, .none)
    }

    func testVoiceAuthorizationRejectReasonsAndHomeVoiceAnyWindow() {
        now = 800.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.homeVoiceAvailable = true

        let unresolvedGhostty = TargetSnapshot(
            bundleID: "com.mitchellh.ghostty",
            pid: 4242,
            windowTitle: "",
            focusedElementFingerprint: "",
            focusResolved: false,
            isSecureField: false
        )
        let secureGhostty = TargetSnapshot(
            bundleID: "com.mitchellh.ghostty",
            pid: 4242,
            windowTitle: "sudo",
            focusedElementFingerprint: "AXTextField|AXSecureTextField|",
            focusResolved: true,
            isSecureField: true
        )

        // 1. Auto mode + homeVoiceAvailable == true + coding app not ready -> falls back cleanly to .homeVoice
        policy.workMode = .auto
        policy.accessibilityTrusted = false
        _ = policy.updateTarget(unresolvedGhostty)
        switch policy.authorizeIncomingVoiceStreamResult() {
        case .success(let session):
            XCTAssertEqual(session.destination, .homeVoice)
            policy.cancelActiveVoiceAuthorization(sessionID: session.sessionID)
        case .failure(let reason):
            XCTFail("Expected .homeVoice fallback in auto mode when accessibility is false, got \(reason)")
        }

        policy.accessibilityTrusted = true
        switch policy.authorizeIncomingVoiceStreamResult() {
        case .success(let session):
            XCTAssertEqual(session.destination, .homeVoice)
            policy.cancelActiveVoiceAuthorization(sessionID: session.sessionID)
        case .failure(let reason):
            XCTFail("Expected .homeVoice fallback in auto mode when coding focus is unresolved, got \(reason)")
        }

        // 2. Auto mode + homeVoiceAvailable == false + deviceControlAvailable == false + coding app frontmost -> preserves exact coding error reason;
        //    with deviceControlAvailable == true, standalone home/appliance voice control still works without Home Voice daemon!
        policy.homeVoiceAvailable = false
        policy.deviceControlAvailable = true
        switch policy.authorizeIncomingVoiceStreamResult() {
        case .success(let session):
            XCTAssertEqual(session.destination, .homeVoice)
            policy.cancelActiveVoiceAuthorization(sessionID: session.sessionID)
        case .failure(let reason):
            XCTFail("Expected standalone deviceControl voice fallback, got \(reason)")
        }
        policy.deviceControlAvailable = false
        policy.accessibilityTrusted = false
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.accessibilityRequired))
        policy.accessibilityTrusted = true
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.codingFocusUnresolved))
        policy.homeVoiceAvailable = true
        policy.deviceControlAvailable = true

        // 3. Coding-only mode stays strictly fail-closed even when Home Voice is available
        policy.workMode = .codingOnly
        policy.accessibilityTrusted = false
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.accessibilityRequired))
        policy.accessibilityTrusted = true
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.codingFocusUnresolved))

        // 4. HomeVoice mode authorizes from any focused non-secure app, while blocking secure input / fields
        policy.workMode = .homeVoice
        switch policy.authorizeIncomingVoiceStreamResult() {
        case .success(let session):
            XCTAssertEqual(session.destination, .homeVoice)
            // Already recording
            XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.alreadyRecording))
            policy.cancelActiveVoiceAuthorization(sessionID: session.sessionID)
        case .failure(let reason):
            XCTFail("Expected .homeVoice authorization from unresolved Ghostty, got \(reason)")
        }

        // Still blocks secure input & known secure text fields!
        _ = policy.setSecureInput(true)
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.secureInput))
        _ = policy.setSecureInput(false)
        _ = policy.updateTarget(secureGhostty)
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.secureInput))
        _ = policy.updateTarget(unresolvedGhostty)

        // Locked
        _ = policy.setArmed(false)
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.locked))
        _ = policy.setArmed(true)

        // Overlay active
        let req = ApprovalRequest(requestID: "req-hv", sessionID: "s", toolName: "Read", summary: "a.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req)
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.overlayActive))
        _ = policy.expireOrWithdrawApproval(requestID: "req-hv")

        // Home Voice & Device Control unavailable
        policy.homeVoiceAvailable = false
        policy.deviceControlAvailable = false
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.homeVoiceUnavailable))
        policy.deviceControlAvailable = true
    }

    func testOverlappingTranscriptionAndSecondVoiceSessionPreservesBoth() {
        now = 900.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.homeVoiceAvailable = true
        policy.workMode = .homeVoice

        guard case .success(let sessionA) = policy.authorizeIncomingVoiceStreamResult() else {
            return XCTFail("Expected session A authorization")
        }
        policy.beginVoiceTranscription(sessionID: sessionA.sessionID)
        XCTAssertFalse(policy.isRecording)

        guard case .success(let sessionB) = policy.authorizeIncomingVoiceStreamResult() else {
            return XCTFail("Expected session B authorization while A is transcribing")
        }
        XCTAssertTrue(policy.isRecording)
        XCTAssertEqual(policy.activeVoiceSession?.sessionID, sessionB.sessionID)

        // Session A's ASR result arrives AFTER B was authorized -> must NOT be dropped!
        let resultA = policy.handleCompletedTranscription(
            sessionID: sessionA.sessionID,
            rawText: "现在几点",
            targetAtStart: sessionA.target,
            focusGenerationAtStart: sessionA.focusGeneration
        )
        XCTAssertTrue(resultA.effects.contains(.homeVoiceAsk(text: "现在几点", audible: true)))
        XCTAssertEqual(policy.activeVoiceSession?.sessionID, sessionB.sessionID)

        // Session B completes normally too
        policy.beginVoiceTranscription(sessionID: sessionB.sessionID)
        let resultB = policy.handleCompletedTranscription(
            sessionID: sessionB.sessionID,
            rawText: "音量调大一点",
            targetAtStart: sessionB.target,
            focusGenerationAtStart: sessionB.focusGeneration
        )
        XCTAssertTrue(resultB.effects.contains(.homeVoiceAsk(text: "音量调大一点", audible: true)))
    }

    func testAnytimeLongPressOKDirectTerminalConfirmAndGuards() {
        now = 1000.0
        let fsm = GestureStateMachine(clock: { self.now })
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native

        let orcaElectron = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 25827,
            windowTitle: "Orca",
            focusedElementFingerprint: "",
            focusResolved: false,
            isSecureField: false
        )
        let finder = TargetSnapshot(
            bundleID: "com.apple.finder",
            pid: 100,
            windowTitle: "Finder",
            focusedElementFingerprint: "",
            focusResolved: true,
            isSecureField: false
        )

        // 1. Without Accessibility, holding OK >= 0.80s warns explicitly and does NOT sendConfirmReturn
        policy.accessibilityTrusted = false
        _ = policy.updateTarget(orcaElectron)
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        var warnedAX = false
        for ev in fsm.tick() {
            let res = policy.handleGesture(ev)
            if res.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("辅助功能权限") }; return false }) {
                warnedAX = true
            }
            XCTAssertFalse(res.effects.contains(.sendConfirmReturn(target: orcaElectron)))
        }
        XCTAssertTrue(warnedAX)
        for ev in fsm.applySnapshot([], source: .iohid) {
            XCTAssertFalse(policy.handleGesture(ev).effects.contains(.sendConfirmReturn(target: orcaElectron)))
        }

        // 2. With Accessibility enabled on Electron Orca (focusResolved == false):
        //    short press OK does NOT confirm, whereas hold OK >= 0.80s sets hold-ready and release sends Return
        policy.accessibilityTrusted = true
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.10
        for ev in fsm.applySnapshot([], source: .iohid) {
            XCTAssertFalse(policy.handleGesture(ev).effects.contains(.sendConfirmReturn(target: orcaElectron)))
        }

        for mode in [RemoteWorkMode.auto, RemoteWorkMode.homeVoice] {
            _ = policy.setWorkMode(mode)
            now += 0.10
            for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
            now += 0.85
            for ev in fsm.tick() { _ = policy.handleGesture(ev) }
            XCTAssertTrue(policy.isApprovalHoldReady, "Expected hold-ready in \(mode)")
            var sent = false
            for ev in fsm.applySnapshot([], source: .iohid) {
                if policy.handleGesture(ev).effects.contains(.sendConfirmReturn(target: orcaElectron)) {
                    sent = true
                }
            }
            XCTAssertTrue(sent, "Expected sendConfirmReturn in \(mode)")
            XCTAssertFalse(policy.isApprovalHoldReady)
        }
        _ = policy.setWorkMode(.auto)

        // 3. Focus change mid-hold MUST cancel direct confirm cleanly
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        XCTAssertTrue(policy.isApprovalHoldReady)
        let switchRes = policy.updateTarget(ghosttyTarget())
        XCTAssertTrue(switchRes.effects.contains(.invalidateActiveGestures))
        fsm.invalidateActiveGestures()
        XCTAssertFalse(policy.isApprovalHoldReady)
        for ev in fsm.applySnapshot([], source: .iohid) {
            let res = policy.handleGesture(ev)
            XCTAssertFalse(res.effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))
        }

        // 4. Non-allowlisted app shows toast instead of silent no-op and never emits sendConfirmReturn
        _ = policy.updateTarget(finder)
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        var warnedNonAllowlisted = false
        for ev in fsm.tick() {
            let res = policy.handleGesture(ev)
            if res.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("白名单") }; return false }) {
                warnedNonAllowlisted = true
            }
            XCTAssertFalse(res.effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))
        }
        XCTAssertTrue(warnedNonAllowlisted)
        for ev in fsm.applySnapshot([], source: .iohid) {
            XCTAssertFalse(policy.handleGesture(ev).effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))
        }

        // 5. Terminal window-title spinner updates mid-hold within the same app MUST NOT cancel direct confirm OK
        _ = policy.updateTarget(ghosttyTarget(title: "⠋ claude"))
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        let midHoldBeforeThreshold = policy.updateTarget(ghosttyTarget(title: "⠙ claude"))
        XCTAssertFalse(midHoldBeforeThreshold.effects.contains(.invalidateActiveGestures))
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        XCTAssertTrue(policy.isApprovalHoldReady)
        let midHoldBeforeRelease = policy.updateTarget(ghosttyTarget(title: "⠹ claude"))
        XCTAssertFalse(midHoldBeforeRelease.effects.contains(.invalidateActiveGestures))
        XCTAssertTrue(policy.isApprovalHoldReady)
        var sentAfterSpinner = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(where: {
                if case .sendConfirmReturn(let t) = $0 { return t.bundleID == "com.mitchellh.ghostty" && t.pid == 4242 }
                return false
            }) {
                sentAfterSpinner = true
            }
        }
        XCTAssertTrue(sentAfterSpinner)
        XCTAssertFalse(policy.isApprovalHoldReady)

        // 6. Terminal window-title spinner updates mid-hold during active Layer A approval MUST NOT cancel approval
        let modalReq = ApprovalRequest(requestID: "req-spinner", sessionID: "s-spin", toolName: "Bash", summary: "swift test", risk: .elevated, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(modalReq)
        fsm.invalidateActiveGestures()
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        let modalTitleUpdate1 = policy.updateTarget(ghosttyTarget(title: "⠸ claude"))
        XCTAssertFalse(modalTitleUpdate1.effects.contains(.invalidateActiveGestures))
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        XCTAssertTrue(policy.isApprovalHoldReady)
        let modalTitleUpdate2 = policy.updateTarget(ghosttyTarget(title: "⠼ claude"))
        XCTAssertFalse(modalTitleUpdate2.effects.contains(.invalidateActiveGestures))
        var approvedAfterSpinner = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(.resolveApproval(requestID: "req-spinner", decision: .allow)) {
                approvedAfterSpinner = true
            }
        }
        XCTAssertTrue(approvedAfterSpinner)
    }

    func testCodexWakePrefixesAndAnyAppDictateExtractionAndFallbackRouting() {
        XCTAssertEqual(ActionPolicyEngine.extractHomeVoiceWakeCommand(from: "问Codex，今天有什么任务"), "今天有什么任务")
        XCTAssertEqual(ActionPolicyEngine.extractHomeVoiceWakeCommand(from: "Codex: 帮我查一下"), "帮我查一下")
        XCTAssertEqual(ActionPolicyEngine.extractHomeVoiceWakeCommand(from: "让AI 写一段总结"), "写一段总结")

        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "输入：明天三点开会"), "明天三点开会")
        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "打字，收到谢谢"), "收到谢谢")
        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "输入文字测试一下"), "测试一下")
        XCTAssertNil(ActionPolicyEngine.extractDictateCommand(from: "输入法怎么切"))
        XCTAssertNil(ActionPolicyEngine.extractDictateCommand(from: "打字机多少钱"))
        XCTAssertNil(ActionPolicyEngine.extractDictateCommand(from: "今天天气怎么样"))

        now = 1200.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.homeVoiceAvailable = false
        policy.deviceControlAvailable = true
        policy.workMode = .auto
        policy.accessibilityTrusted = true
        let ghostty = TargetSnapshot(bundleID: "com.mitchellh.ghostty", pid: 7777, windowTitle: "zsh", focusedElementFingerprint: "AXTextArea", focusResolved: true)
        _ = policy.updateTarget(ghostty)

        guard case .success(let session) = policy.authorizeIncomingVoiceStreamResult() else {
            return XCTFail("Expected coding draft authorization")
        }
        let wakeRes = policy.handleCompletedTranscription(
            sessionID: session.sessionID,
            rawText: "问Codex，帮我总结今天改了什么",
            targetAtStart: ghostty,
            focusGenerationAtStart: session.focusGeneration
        )
        XCTAssertTrue(wakeRes.effects.contains(.homeVoiceAsk(text: "帮我总结今天改了什么", audible: true)))
    }

    func testMultiDeviceControlTargetRoutingLongBackEscapeAndStandaloneVolumeFallback() {
        now = 1400.0
        let fsm = GestureStateMachine(clock: { self.now })
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.homeVoiceAvailable = false
        policy.deviceControlAvailable = true
        policy.localComputerID = "local_mac"

        // 1. Standalone local Mac volume/mute fallback works even when HomeVoice daemon is offline
        let volUpLocal = policy.handleGesture(.shortPress(button: .volumeUp, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(volUpLocal.effects.contains(.deviceControl(command: "local_mac:volume_up", title: "电脑音量 +")))
        let muteLocal = policy.handleGesture(.shortPress(button: .mute, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(muteLocal.effects.contains(.deviceControl(command: "local_mac:mute", title: "电脑静音")))

        // 2. Switching to Android phone target routes D-pad/OK/Back/Home/YouTube/Netflix/Vol/Power + repeat scroll
        let phone = RemoteControlTarget.device(id: "android_primary", name: "Primary Phone", kind: "android")
        let swRes = policy.setControlTarget(phone)
        XCTAssertEqual(policy.activeControlTarget, phone)
        XCTAssertTrue(swRes.effects.contains(.updateHUD))

        XCTAssertTrue(policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.deviceControl(command: "android_primary:down", title: "Primary Phone 下")))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .left, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.deviceControl(command: "android_primary:left", title: "Primary Phone 左")))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .home, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.deviceControl(command: "android_primary:home", title: "Primary Phone 主页")))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .youtube, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.deviceControl(command: "android_primary:recents", title: "Primary Phone 多任务")))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.deviceControl(command: "android_primary:toggle_nav", title: "Primary Phone 切换导航模式")))
        XCTAssertTrue(policy.handleGesture(.repeatTick(button: .up, source: .iohid, generation: 1)).effects.contains(.deviceControl(command: "android_primary:up", title: "Primary Phone 上")))

        // Mic in device mode ALWAYS goes to homeVoice/deviceVoice
        let ghostty = ghosttyTarget()
        _ = policy.updateTarget(ghostty)
        let micAuth = policy.authorizeIncomingVoiceStream()
        XCTAssertEqual(micAuth?.destination, .homeVoice)
        policy.cancelActiveVoiceAuthorization(sessionID: micAuth!.sessionID)

        // Layer A approval modal STILL preempts active phone control!
        let req = ApprovalRequest(requestID: "req-dev", sessionID: "s-dev", toolName: "Bash", summary: "swift test", risk: .low, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req)
        _ = policy.handleGesture(.down(button: .ok, source: .iohid, generation: 2))
        let approveRes = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 2, holdDuration: 0.1))
        XCTAssertTrue(approveRes.effects.contains(.resolveApproval(requestID: "req-dev", decision: .allow)))
        XCTAssertEqual(policy.activeControlTarget, phone)

        // Long-press Back >= 0.8s exits device control cleanly back to .localMac
        for ev in fsm.applySnapshot([.back], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        for ev in fsm.applySnapshot([], source: .iohid) { _ = policy.handleGesture(ev) }
        XCTAssertEqual(policy.activeControlTarget, .localMac)
    }

    func testSecurityFailsClosedForPowerLongPressCancellationAndCodingOnlyReset() {
        now = 1600.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.deviceControlAvailable = true

        let gen0 = policy.targetGeneration
        let armOff = policy.setArmed(false)
        XCTAssertTrue(armOff.effects.contains(.cancelPendingDeviceControl))
        XCTAssertGreaterThan(policy.targetGeneration, gen0)
        let disarmedPower = policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.8, source: .iohid, generation: 1))
        XCTAssertFalse(disarmedPower.effects.contains(where: { if case .deviceControl = $0 { return true }; return false }))

        _ = policy.setArmed(true)
        let secRes = policy.setSecureInput(true)
        XCTAssertTrue(secRes.effects.contains(.cancelPendingDeviceControl))
        let secPower = policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.8, source: .iohid, generation: 1))
        XCTAssertFalse(secPower.effects.contains(where: { if case .deviceControl = $0 { return true }; return false }))
        _ = policy.setSecureInput(false)

        let phone = RemoteControlTarget.device(id: "android_primary", name: "Primary Phone", kind: "android")
        let swRes = policy.setControlTarget(phone)
        XCTAssertTrue(swRes.effects.contains(.cancelPendingDeviceControl))
        XCTAssertEqual(policy.activeControlTarget, phone)
        let codingRes = policy.setWorkMode(.codingOnly)
        XCTAssertTrue(codingRes.effects.contains(.cancelPendingDeviceControl))
        XCTAssertEqual(policy.activeControlTarget, .localMac)

        _ = policy.setWorkMode(.auto)
        _ = policy.setControlTarget(phone)
        let genBeforeModal = policy.targetGeneration
        let modal = ApprovalRequest(requestID: "req-lock", sessionID: "s-lock", toolName: "Bash", summary: "rm", risk: .elevated, createdAt: now, expiresAt: now + 20)
        let modalRes = policy.presentApprovalRequest(modal)
        XCTAssertTrue(modalRes.effects.contains(.cancelPendingDeviceControl))
        XCTAssertGreaterThan(policy.targetGeneration, genBeforeModal)
        let modalPower = policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.8, source: .iohid, generation: 2))
        XCTAssertFalse(modalPower.effects.contains(where: { if case .deviceControl = $0 { return true }; return false }))
        _ = policy.handleGesture(.longPressTriggered(button: .back, threshold: 0.8, source: .iohid, generation: 2))
        XCTAssertEqual(policy.activeControlTarget, phone)

        _ = policy.expireOrWithdrawApproval(requestID: "req-lock")
        let micStart = policy.handleGesture(.down(button: .mic, source: .iohid, generation: 3))
        XCTAssertNotNil(policy.activeVoiceSession)
        XCTAssertTrue(micStart.effects.contains(where: { if case .startVoiceCapture = $0 { return true }; return false }))
        let swCancel = policy.setControlTarget(.localMac)
        XCTAssertTrue(swCancel.effects.contains(.stopVoiceCapture(cancel: true)))
        XCTAssertNil(policy.activeVoiceSession)
    }

    func testDeviceVoiceMultilinePreserved() {
        XCTAssertEqual(TextSanitizer.sanitizeForDeviceVoice("  输入：line1\nline2\n\t"), "输入：line1\nline2\n")
        XCTAssertEqual(TextSanitizer.sanitizeForDeviceVoice("a\u{0000}\r\nb\n"), "a\nb\n")

        now = 1700.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.deviceControlAvailable = true
        policy.homeVoiceAvailable = false
        _ = policy.setControlTarget(.device(id: "android_primary", name: "Primary Phone", kind: "android"))

        guard case .success(let session) = policy.authorizeIncomingVoiceStreamResult() else {
            return XCTFail("Expected device-mode voice authorization")
        }
        policy.beginVoiceTranscription(sessionID: session.sessionID)
        let res = policy.handleCompletedTranscription(
            sessionID: session.sessionID,
            rawText: "输入：line1\nline2\n",
            targetAtStart: session.target,
            focusGenerationAtStart: session.focusGeneration
        )
        XCTAssertTrue(res.effects.contains(.homeVoiceAsk(text: "输入：line1\nline2\n", audible: true)))

        let iphoneTarget = RemoteControlTarget.device(id: "iphone", name: "iPhone", kind: "iphone")
        XCTAssertNil(ActionPolicyEngine.resolveUnmatchedVoiceAIFallback(text: "输入示例文本", activeTarget: iphoneTarget))
        XCTAssertEqual(
            ActionPolicyEngine.resolveUnmatchedVoiceAIFallback(text: "问Codex：今天天气", activeTarget: iphoneTarget),
            "今天天气"
        )
        XCTAssertEqual(
            ActionPolicyEngine.resolveUnmatchedVoiceAIFallback(text: "今天天气怎么样", activeTarget: .localMac),
            "今天天气怎么样"
        )
    }
}
