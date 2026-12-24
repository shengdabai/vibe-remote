import Darwin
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

        // Mic hold has NO default ceiling (e.g., 15 minutes continuous speech must stay active)
        _ = fsm.handleEdge(button: .mic, isDown: true, source: .coreBluetoothATVV)
        now += 900.0
        XCTAssertEqual(fsm.tick(), [])
        let micRel = fsm.handleEdge(button: .mic, isDown: false, source: .coreBluetoothATVV)
        if case .shortPress(let btn, _, _, let dur) = micRel[0] {
            XCTAssertEqual(btn, .mic)
            XCTAssertEqual(dur, 900.0, accuracy: 0.001)
        } else {
            XCTFail("Expected mic shortPress after 900s hold, got \(micRel)")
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
        XCTAssertEqual(TextSanitizer.maxInsertionCharacters, 65536)
    }

    func testPolishedDictationWithCommandRoutingDisabledStaysDraft() {
        now = 150.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.workMode = .auto
        policy.accessibilityTrusted = true
        policy.homeVoiceAvailable = true
        let target = ghosttyTarget()
        _ = policy.updateTarget(target)

        guard let session = policy.authorizeIncomingVoiceStream() else {
            return XCTFail("Expected voice session")
        }
        policy.beginVoiceTranscription(sessionID: session.sessionID)
        // Rewritten text starts with "Codex，..." — must stay a draft when allowCommandRouting == false
        let res = policy.handleCompletedTranscription(
            sessionID: session.sessionID,
            rawText: "Codex，请帮我把接口改成异步。",
            targetAtStart: session.target,
            focusGenerationAtStart: session.focusGeneration,
            allowCommandRouting: false
        )
        XCTAssertFalse(res.effects.contains(where: { if case .homeVoiceAsk = $0 { return true }; return false }))
        XCTAssertTrue(res.effects.contains(where: {
            if case .insertDraft(_, let text, _) = $0 { return text == "Codex，请帮我把接口改成异步。" }
            return false
        }))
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

    func testOptionModeExitsWhenTheFocusedControlChangesInTheSameWindow() {
        now = 350.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        let first = TargetSnapshot(bundleID: "com.mitchellh.ghostty", pid: 4242, windowTitle: "claude-code", focusedElementFingerprint: "AXTextArea|||a", focusResolved: true, isSecureField: false)
        let other = TargetSnapshot(bundleID: "com.mitchellh.ghostty", pid: 4242, windowTitle: "claude-code", focusedElementFingerprint: "AXTextArea|||b", focusResolved: true, isSecureField: false)
        _ = policy.updateTarget(first)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        _ = policy.updateTarget(other)
        XCTAssertFalse(policy.tuiArrowMode)
        let ok = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertFalse(ok.effects.contains(.sendReturn(target: other)))

        // Entering with an arrow binds the control the same way.
        _ = policy.updateTarget(first)
        _ = policy.handleGesture(.shortPress(button: .left, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        _ = policy.updateTarget(other)
        XCTAssertFalse(policy.tuiArrowMode)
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
        XCTAssertTrue(homeTr.effects.contains(.homeVoiceAsk(text: "今天天气怎么样")))

        // 2. Wake prefix ("Hey Assistant, ...") routes to Home Voice even when focused inside Ghostty!
        let ghostty = ghosttyTarget()
        _ = policy.updateTarget(ghostty)
        let authCoding = policy.authorizeIncomingVoiceStream()
        XCTAssertEqual(authCoding?.destination, .codingDraft)
        policy.beginVoiceTranscription(sessionID: authCoding!.sessionID)
        let wakeRes = policy.handleCompletedTranscription(sessionID: authCoding!.sessionID, rawText: "Hey Assistant，暂停播放", targetAtStart: authCoding!.target, focusGenerationAtStart: authCoding!.focusGeneration)
        XCTAssertTrue(wakeRes.effects.contains(.homeVoiceAsk(text: "暂停播放")))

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

        // 2d. Layer A approval modal cancels in-flight voice and authorizes Mic for .approvalDecision; non-approval overlays still block Mic
        let inFlight = policy.authorizeIncomingVoiceStream()!
        let req = ApprovalRequest(requestID: "req-v", sessionID: "s", toolName: "Read", summary: "a.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        let presentRes = policy.presentApprovalRequest(req)
        XCTAssertTrue(presentRes.effects.contains(.stopVoiceCapture(cancel: true)))
        let approvalVoice = policy.authorizeIncomingVoiceStream()
        XCTAssertEqual(approvalVoice?.destination, .approvalDecision)
        XCTAssertEqual(approvalVoice?.approvalRequestID, "req-v")
        policy.cancelActiveVoiceAuthorization(sessionID: approvalVoice!.sessionID)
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
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .right, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.localMedia(.next)))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.localMedia(.playPause)))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .volumeUp, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.localMedia(.volumeUp)))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .mute, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.localMedia(.mute)))
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .power, source: .iohid, generation: 1, holdDuration: 0.1)).effects.isEmpty)
        policy.powerButtonControlsDevice = true
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .power, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.deviceControl(command: "power:toggle", title: "电源开关")))
        policy.powerButtonControlsDevice = false
        policy.allowPowerButtonFarFieldToggle = true
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .power, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.homeVoiceToggleFarFieldPause))
        policy.allowPowerButtonFarFieldToggle = false
        policy.powerButtonControlsDevice = true
        now += 6.0
        let longPower = policy.handleGesture(.longPressTriggered(button: .power, threshold: 0.80, source: .iohid, generation: 1))
        XCTAssertTrue(longPower.effects.contains(.deviceControl(command: "tv:power", title: "电视电源开关")))
        let backHome = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(backHome.effects.contains(.cancelPendingHomeVoice))
        XCTAssertEqual(policy.workMode, .codingOnly)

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
        let okInDictation = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertNotEqual(policy.overlay, .none)
        XCTAssertFalse(okInDictation.effects.contains(.homeVoiceAsk(text: "暂停播放")))
        XCTAssertTrue(okInDictation.effects.contains(.showToast(message: "按 Back 关闭面板，再短按 Input 切到「问答／控机」")))

        _ = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 1, holdDuration: 0.1))
        _ = policy.handleGesture(.shortPress(button: .input, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertEqual(policy.workMode, .homeVoice)
        _ = policy.handleGesture(.longPressTriggered(button: .input, threshold: 0.8, source: .iohid, generation: 1))
        for _ in 0..<3 {
            _ = policy.handleGesture(.shortPress(button: .right, source: .iohid, generation: 1, holdDuration: 0.1))
        }
        let okQuick = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertEqual(policy.overlay, .none)
        XCTAssertTrue(okQuick.effects.contains(.homeVoiceAsk(text: "暂停播放")))

        // 5. Coding-only mode keeps fixed volume keys, cancels pending Home Voice, yet still opens Device Panel on long Input
        _ = policy.updateTarget(finder)
        _ = policy.setWorkMode(.homeVoice)
        let pendingHome = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: pendingHome.sessionID)
        let switchRes = policy.setWorkMode(.codingOnly)
        XCTAssertTrue(switchRes.effects.contains(.stopVoiceCapture(cancel: true)))
        XCTAssertTrue(switchRes.effects.contains(.cancelPendingHomeVoice))
        XCTAssertEqual(policy.handleGesture(.shortPress(button: .volumeUp, source: .iohid, generation: 1, holdDuration: 0.1)).effects, [.localMedia(.volumeUp)])
        XCTAssertTrue(policy.handleGesture(.shortPress(button: .input, source: .iohid, generation: 1, holdDuration: 0.1)).effects.contains(.invalidateActiveGestures))
        XCTAssertEqual(policy.workMode, .homeVoice)
        _ = policy.setWorkMode(.codingOnly)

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

        // Overlay active: non-approval overlays reject Mic, while approval overlay authorizes .approvalDecision
        _ = policy.handleGesture(.shortPress(button: .home, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.overlayActive))
        _ = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 1, holdDuration: 0.1))

        let req = ApprovalRequest(requestID: "req-hv", sessionID: "s", toolName: "Read", summary: "a.swift", risk: .low, createdAt: now, expiresAt: now + 20)
        _ = policy.presentApprovalRequest(req)
        if case .success(let appSession) = policy.authorizeIncomingVoiceStreamResult() {
            XCTAssertEqual(appSession.destination, .approvalDecision)
            policy.cancelActiveVoiceAuthorization(sessionID: appSession.sessionID)
        } else {
            XCTFail("Expected approvalDecision voice authorization during approval overlay")
        }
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
        XCTAssertTrue(resultA.effects.contains(.homeVoiceAsk(text: "现在几点")))
        XCTAssertEqual(policy.activeVoiceSession?.sessionID, sessionB.sessionID)

        // Session B completes normally too
        policy.beginVoiceTranscription(sessionID: sessionB.sessionID)
        let resultB = policy.handleCompletedTranscription(
            sessionID: sessionB.sessionID,
            rawText: "音量调大一点",
            targetAtStart: sessionB.target,
            focusGenerationAtStart: sessionB.focusGeneration
        )
        XCTAssertTrue(resultB.effects.contains(.homeVoiceAsk(text: "音量调大一点")))
    }

    func testDirectConfirmObeysSafetySwitchesAndOptionModeDropsInFlightOK() {
        now = 1000.0
        let fsm = GestureStateMachine(clock: { self.now })
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        let term = TargetSnapshot(bundleID: "com.stablyai.orca", pid: 25827, windowTitle: "Orca",
                                  focusedElementFingerprint: "", focusResolved: false, isSecureField: false)
        _ = policy.updateTarget(term)

        func holdOKSendsConfirm() -> Bool {
            now += 0.10
            for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
            now += 0.85
            for ev in fsm.tick() { _ = policy.handleGesture(ev) }
            var sent = false
            for ev in fsm.applySnapshot([], source: .iohid) {
                if policy.handleGesture(ev).effects.contains(.sendConfirmReturn(target: term)) { sent = true }
            }
            return sent
        }

        // Baseline: with defaults, a long press confirms directly.
        XCTAssertTrue(holdOKSendsConfirm())
        // Turning off "approve all" or enabling strict mode blocks the unverifiable direct confirm.
        policy.allowAllRemoteApprovals = false
        XCTAssertFalse(holdOKSendsConfirm())
        policy.allowAllRemoteApprovals = true
        policy.strictSafetyMode = true
        XCTAssertFalse(holdOKSendsConfirm())
        policy.strictSafetyMode = false

        // An OK pressed before Left opens option mode must not confirm an option on release.
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.05
        for ev in fsm.applySnapshot([.ok, .left], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.05
        var invalidated = false
        for ev in fsm.applySnapshot([.ok], source: .iohid) {
            let res = policy.handleGesture(ev)
            if res.effects.contains(.invalidateActiveGestures) { invalidated = true }
            for effect in res.effects { if case .invalidateActiveGestures = effect { fsm.invalidateActiveGestures() } }
        }
        XCTAssertTrue(invalidated)
        XCTAssertTrue(policy.tuiArrowMode)
        now += 0.05
        for ev in fsm.applySnapshot([], source: .iohid) {
            let res = policy.handleGesture(ev)
            XCTAssertFalse(res.effects.contains(.sendReturn(target: term)))
            XCTAssertFalse(res.effects.contains(.sendConfirmReturn(target: term)))
        }
        XCTAssertTrue(policy.tuiArrowMode)

        // In option mode, a fresh OK under strict mode must not send Return either.
        policy.strictSafetyMode = true
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.10
        for ev in fsm.applySnapshot([], source: .iohid) {
            let res = policy.handleGesture(ev)
            XCTAssertFalse(res.effects.contains(.sendReturn(target: term)))
        }
        policy.strictSafetyMode = false
    }

    func testSameFrameReleaseDropsOKInvalidatedByEarlierEventInBatch() {
        now = 1000.0
        let fsm = GestureStateMachine(clock: { self.now })
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        let term = TargetSnapshot(bundleID: "com.stablyai.orca", pid: 25827, windowTitle: "Orca",
                                  focusedElementFingerprint: "", focusResolved: false, isSecureField: false)
        _ = policy.updateTarget(term)
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.05
        for ev in fsm.applySnapshot([.ok, .left], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.05
        // Release both in one frame; dispatch the way the app does, Left first.
        let batch = fsm.applySnapshot([], source: .iohid).sorted { a, _ in
            if case .shortPress(let b, _, _, _) = a { return b == .left }
            return false
        }
        var sentReturn = false
        for ev in batch {
            if ev.isStaleAction(currentGeneration: fsm.currentGeneration) { continue }
            let res = policy.handleGesture(ev)
            for effect in res.effects {
                if case .invalidateActiveGestures = effect { fsm.invalidateActiveGestures() }
                if case .sendReturn = effect { sentReturn = true }
                if case .sendConfirmReturn = effect { sentReturn = true }
            }
        }
        XCTAssertTrue(policy.tuiArrowMode)
        XCTAssertFalse(sentReturn)
        // Without the stale check the same batch would confirm the option.
        XCTAssertTrue(GestureEvent.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1)
            .isStaleAction(currentGeneration: 2))
        XCTAssertFalse(GestureEvent.upAfterCancel(button: .ok, source: .iohid, generation: 1)
            .isStaleAction(currentGeneration: 2))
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

        // 4. Non-catalog non-secure app (Finder) also supports long-press OK direct confirm!
        _ = policy.updateTarget(finder)
        now += 0.10
        for ev in fsm.applySnapshot([.ok], source: .iohid) { _ = policy.handleGesture(ev) }
        now += 0.85
        for ev in fsm.tick() { _ = policy.handleGesture(ev) }
        XCTAssertTrue(policy.isApprovalHoldReady)
        var sentFinder = false
        for ev in fsm.applySnapshot([], source: .iohid) {
            if policy.handleGesture(ev).effects.contains(.sendConfirmReturn(target: finder)) {
                sentFinder = true
            }
        }
        XCTAssertTrue(sentFinder)
        XCTAssertFalse(policy.isApprovalHoldReady)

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
        XCTAssertTrue(wakeRes.effects.contains(.homeVoiceAsk(text: "帮我总结今天改了什么")))
    }

    func testMultiDeviceControlTargetRoutingLongBackEscapeAndStandaloneVolumeFallback() {
        now = 1400.0
        let fsm = GestureStateMachine(clock: { self.now })
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.homeVoiceAvailable = false
        policy.deviceControlAvailable = true

        // 1. Standalone local Mac volume/mute fallback works even when HomeVoice daemon is offline
        let volUpLocal = policy.handleGesture(.shortPress(button: .volumeUp, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(volUpLocal.effects.contains(.localMedia(.volumeUp)))
        let muteLocal = policy.handleGesture(.shortPress(button: .mute, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(muteLocal.effects.contains(.localMedia(.mute)))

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
        XCTAssertTrue(res.effects.contains(.homeVoiceAsk(text: "输入：line1\nline2\n")))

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

    func testApprovalOptionHandoffVoiceDecisionsAndUniversalCursorDictation() {
        now = 1900.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        policy.workMode = .auto

        let orcaEditable = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "⠋ orca",
            focusedElementFingerprint: "AXTextField||Terminal input",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: true,
            appDisplayName: "Orca"
        )
        let notesEditable = TargetSnapshot(
            bundleID: "com.apple.Notes",
            pid: 4444,
            windowTitle: "备忘录",
            focusedElementFingerprint: "AXTextArea||",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Notes"
        )

        // 1. In Layer A approval overlay, directional keys hand off cleanly via passthroughApproval without auto-arming tuiArrowMode
        _ = policy.updateTarget(orcaEditable)
        let reqOpt = ApprovalRequest(requestID: "req-opt", sessionID: "s1", toolName: "Bash", summary: "npm test", risk: .elevated, createdAt: now, expiresAt: now + 30, workspace: "/work/orca")
        _ = policy.presentApprovalRequest(reqOpt)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 1))
        let handoffRes = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(handoffRes.effects.contains(.passthroughApproval(requestID: "req-opt")))
        XCTAssertEqual(policy.overlay, .none)
        XCTAssertFalse(policy.tuiArrowMode)

        // Manual entry into tuiArrowMode via Netflix survives window-title spinner updates in Orca
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        let spinnerRes = policy.updateTarget(TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "⠙ orca",
            focusedElementFingerprint: "AXTextField||Terminal input",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: true,
            appDisplayName: "Orca"
        ))
        XCTAssertFalse(spinnerRes.effects.contains(.invalidateActiveGestures))
        XCTAssertTrue(policy.tuiArrowMode)

        // Left/Right send navKey and OK confirms Return
        let rightRes = policy.handleGesture(.shortPress(button: .right, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(rightRes.effects.contains(where: { if case .navKey(key: .right, target: _) = $0 { return true }; return false }))
        let okRes = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(okRes.effects.contains(where: { if case .sendReturn = $0 { return true }; return false }))
        XCTAssertFalse(policy.tuiArrowMode)

        // 2. Approval voice decisions: approve, deny, selectOption passthrough, and explicit-prefix customDecision
        let reqVoice1 = ApprovalRequest(requestID: "req-v1", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .elevated, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqVoice1)
        let v1 = policy.authorizeIncomingVoiceStream()!
        XCTAssertEqual(v1.destination, .approvalDecision)
        policy.beginVoiceTranscription(sessionID: v1.sessionID)
        let r1 = policy.handleCompletedTranscription(sessionID: v1.sessionID, rawText: "批准", targetAtStart: v1.target, focusGenerationAtStart: v1.focusGeneration)
        XCTAssertTrue(r1.effects.contains(.resolveApproval(requestID: "req-v1", decision: .allow)))

        let reqVoice2 = ApprovalRequest(requestID: "req-v2", sessionID: "s1", toolName: "Bash", summary: "rm -rf /tmp/a", risk: .destructive, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqVoice2)
        let v2 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: v2.sessionID)
        let r2 = policy.handleCompletedTranscription(sessionID: v2.sessionID, rawText: "回复：不要直接删，先做个备份再执行", targetAtStart: v2.target, focusGenerationAtStart: v2.focusGeneration)
        XCTAssertTrue(r2.effects.contains(.resolveApprovalWithMessage(requestID: "req-v2", decision: .deny, message: "不要直接删，先做个备份再执行")))

        let reqVoice3 = ApprovalRequest(requestID: "req-v3", sessionID: "s1", toolName: "Bash", summary: "git push", risk: .destructive, createdAt: now, expiresAt: now + 30, workspace: "/work/orca")
        _ = policy.presentApprovalRequest(reqVoice3)
        let v3 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: v3.sessionID)
        let r3 = policy.handleCompletedTranscription(sessionID: v3.sessionID, rawText: "选第二个", targetAtStart: v3.target, focusGenerationAtStart: v3.focusGeneration)
        XCTAssertTrue(r3.effects.contains(.passthroughApproval(requestID: "req-v3")))
        XCTAssertFalse(policy.tuiArrowMode)

        // 3. Universal cursor dictation in non-catalog editable app (Notes) even across window-title updates, while blocking ABA switches
        _ = policy.updateTarget(notesEditable)
        let notesAuth = policy.authorizeIncomingVoiceStream()!
        XCTAssertEqual(notesAuth.destination, .codingDraft)
        policy.beginVoiceTranscription(sessionID: notesAuth.sessionID)
        let notesRenamed = TargetSnapshot(
            bundleID: "com.apple.Notes",
            pid: 4444,
            windowTitle: "新标题",
            focusedElementFingerprint: "AXTextArea||",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Notes"
        )
        _ = policy.updateTarget(notesRenamed)
        let notesInsert = policy.handleCompletedTranscription(sessionID: notesAuth.sessionID, rawText: "明天上午十点开会", targetAtStart: notesAuth.target, focusGenerationAtStart: notesAuth.focusGeneration)
        XCTAssertTrue(notesInsert.effects.contains(where: { if case .insertDraft(_, let text, _) = $0 { return text == "明天上午十点开会" }; return false }))

        // Standalone option command ONLY triggers when tuiArrowMode was ALREADY active at mic start (never steals normal prose/dictation)
        _ = policy.updateTarget(orcaEditable)
        let normalProseAuth = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: normalProseAuth.sessionID)
        let normalProseRes = policy.handleCompletedTranscription(sessionID: normalProseAuth.sessionID, rawText: "批准", targetAtStart: normalProseAuth.target, focusGenerationAtStart: normalProseAuth.focusGeneration)
        XCTAssertTrue(normalProseRes.effects.contains(where: { if case .insertDraft(_, let text, _) = $0 { return text == "批准" }; return false }))

        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 3, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        let cmdAuth = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: cmdAuth.sessionID)
        let cmdRes = policy.handleCompletedTranscription(sessionID: cmdAuth.sessionID, rawText: "选第三个", targetAtStart: cmdAuth.target, focusGenerationAtStart: cmdAuth.focusGeneration)
        XCTAssertTrue(cmdRes.effects.contains(.navKey(key: .digit(3), target: orcaEditable)))
        _ = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 4, holdDuration: 0.1))

        XCTAssertNil(ActionPolicyEngine.parseStandaloneApprovalOrOptionCommand(from: "帮我写一个确认按钮和选项列表"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "批准？"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "批准？。"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "为什么要删除这个目录？"))
        XCTAssertEqual(ActionPolicyEngine.parseStandaloneApprovalOrOptionCommand(from: "回复：为什么要删除？"), .reply("为什么要删除？"))
    }

    func testCodexReviewHardeningInvariants() {
        now = 2100.0
        let policy = ActionPolicyEngine(clock: { self.now })
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        policy.workMode = .auto

        let orcaBoxA = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "orca",
            focusedElementFingerprint: "AXTextField||Terminal input|box-a|||10,10,400,40|",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: true,
            appDisplayName: "Orca",
            windowID: 101
        )
        let notesBox1 = TargetSnapshot(
            bundleID: "com.apple.Notes",
            pid: 4444,
            windowTitle: "备忘录",
            focusedElementFingerprint: "AXTextArea|||||300,100,400,300|@0,0,900,700",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Notes",
            windowID: 201
        )
        let notesBox2SameGeomDiffWin = TargetSnapshot(
            bundleID: "com.apple.Notes",
            pid: 4444,
            windowTitle: "备忘录 2",
            focusedElementFingerprint: "AXTextArea|||||300,100,400,300|@0,0,900,700",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Notes",
            windowID: 202
        )

        // 1. Stale tuiArrowMode MUST be cleared by a restricted approval and remain false after passthrough
        _ = policy.updateTarget(orcaBoxA)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 1, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        policy.strictSafetyMode = true
        let reqElev = ApprovalRequest(requestID: "req-strict", sessionID: "s1", toolName: "Bash", summary: "npm test", risk: .elevated, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqElev)
        XCTAssertFalse(policy.tuiArrowMode)
        let vStrict = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: vStrict.sessionID)
        let rVoiceDenyApprove = policy.handleCompletedTranscription(sessionID: vStrict.sessionID, rawText: "批准", targetAtStart: vStrict.target, focusGenerationAtStart: vStrict.focusGeneration)
        XCTAssertFalse(rVoiceDenyApprove.effects.contains(.resolveApproval(requestID: "req-strict", decision: .allow)))
        XCTAssertEqual(policy.overlay, .approval(reqElev))

        // Option handoff under strictSafetyMode is REFUSED so restricted approval limits cannot be bypassed
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 2))
        let rStrictHandoff = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 2, holdDuration: 0.1))
        XCTAssertFalse(rStrictHandoff.effects.contains(.passthroughApproval(requestID: "req-strict")))
        XCTAssertEqual(policy.overlay, .approval(reqElev))
        XCTAssertFalse(policy.tuiArrowMode)
        let vStrictHandoff = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: vStrictHandoff.sessionID)
        let rVoiceHandoff = policy.handleCompletedTranscription(sessionID: vStrictHandoff.sessionID, rawText: "交回终端选选项", targetAtStart: vStrictHandoff.target, focusGenerationAtStart: vStrictHandoff.focusGeneration)
        XCTAssertFalse(rVoiceHandoff.effects.contains(.passthroughApproval(requestID: "req-strict")))
        XCTAssertEqual(policy.overlay, .approval(reqElev))
        _ = policy.expireOrWithdrawApproval(requestID: "req-strict")

        // Question inside approval overlay (even with trailing period) does NOT approve or custom-deny
        let reqQ = ApprovalRequest(requestID: "req-q", sessionID: "s1", toolName: "Bash", summary: "git status", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqQ)
        let vQ = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: vQ.sessionID)
        let rQ = policy.handleCompletedTranscription(sessionID: vQ.sessionID, rawText: "批准？。", targetAtStart: vQ.target, focusGenerationAtStart: vQ.focusGeneration)
        XCTAssertFalse(rQ.effects.contains(where: { if case .resolveApproval = $0 { return true }; return false }))
        XCTAssertEqual(policy.overlay, .approval(reqQ))
        _ = policy.expireOrWithdrawApproval(requestID: "req-q")

        // 2. Toggling tuiArrowMode while in-flight transcription does NOT convert dictation "批准" into sendConfirmReturn
        policy.strictSafetyMode = false
        let inFlightDict = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: inFlightDict.sessionID)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 3, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        let afterToggleRes = policy.handleCompletedTranscription(sessionID: inFlightDict.sessionID, rawText: "批准", targetAtStart: inFlightDict.target, focusGenerationAtStart: inFlightDict.focusGeneration)
        XCTAssertFalse(afterToggleRes.effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))
        XCTAssertTrue(afterToggleRes.effects.contains(where: { if case .insertDraft(_, let t, _) = $0 { return t == "批准" }; return false }))
        _ = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 4, holdDuration: 0.1))

        // 3. Queued approvals: handoff promotes next queued request and keeps tuiArrowMode false so next overlay stays intact
        let q1 = ApprovalRequest(requestID: "q-1", sessionID: "s1", toolName: "Bash", summary: "cmd 1", risk: .low, createdAt: now, expiresAt: now + 30)
        let q2 = ApprovalRequest(requestID: "q-2", sessionID: "s1", toolName: "Bash", summary: "cmd 2", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(q1)
        _ = policy.presentApprovalRequest(q2)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 5))
        let h1 = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 5, holdDuration: 0.1))
        XCTAssertTrue(h1.effects.contains(.passthroughApproval(requestID: "q-1")))
        XCTAssertEqual(policy.overlay, .approval(q2))
        XCTAssertFalse(policy.tuiArrowMode)
        _ = policy.expireOrWithdrawApproval(requestID: "q-2")

        // 4. Button inside allowlisted Orca (isEditableTextFocus: false) does NOT get codingDraft dictation
        let orcaButton = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "orca",
            focusedElementFingerprint: "AXButton||Run||||",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: false,
            isTerminalInput: false,
            appDisplayName: "Orca",
            windowID: 101
        )
        _ = policy.updateTarget(orcaButton)
        let btnVoice = policy.authorizeIncomingVoiceStream()!
        XCTAssertEqual(btnVoice.destination, .homeVoice)
        policy.cancelActiveVoiceAuthorization(sessionID: btnVoice.sessionID)

        // 5. Switching to another window with identical box geometry (windowID 201 -> 202) invalidates stagedDraft Return & delayed dictation
        _ = policy.updateTarget(notesBox1)
        let nAuth = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: nAuth.sessionID)
        let nInsert = policy.handleCompletedTranscription(sessionID: nAuth.sessionID, rawText: "第一条备忘录", targetAtStart: nAuth.target, focusGenerationAtStart: nAuth.focusGeneration)
        guard case .insertDraft(let tok, _, _)? = nInsert.effects.first(where: { if case .insertDraft = $0 { return true }; return false }) else {
            return XCTFail("Expected insertDraft")
        }
        _ = policy.confirmDraftInserted(token: tok, verifiedAXInsertion: true, pastedUnconfirmed: false)
        XCTAssertNotNil(policy.stagedDraft)
        _ = policy.updateTarget(notesBox2SameGeomDiffWin)
        XCTAssertNil(policy.stagedDraft)
        let okAfterSwitch = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 6, holdDuration: 0.1))
        XCTAssertFalse(okAfterSwitch.effects.contains(where: { if case .sendReturn = $0 { return true }; return false }))
        XCTAssertFalse(notesBox1.matchesInputElement(notesBox2SameGeomDiffWin))

        // Unresolved snapshots never match each other
        let unres1 = TargetSnapshot(bundleID: "com.apple.Notes", pid: 4444, focusedElementFingerprint: "", focusResolved: false)
        let unres2 = TargetSnapshot(bundleID: "com.apple.Notes", pid: 4444, focusedElementFingerprint: "", focusResolved: false)
        XCTAssertFalse(unres1.matchesInputElement(unres2))

        // 6. Round-3 regressions:
        // 6a. TargetSnapshot.matchesLiveExecutionTarget requires resolved live focus, matching PID/bundleID, windowID, and same element when resolved
        XCTAssertFalse(notesBox1.matchesLiveExecutionTarget(nil, frontmostBundleID: "com.apple.Notes", frontmostPID: 4444))
        XCTAssertFalse(notesBox1.matchesLiveExecutionTarget(unres1, frontmostBundleID: "com.apple.Notes", frontmostPID: 4444))
        XCTAssertFalse(notesBox1.matchesLiveExecutionTarget(notesBox1, frontmostBundleID: "com.apple.Notes", frontmostPID: 9999))
        let notesNoWid = TargetSnapshot(bundleID: "com.apple.Notes", pid: 4444, windowTitle: "Notes", focusedElementFingerprint: notesBox1.focusedElementFingerprint, focusResolved: true, windowID: nil)
        XCTAssertFalse(notesBox1.matchesLiveExecutionTarget(notesNoWid, frontmostBundleID: "com.apple.Notes", frontmostPID: 4444))
        XCTAssertFalse(notesBox1.matchesLiveExecutionTarget(notesBox2SameGeomDiffWin, frontmostBundleID: "com.apple.Notes", frontmostPID: 4444))
        let notesOtherBoxSameWin = TargetSnapshot(bundleID: "com.apple.Notes", pid: 4444, windowTitle: "备忘录", focusedElementFingerprint: "AXTextField||Search|||10,10,200,30|@0,0,900,700", focusResolved: true, isSecureField: false, isEditableTextFocus: true, isTerminalInput: false, appDisplayName: "Notes", windowID: 201)
        XCTAssertFalse(notesBox1.matchesLiveExecutionTarget(notesOtherBoxSameWin, frontmostBundleID: "com.apple.Notes", frontmostPID: 4444))
        XCTAssertTrue(notesBox1.matchesLiveExecutionTarget(notesOtherBoxSameWin, frontmostBundleID: "com.apple.Notes", frontmostPID: 4444, requireSameElement: false))
        XCTAssertTrue(notesBox1.matchesLiveExecutionTarget(notesBox1, frontmostBundleID: "com.apple.Notes", frontmostPID: 4444))

        // 6b. Question mark after reply prefix ("回复？要不要先等等？" / "回复 要不要先等等？") must NOT trigger custom denial, while explicit colon preserves body
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "回复？要不要先等等？"))
        XCTAssertNil(ActionPolicyEngine.parseStandaloneApprovalOrOptionCommand(from: "回复？要不要先等等？"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "回复 要不要先等等？"))
        XCTAssertNil(ActionPolicyEngine.parseStandaloneApprovalOrOptionCommand(from: "回复 要不要先等等？"))
        XCTAssertEqual(ActionPolicyEngine.parseApprovalVoiceIntent(from: "回复：要不要先跑测试？"), .customDecision("要不要先跑测试？"))
        XCTAssertEqual(ActionPolicyEngine.parseApprovalVoiceIntent(from: "回复 改成只读模式"), .customDecision("改成只读模式"))

        // 6c. TUI option mode authorizes allowlisted non-editable button under .tuiOptionDecision, supports option commands, blocks draft writes
        _ = policy.updateTarget(orcaButton)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 7, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        let tuiBtnVoice = policy.authorizeIncomingVoiceStream()!
        XCTAssertEqual(tuiBtnVoice.destination, .tuiOptionDecision)
        XCTAssertTrue(tuiBtnVoice.tuiArrowModeAtStart)
        policy.beginVoiceTranscription(sessionID: tuiBtnVoice.sessionID)
        let optRes = policy.handleCompletedTranscription(sessionID: tuiBtnVoice.sessionID, rawText: "选第2个", targetAtStart: tuiBtnVoice.target, focusGenerationAtStart: tuiBtnVoice.focusGeneration)
        XCTAssertTrue(optRes.effects.contains(.navKey(key: .digit(2), target: orcaButton)))

        let tuiReplyVoice = policy.authorizeIncomingVoiceStream()!
        XCTAssertEqual(tuiReplyVoice.destination, .tuiOptionDecision)
        policy.beginVoiceTranscription(sessionID: tuiReplyVoice.sessionID)
        let replyBlocked = policy.handleCompletedTranscription(sessionID: tuiReplyVoice.sessionID, rawText: "回复 测试写入按钮", targetAtStart: tuiReplyVoice.target, focusGenerationAtStart: tuiReplyVoice.focusGeneration)
        XCTAssertFalse(replyBlocked.effects.contains(where: { if case .insertDraft = $0 { return true }; return false }))

        let tuiConfirmVoice = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: tuiConfirmVoice.sessionID)
        let voiceConfirmRes = policy.handleCompletedTranscription(sessionID: tuiConfirmVoice.sessionID, rawText: "批准", targetAtStart: tuiConfirmVoice.target, focusGenerationAtStart: tuiConfirmVoice.focusGeneration)
        XCTAssertTrue(voiceConfirmRes.effects.contains(.sendConfirmReturn(target: orcaButton)))
        XCTAssertFalse(voiceConfirmRes.effects.contains(where: { if case .showToast = $0 { return true }; return false }))

        // 6d. Draft OK short press emits .sendReturn without optimistic "已发送" toast
        _ = policy.updateTarget(notesBox1)
        let draftAuth2 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: draftAuth2.sessionID)
        let ins2 = policy.handleCompletedTranscription(sessionID: draftAuth2.sessionID, rawText: "草稿正文", targetAtStart: draftAuth2.target, focusGenerationAtStart: draftAuth2.focusGeneration)
        guard case .insertDraft(let tok2, _, _)? = ins2.effects.first(where: { if case .insertDraft = $0 { return true }; return false }) else {
            return XCTFail("Expected insertDraft for notesBox1")
        }
        _ = policy.confirmDraftInserted(token: tok2, verifiedAXInsertion: true, pastedUnconfirmed: false)
        let okDraftRes = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 8, holdDuration: 0.1))
        XCTAssertTrue(okDraftRes.effects.contains(.sendReturn(target: notesBox1)))
        XCTAssertFalse(okDraftRes.effects.contains(where: { if case .showToast = $0 { return true }; return false }))

        // 7. Round-1 consolidated review regressions:
        // 7a. Long-press OK direct confirmation binds windowID (title change in same windowID survives; switching windowID cancels)
        _ = policy.updateTarget(notesBox1)
        _ = policy.handleGesture(.down(button: .ok, source: .iohid, generation: 20))
        let notesBox1TitleChanged = TargetSnapshot(
            bundleID: notesBox1.bundleID,
            pid: notesBox1.pid,
            windowTitle: "Notes - Updated",
            focusedElementFingerprint: notesBox1.focusedElementFingerprint,
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Notes",
            windowID: 201
        )
        _ = policy.updateTarget(notesBox1TitleChanged)
        let lpSameWinTick = policy.handleGesture(.longPressTriggered(button: .ok, threshold: 0.85, source: .iohid, generation: 20))
        XCTAssertFalse(lpSameWinTick.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("请重新长按") }; return false }))
        _ = policy.updateTarget(notesBox2SameGeomDiffWin)
        XCTAssertTrue(policy.tuiArrowMode == false)
        let lpDiffWinRel = policy.handleGesture(.longPressReleased(button: .ok, holdDuration: 0.9, source: .iohid, generation: 20))
        XCTAssertFalse(lpDiffWinRel.effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))

        // 7b. Approval passthrough binds origin app/terminal and clears stagedDraft when TUI OK confirms
        let reqClaude = ApprovalRequest(requestID: "req-cl-1", sessionID: "s1", toolName: "Bash", summary: "pwd", risk: .low, createdAt: now, expiresAt: now + 30, source: "claude")
        _ = policy.updateTarget(notesBox1)
        _ = policy.presentApprovalRequest(reqClaude)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 21))
        _ = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 21, holdDuration: 0.1))
        XCTAssertFalse(policy.tuiArrowMode, "Non-terminal Notes must not receive Claude TUI arrow handoff")

        // Staged draft cleared on TUI option-mode OK confirmation
        _ = policy.updateTarget(notesBox1)
        let dAuth3 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: dAuth3.sessionID)
        let dIns3 = policy.handleCompletedTranscription(sessionID: dAuth3.sessionID, rawText: "待清除草稿", targetAtStart: dAuth3.target, focusGenerationAtStart: dAuth3.focusGeneration)
        if case .insertDraft(let dTok3, _, _)? = dIns3.effects.first(where: { if case .insertDraft = $0 { return true }; return false }) {
            _ = policy.confirmDraftInserted(token: dTok3, verifiedAXInsertion: true, pastedUnconfirmed: false)
        }
        XCTAssertNotNil(policy.stagedDraft)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 22, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        let okTui = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 23, holdDuration: 0.1))
        XCTAssertTrue(okTui.effects.contains(.sendReturn(target: notesBox1)))
        XCTAssertNil(policy.stagedDraft)
        let secondOk = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 24, holdDuration: 0.1))
        XCTAssertFalse(secondOk.effects.contains(where: { if case .sendReturn = $0 { return true }; return false }))

        // 7c. Alternative/disjunctive questions & hesitation phrases without '?' must NOT deny/close approval
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "批准还是拒绝"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "同意还是取消"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "行不行"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "先等等"))
        let reqAlt = ApprovalRequest(requestID: "req-alt", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqAlt)
        let vAlt = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: vAlt.sessionID)
        let rAlt = policy.handleCompletedTranscription(sessionID: vAlt.sessionID, rawText: "批准还是拒绝", targetAtStart: vAlt.target, focusGenerationAtStart: vAlt.focusGeneration)
        XCTAssertFalse(rAlt.effects.contains(where: { if case .resolveApprovalWithMessage = $0 { return true }; return false }))
        XCTAssertEqual(policy.overlay, .approval(reqAlt))
        _ = policy.expireOrWithdrawApproval(requestID: "req-alt")

        // 7d. Explicit dictation prefix ("输入：...") in local codingDraft strips prefix into focused editable field
        _ = policy.updateTarget(notesBox1)
        let localPrefixAuth = policy.authorizeIncomingVoiceStream()!
        XCTAssertEqual(localPrefixAuth.destination, .codingDraft)
        policy.beginVoiceTranscription(sessionID: localPrefixAuth.sessionID)
        let localPrefixRes = policy.handleCompletedTranscription(sessionID: localPrefixAuth.sessionID, rawText: "输入：明天三点开会", targetAtStart: localPrefixAuth.target, focusGenerationAtStart: localPrefixAuth.focusGeneration)
        XCTAssertTrue(localPrefixRes.effects.contains(where: { if case .insertDraft(_, let txt, _) = $0 { return txt == "明天三点开会" }; return false }))
        _ = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 25, holdDuration: 0.1))

        // 7e. Long-press Back Ctrl+C requires resolved focus
        let ghosttyUnresolved = TargetSnapshot(bundleID: "com.mitchellh.ghostty", pid: 7777, windowTitle: "ghostty", focusedElementFingerprint: "", focusResolved: false)
        _ = policy.updateTarget(ghosttyUnresolved)
        let unresolvedBack = policy.handleGesture(.longPressTriggered(button: .back, threshold: 0.85, source: .iohid, generation: 26))
        XCTAssertFalse(unresolvedBack.effects.contains(where: { if case .sendCtrlC = $0 { return true }; return false }))
        let ghosttyResolved = TargetSnapshot(bundleID: "com.mitchellh.ghostty", pid: 7777, windowTitle: "ghostty", focusedElementFingerprint: "AXTextArea||", focusResolved: true, isEditableTextFocus: true, isTerminalInput: true, windowID: 501)
        _ = policy.updateTarget(ghosttyResolved)
        let resolvedBack = policy.handleGesture(.longPressTriggered(button: .back, threshold: 0.85, source: .iohid, generation: 27))
        XCTAssertTrue(resolvedBack.effects.contains(.sendCtrlC(target: ghosttyResolved)))
        XCTAssertTrue(resolvedBack.effects.contains(.showToast(message: "⌃C 中断 → Ghostty")))

        // 8. Round-2 consolidated review regressions:
        // 8a. Approval handoff rejects mismatched workspace, missing workspace, AND same-window split pane change
        let orcaTerm = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "⠋ orca",
            focusedElementFingerprint: "AXTextField||Terminal input",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: true,
            appDisplayName: "Orca",
            windowID: 807
        )
        let reqWrongWs = ApprovalRequest(requestID: "req-ws-bad", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .low, createdAt: now, expiresAt: now + 30, source: "claude", workspace: "/work/other-repo")
        _ = policy.updateTarget(orcaTerm)
        _ = policy.presentApprovalRequest(reqWrongWs)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 28))
        _ = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 28, holdDuration: 0.1))
        XCTAssertFalse(policy.tuiArrowMode, "Mismatched workspace must NOT auto-arm TUI arrow mode")

        let reqNoWs = ApprovalRequest(requestID: "req-nows", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .low, createdAt: now, expiresAt: now + 30, source: "claude", workspace: nil)
        _ = policy.presentApprovalRequest(reqNoWs)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 29))
        _ = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 29, holdDuration: 0.1))
        XCTAssertFalse(policy.tuiArrowMode, "Unknown workspace must NOT auto-arm TUI arrow mode")

        // Approval handoff emits passthroughApproval and keeps tuiArrowMode false (even when workspace name matches) so unverified panes never receive blind keys
        let orcaPane1 = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "⠋ orca",
            focusedElementFingerprint: "AXTextField||Terminal input||pane-1",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: true,
            appDisplayName: "Orca",
            windowID: 808
        )
        let reqPane1 = ApprovalRequest(requestID: "req-pane1", sessionID: "s1", toolName: "Bash", summary: "pwd", risk: .low, createdAt: now, expiresAt: now + 30, source: "claude", workspace: "/work/orca")
        _ = policy.updateTarget(orcaPane1)
        _ = policy.presentApprovalRequest(reqPane1)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 30))
        let hPane1 = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 30, holdDuration: 0.1))
        XCTAssertTrue(hPane1.effects.contains(.passthroughApproval(requestID: "req-pane1")))
        XCTAssertFalse(policy.tuiArrowMode, "Approval handoff must keep tuiArrowMode false until manual selection")

        // 8b. README examples, hesitation normalization ("请等一下"), and free-form non-directive phrases
        XCTAssertEqual(ActionPolicyEngine.parseApprovalVoiceIntent(from: "交回终端选选项"), .switchToOptions)
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "请等一下"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "我再想想"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "今天天气不错"))
        XCTAssertEqual(ActionPolicyEngine.parseApprovalVoiceIntent(from: "回复：先做个备份再执行"), .customDecision("先做个备份再执行"))
        XCTAssertEqual(ActionPolicyEngine.parseStandaloneApprovalOrOptionCommand(from: "上一个"), .arrow(.up))
        XCTAssertEqual(ActionPolicyEngine.parseStandaloneApprovalOrOptionCommand(from: "下一个"), .arrow(.down))

        // 8c. Explicit dictation prefix preserves trailing punctuation ("输入：明天去不去？")
        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "输入：明天去不去？"), "明天去不去？")
        XCTAssertEqual(ActionPolicyEngine.extractDictateCommand(from: "打字：太好了！"), "太好了！")
        _ = policy.updateTarget(notesBox1)
        let punctAuth = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: punctAuth.sessionID)
        let punctRes = policy.handleCompletedTranscription(sessionID: punctAuth.sessionID, rawText: "输入：明天去不去？", targetAtStart: punctAuth.target, focusGenerationAtStart: punctAuth.focusGeneration)
        XCTAssertTrue(punctRes.effects.contains(where: { if case .insertDraft(_, let t, _) = $0 { return t == "明天去不去？" }; return false }))
        _ = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 31, holdDuration: 0.1))

        // 9. Round-3 consolidated review regressions:
        // 9a. Voice follow-up ("选第2个", "上一个") in TUI option mode MUST preserve bound windowID (same-PID window switch still fails closed)
        let orcaPaneOtherWin = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "orca-other",
            focusedElementFingerprint: "AXTextField||Terminal input||pane-1",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: true,
            appDisplayName: "Orca",
            windowID: 809
        )
        _ = policy.updateTarget(orcaPane1)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 32, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        let tuiOpt1 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: tuiOpt1.sessionID)
        let optSelRes = policy.handleCompletedTranscription(sessionID: tuiOpt1.sessionID, rawText: "选第2个", targetAtStart: tuiOpt1.target, focusGenerationAtStart: tuiOpt1.focusGeneration)
        XCTAssertTrue(optSelRes.effects.contains(.navKey(key: .digit(2), target: orcaPane1)))
        XCTAssertTrue(policy.tuiArrowMode)
        let tuiOpt2 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: tuiOpt2.sessionID)
        let optArrowRes = policy.handleCompletedTranscription(sessionID: tuiOpt2.sessionID, rawText: "上一个", targetAtStart: tuiOpt2.target, focusGenerationAtStart: tuiOpt2.focusGeneration)
        XCTAssertTrue(optArrowRes.effects.contains(.arrowKey(direction: .up, target: orcaPane1)))
        XCTAssertTrue(policy.tuiArrowMode)
        // Start "批准" voice session while still in win 808, then focus changes to same-PID win 809 before transcription finishes -> must exit & block!
        let tuiDelayedConfirm = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: tuiDelayedConfirm.sessionID)
        _ = policy.updateTarget(orcaPaneOtherWin)
        XCTAssertFalse(policy.tuiArrowMode, "Preserved bound windowID must still exit tuiArrowMode on window change")
        let blockedConfirm = policy.handleCompletedTranscription(sessionID: tuiDelayedConfirm.sessionID, rawText: "批准", targetAtStart: tuiDelayedConfirm.target, focusGenerationAtStart: tuiDelayedConfirm.focusGeneration)
        XCTAssertFalse(blockedConfirm.effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))

        // 9b. Unprefixed hesitation & directive utterances must NOT deny/close approval; explicit "回复：" allows even 3-char instructions
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "我还没想好，等会再改成只读"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "先等等吧"))
        XCTAssertNil(ActionPolicyEngine.parseApprovalVoiceIntent(from: "先备份"))
        XCTAssertEqual(ActionPolicyEngine.parseApprovalVoiceIntent(from: "回复：先备份"), .customDecision("先备份"))
        let reqHesitate = ApprovalRequest(requestID: "req-hes", sessionID: "s1", toolName: "Bash", summary: "rm /tmp/x", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqHesitate)
        let vHes = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: vHes.sessionID)
        let rHes = policy.handleCompletedTranscription(sessionID: vHes.sessionID, rawText: "我还没想好，等会再改成只读", targetAtStart: vHes.target, focusGenerationAtStart: vHes.focusGeneration)
        XCTAssertFalse(rHes.effects.contains(where: { if case .resolveApprovalWithMessage = $0 { return true }; return false }))
        XCTAssertEqual(policy.overlay, .approval(reqHesitate))
        _ = policy.expireOrWithdrawApproval(requestID: "req-hes")

        // 9c. Real Unix socketpair non-blocking test verifying ApprovalIPCFraming sends >1200B Chinese message cleanly without truncation
        var sv: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        defer {
            if sv[0] >= 0 { close(sv[0]) }
            if sv[1] >= 0 { close(sv[1]) }
        }
        _ = fcntl(sv[0], F_SETFL, O_NONBLOCK)
        var smallBuf: Int32 = 512
        _ = setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))
        let longTail = "——最终确认步骤：先备份再继续执行！END"
        let longChineseMsg = String(repeating: "请不要直接修改生产配置，先检查差异并输出预览；", count: 30) + longTail
        XCTAssertGreaterThan(longChineseMsg.utf8.count, 1200)
        let encoded = try! ApprovalIPCFraming.encodeResponse(requestID: "req-ipc-long", decision: "deny", message: longChineseMsg)

        let readFD = sv[1]
        var receivedData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 256)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    receivedData.append(contentsOf: buf[0..<n])
                    usleep(1000)
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            readGroup.leave()
        }

        let sentAll = ApprovalIPCFraming.sendAll(fd: sv[0], data: encoded, timeoutMs: 3000)
        close(sv[0])
        sv[0] = -1
        XCTAssertEqual(readGroup.wait(timeout: .now() + 3.0), .success)
        XCTAssertTrue(sentAll)
        XCTAssertEqual(receivedData.last, 0x0A)
        let decodedObj = try! JSONSerialization.jsonObject(with: receivedData.dropLast()) as? [String: Any]
        XCTAssertEqual(decodedObj?["request_id"] as? String, "req-ipc-long")
        XCTAssertEqual(decodedObj?["decision"] as? String, "deny")
        let decodedMsg = decodedObj?["message"] as? String
        XCTAssertEqual(decodedMsg, longChineseMsg)
        XCTAssertTrue(decodedMsg?.hasSuffix(longTail) == true)

        // 10. Round-4 regressions (from clean-branch review):
        // 10a. Non-strict allowAllRemoteApprovals=false destructive request ALSO refuses passthrough (via button OR voice)
        policy.strictSafetyMode = false
        policy.allowAllRemoteApprovals = false
        let reqBlocked = ApprovalRequest(requestID: "req-blk-h", sessionID: "s1", toolName: "Bash", summary: "rm -rf /", risk: .destructive, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqBlocked)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 40))
        let blkBtnHandoff = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 40, holdDuration: 0.1))
        XCTAssertFalse(blkBtnHandoff.effects.contains(.passthroughApproval(requestID: "req-blk-h")))
        XCTAssertEqual(policy.overlay, .approval(reqBlocked))
        let blkVoiceHandoff = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: blkVoiceHandoff.sessionID)
        let blkVoiceRes = policy.handleCompletedTranscription(sessionID: blkVoiceHandoff.sessionID, rawText: "选第1个", targetAtStart: blkVoiceHandoff.target, focusGenerationAtStart: blkVoiceHandoff.focusGeneration)
        XCTAssertFalse(blkVoiceRes.effects.contains(.passthroughApproval(requestID: "req-blk-h")))
        XCTAssertEqual(policy.overlay, .approval(reqBlocked))
        _ = policy.expireOrWithdrawApproval(requestID: "req-blk-h")
        policy.allowAllRemoteApprovals = true

        // 10b. Same-window control switch (notesBox1 -> notesOtherBoxSameWin) cancels direct long-press OK AND cancels TUI option voice session
        _ = policy.updateTarget(notesBox1)
        _ = policy.handleGesture(.down(button: .ok, source: .iohid, generation: 41))
        _ = policy.updateTarget(notesOtherBoxSameWin)
        let lpSwitchTick = policy.handleGesture(.longPressTriggered(button: .ok, threshold: 0.85, source: .iohid, generation: 41))
        XCTAssertFalse(policy.isApprovalHoldReady)
        XCTAssertFalse(lpSwitchTick.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("已达长按阈值") }; return false }))
        let lpSwitchRel = policy.handleGesture(.longPressReleased(button: .ok, holdDuration: 0.9, source: .iohid, generation: 41))
        XCTAssertFalse(lpSwitchRel.effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))

        let orcaPane2SameWin = TargetSnapshot(
            bundleID: "com.stablyai.orca",
            pid: 3333,
            windowTitle: "⠋ orca",
            focusedElementFingerprint: "AXTextField||Terminal input||pane-2",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: true,
            appDisplayName: "Orca",
            windowID: 808
        )
        _ = policy.updateTarget(orcaPane1)
        _ = policy.handleGesture(.shortPress(button: .netflix, source: .iohid, generation: 42, holdDuration: 0.1))
        XCTAssertTrue(policy.tuiArrowMode)
        let paneVoice = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: paneVoice.sessionID)
        let switchPaneRes = policy.updateTarget(orcaPane2SameWin)
        XCTAssertTrue(switchPaneRes.effects.contains(.stopVoiceCapture(cancel: true)) || policy.pendingTranscriptionSessions[paneVoice.sessionID] == nil)
        let blockedPaneVoiceRes = policy.handleCompletedTranscription(sessionID: paneVoice.sessionID, rawText: "批准", targetAtStart: paneVoice.target, focusGenerationAtStart: paneVoice.focusGeneration)
        XCTAssertFalse(blockedPaneVoiceRes.effects.contains(where: { if case .sendConfirmReturn = $0 { return true }; return false }))

        // 10c. Custom voice decision does NOT emit premature "已发送语音决策" toast from policy, and ApprovalIPCFraming.sendAll returns false on closed peer socket
        let reqVoiceToast = ApprovalRequest(requestID: "req-v-toast", sessionID: "s1", toolName: "Bash", summary: "echo hi", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqVoiceToast)
        let vToast = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: vToast.sessionID)
        let rVoiceToast = policy.handleCompletedTranscription(sessionID: vToast.sessionID, rawText: "回复：只检查不写入", targetAtStart: vToast.target, focusGenerationAtStart: vToast.focusGeneration)
        XCTAssertTrue(rVoiceToast.effects.contains(.resolveApprovalWithMessage(requestID: "req-v-toast", decision: .deny, message: "只检查不写入")))
        XCTAssertFalse(rVoiceToast.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("已发送") }; return false }))

        var closedPair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &closedPair), 0)
        close(closedPair[1])
        let closedSendOk = ApprovalIPCFraming.sendAll(fd: closedPair[0], data: encoded, timeoutMs: 200)
        close(closedPair[0])
        XCTAssertFalse(closedSendOk)

        // 11. Round-5 regressions: approve/deny/passthrough NEVER emit premature optimistic success toasts from policy
        let reqToastCheck = ApprovalRequest(requestID: "req-tc", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqToastCheck)
        _ = policy.handleGesture(.down(button: .ok, source: .iohid, generation: 50))
        let resApproveBtn = policy.handleGesture(.shortPress(button: .ok, source: .iohid, generation: 50, holdDuration: 0.1))
        XCTAssertTrue(resApproveBtn.effects.contains(.resolveApproval(requestID: "req-tc", decision: .allow)))
        XCTAssertFalse(resApproveBtn.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("已批准") }; return false }))

        let reqToastDeny = ApprovalRequest(requestID: "req-td", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqToastDeny)
        _ = policy.handleGesture(.down(button: .back, source: .iohid, generation: 51))
        let resDenyBtn = policy.handleGesture(.shortPress(button: .back, source: .iohid, generation: 51, holdDuration: 0.1))
        XCTAssertTrue(resDenyBtn.effects.contains(.resolveApproval(requestID: "req-td", decision: .deny)))
        XCTAssertFalse(resDenyBtn.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("已拒绝") }; return false }))

        let reqToastPass = ApprovalRequest(requestID: "req-tp", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqToastPass)
        _ = policy.handleGesture(.down(button: .down, source: .iohid, generation: 52))
        let resPassBtn = policy.handleGesture(.shortPress(button: .down, source: .iohid, generation: 52, holdDuration: 0.1))
        XCTAssertTrue(resPassBtn.effects.contains(.passthroughApproval(requestID: "req-tp")))
        XCTAssertFalse(resPassBtn.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("已交还终端") }; return false }))

        let reqToastVoice = ApprovalRequest(requestID: "req-tv", sessionID: "s1", toolName: "Bash", summary: "ls", risk: .low, createdAt: now, expiresAt: now + 30)
        _ = policy.presentApprovalRequest(reqToastVoice)
        let vApprove = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: vApprove.sessionID)
        let rVoiceApp = policy.handleCompletedTranscription(sessionID: vApprove.sessionID, rawText: "批准", targetAtStart: vApprove.target, focusGenerationAtStart: vApprove.focusGeneration)
        XCTAssertTrue(rVoiceApp.effects.contains(.resolveApproval(requestID: "req-tv", decision: .allow)))
        XCTAssertFalse(rVoiceApp.effects.contains(where: { if case .showToast(let m) = $0 { return m.contains("已批准") }; return false }))
    }
}
