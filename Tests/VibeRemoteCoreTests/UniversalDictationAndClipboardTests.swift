import XCTest
@testable import VibeRemoteCore

final class UniversalDictationAndClipboardTests: XCTestCase {
    func testCodingOnlyAuthorizesAnyResolvedNonSecureAppWindowIncludingWebArea() {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        policy.workMode = .codingOnly

        // 1. Chrome web canvas / contenteditable reported as non-editable AXWebArea still authorizes dictation
        let chromeWebArea = TargetSnapshot(
            bundleID: "com.google.Chrome",
            pid: 9001,
            windowTitle: "Web Editor",
            focusedElementFingerprint: "AXWebArea||||||0,80,1200,720|501:@0,0,1200,800",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: false,
            isTerminalInput: false,
            appDisplayName: "Google Chrome",
            windowID: 501
        )
        _ = policy.updateTarget(chromeWebArea)
        switch policy.authorizeIncomingVoiceStreamResult() {
        case .success(let session):
            XCTAssertEqual(session.destination, .codingDraft)
            policy.beginVoiceTranscription(sessionID: session.sessionID)
            let res = policy.handleCompletedTranscription(
                sessionID: session.sessionID,
                rawText: "网页里的语音输入测试",
                targetAtStart: session.target,
                focusGenerationAtStart: session.focusGeneration
            )
            XCTAssertTrue(res.effects.contains(where: {
                if case .insertDraft(_, let text, let target) = $0 {
                    return text == "网页里的语音输入测试" && target.bundleID == "com.google.Chrome"
                }
                return false
            }))
        case .failure(let reason):
            XCTFail("Expected codingOnly to authorize resolved non-secure Chrome web area, got \(reason)")
        }

        // 2. Secure field is still strictly blocked
        let secureField = TargetSnapshot(
            bundleID: "com.google.Chrome",
            pid: 9001,
            windowTitle: "Sign In",
            focusedElementFingerprint: "AXTextField|AXSecureTextField|||||100,200,200,32|501:@0,0,1200,800",
            focusResolved: true,
            isSecureField: true,
            isEditableTextFocus: false,
            isTerminalInput: false,
            appDisplayName: "Google Chrome",
            windowID: 501
        )
        _ = policy.updateTarget(secureField)
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.secureInput))

        // 3. Unresolved focus still fails closed with .codingFocusUnresolved
        let unresolved = TargetSnapshot(
            bundleID: "com.google.Chrome",
            pid: 9001,
            windowTitle: "",
            focusedElementFingerprint: "",
            focusResolved: false,
            isSecureField: false
        )
        _ = policy.updateTarget(unresolved)
        XCTAssertEqual(policy.authorizeIncomingVoiceStreamResult(), .failure(.codingFocusUnresolved))
    }

    func testDynamicWebInputGeometryResizeSurvivesDictationAndInserts() {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        policy.workMode = .codingOnly

        let startBox = TargetSnapshot(
            bundleID: "com.google.Chrome",
            pid: 9002,
            windowTitle: "Chat",
            focusedElementFingerprint: "AXTextArea||Message|prompt-textarea|Ask anything||100,600,600,44|701:@0,0,1200,800",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Google Chrome",
            windowID: 701
        )
        let resizedBox = TargetSnapshot(
            bundleID: "com.google.Chrome",
            pid: 9002,
            windowTitle: "Chat",
            focusedElementFingerprint: "AXTextArea||Message|prompt-textarea|Ask anything||100,560,600,84|701:@0,0,1200,800",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Google Chrome",
            windowID: 701
        )
        XCTAssertTrue(startBox.matchesInputElementIgnoringGeometry(resizedBox))

        _ = policy.updateTarget(startBox)
        let session = policy.authorizeIncomingVoiceStream()!
        // Input box resizes mid-recording -> must NOT cancel recording
        let midRes = policy.updateTarget(resizedBox)
        XCTAssertFalse(midRes.effects.contains(.stopVoiceCapture(cancel: true)))
        XCTAssertTrue(policy.isRecording)

        policy.beginVoiceTranscription(sessionID: session.sessionID)
        let doneRes = policy.handleCompletedTranscription(
            sessionID: session.sessionID,
            rawText: "自动增高输入框也能顺利上屏",
            targetAtStart: session.target,
            focusGenerationAtStart: session.focusGeneration
        )
        XCTAssertTrue(doneRes.effects.contains(where: {
            if case .insertDraft(_, let text, _) = $0 { return text == "自动增高输入框也能顺利上屏" }
            return false
        }))
    }

    func testFocusSwitchDuringPendingASRNeverDropsDraftAndPreservesClipboard() {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        policy.workMode = .codingOnly

        let chromeInput = TargetSnapshot(
            bundleID: "com.google.Chrome",
            pid: 9003,
            windowTitle: "Docs",
            focusedElementFingerprint: "AXTextArea||Editor|doc-body|||100,200,600,300|801:@0,0,1200,800",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Google Chrome",
            windowID: 801
        )
        let otherApp = TargetSnapshot(
            bundleID: "com.apple.finder",
            pid: 9004,
            windowTitle: "Finder",
            focusedElementFingerprint: "AXWindow||||||0,0,800,600|802:@0,0,800,600",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: false,
            isTerminalInput: false,
            appDisplayName: "Finder",
            windowID: 802
        )

        _ = policy.updateTarget(chromeInput)
        let session = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: session.sessionID)

        // User switches apps while ASR is still transcribing: never inject into Finder,
        // and keep the session so transcribed text is preserved on the clipboard.
        _ = policy.updateTarget(otherApp)
        XCTAssertNotNil(policy.pendingTranscriptionSessions[session.sessionID])

        let res = policy.handleCompletedTranscription(
            sessionID: session.sessionID,
            rawText: "很长的一段语音转写不能丢",
            targetAtStart: session.target,
            focusGenerationAtStart: session.focusGeneration
        )
        XCTAssertFalse(res.effects.contains(where: { if case .insertDraft = $0 { return true }; return false }))
        XCTAssertTrue(res.effects.contains(where: {
            if case .preserveClipboard(let text, let toast) = $0 {
                return text == "很长的一段语音转写不能丢" && toast.contains("剪贴板")
            }
            return false
        }))
    }

    func testConfirmDraftInsertedReportsClipboardPreservationAndNeverArmsBlindReturn() {
        let policy = ActionPolicyEngine()
        policy.qualificationTier = .native
        policy.accessibilityTrusted = true
        policy.workMode = .codingOnly

        let chrome = TargetSnapshot(
            bundleID: "com.google.Chrome",
            pid: 9005,
            windowTitle: "Chrome",
            focusedElementFingerprint: "AXTextArea||Input|box|||10,10,300,60|901:@0,0,1200,800",
            focusResolved: true,
            isSecureField: false,
            isEditableTextFocus: true,
            isTerminalInput: false,
            appDisplayName: "Google Chrome",
            windowID: 901
        )
        _ = policy.updateTarget(chrome)

        // Failed auto-insert with clipboard preservation
        let s1 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: s1.sessionID)
        let r1 = policy.handleCompletedTranscription(sessionID: s1.sessionID, rawText: "失败兜底文本", targetAtStart: s1.target, focusGenerationAtStart: s1.focusGeneration)
        guard case .insertDraft(let tok1, _, _)? = r1.effects.first(where: { if case .insertDraft = $0 { return true }; return false }) else {
            return XCTFail("Expected insertDraft")
        }
        let c1 = policy.confirmDraftInserted(token: tok1, verifiedAXInsertion: false, pastedUnconfirmed: false, copiedToClipboard: true)
        XCTAssertNil(policy.stagedDraft)
        XCTAssertTrue(c1.effects.contains(where: {
            if case .showToast(let msg) = $0 { return msg.contains("剪贴板") && msg.contains("⌘V") }
            return false
        }))

        // Unconfirmed paste with clipboard backup
        let s2 = policy.authorizeIncomingVoiceStream()!
        policy.beginVoiceTranscription(sessionID: s2.sessionID)
        let r2 = policy.handleCompletedTranscription(sessionID: s2.sessionID, rawText: "粘贴兜底文本", targetAtStart: s2.target, focusGenerationAtStart: s2.focusGeneration)
        guard case .insertDraft(let tok2, _, _)? = r2.effects.first(where: { if case .insertDraft = $0 { return true }; return false }) else {
            return XCTFail("Expected insertDraft")
        }
        let c2 = policy.confirmDraftInserted(token: tok2, verifiedAXInsertion: false, pastedUnconfirmed: true, copiedToClipboard: true)
        XCTAssertNil(policy.stagedDraft)
        XCTAssertTrue(c2.effects.contains(where: {
            if case .showToast(let msg) = $0 { return msg.contains("剪贴板") && msg.contains("Google Chrome") }
            return false
        }))
    }
}
