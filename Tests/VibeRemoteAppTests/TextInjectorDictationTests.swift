import AppKit
import XCTest
@testable import VibeRemoteApp
@testable import VibeRemoteCore

final class TextInjectorDictationTests: XCTestCase {
    func testShouldPreferClipboardPasteForBrowsersWebAndElectronWhileAllowingNativeAX() {
        // Browsers & web/Electron apps must skip fragile AXSelectedText and use Cmd+V directly.
        for bundleID in [
            "com.google.Chrome",
            "com.apple.Safari",
            "company.thebrowser.Browser",
            "com.microsoft.edgemac",
            "com.brave.Browser",
            "org.mozilla.firefox",
            "com.tencent.xinWeChat",
            "com.bytedance.feishu",
            "notion.id",
            "com.tinyspeck.slackmacgap",
            "com.stablyai.orca"
        ] {
            XCTAssertTrue(
                TextInjector.shouldPreferClipboardPaste(
                    bundleID: bundleID,
                    role: "AXTextArea",
                    subrole: "",
                    isTerminal: false,
                    profile: AppSurfaceProfile.defaultCatalog[bundleID],
                    isWebDOMElement: false
                ),
                "Expected clipboard paste preference for \(bundleID)"
            )
        }

        // Any web DOM element or contenteditable container prefers Cmd+V even in unknown host apps.
        XCTAssertTrue(
            TextInjector.shouldPreferClipboardPaste(
                bundleID: "com.example.CustomWebViewApp",
                role: "AXTextArea",
                subrole: "",
                isTerminal: false,
                profile: nil,
                isWebDOMElement: true
            )
        )
        XCTAssertTrue(
            TextInjector.shouldPreferClipboardPaste(
                bundleID: "com.example.CustomApp",
                role: "AXGroup",
                subrole: "AXContentEditable",
                isTerminal: false,
                profile: nil,
                isWebDOMElement: false
            )
        )

        // Native Cocoa editors can still attempt AXSelectedText (with mandatory readback verification).
        XCTAssertFalse(
            TextInjector.shouldPreferClipboardPaste(
                bundleID: "com.apple.Notes",
                role: "AXTextArea",
                subrole: "",
                isTerminal: false,
                profile: nil,
                isWebDOMElement: false
            )
        )
    }

    func testAXReadbackVerificationRejectsSilentNoOpAndAcceptsVerifiedMutation() {
        // Silent no-op (e.g., Chromium returning .success without mutating DOM) MUST return false.
        let unchanged = AXTextState(value: "existing", charCount: 8, selectedLocation: 8, selectedLength: 0)
        XCTAssertFalse(
            TextInjector.didAXInsertionTakeEffect(before: unchanged, after: unchanged, insertedText: "你好世界")
        )

        // Unreadable AX state cannot confirm insertion.
        let unreadable = AXTextState(value: nil, charCount: nil, selectedLocation: nil, selectedLength: nil)
        XCTAssertFalse(
            TextInjector.didAXInsertionTakeEffect(before: unreadable, after: unreadable, insertedText: "你好世界")
        )

        // Verified AXValue append passes.
        let afterAppend = AXTextState(value: "existing你好世界", charCount: 12, selectedLocation: 12, selectedLength: 0)
        XCTAssertTrue(
            TextInjector.didAXInsertionTakeEffect(before: unchanged, after: afterAppend, insertedText: "你好世界")
        )

        // Verified AXNumberOfCharacters growth when AXValue is omitted passes.
        let countBefore = AXTextState(value: nil, charCount: 10, selectedLocation: 10, selectedLength: 0)
        let countAfter = AXTextState(value: nil, charCount: 14, selectedLocation: 14, selectedLength: 0)
        XCTAssertTrue(
            TextInjector.didAXInsertionTakeEffect(before: countBefore, after: countAfter, insertedText: "测试文本")
        )

        // Replacing selected text with identical string verifies caret advanced past replacement.
        let selBefore = AXTextState(value: "hello", charCount: 5, selectedLocation: 0, selectedLength: 5)
        let selAfter = AXTextState(value: "hello", charCount: 5, selectedLocation: 5, selectedLength: 0)
        XCTAssertTrue(
            TextInjector.didAXInsertionTakeEffect(before: selBefore, after: selAfter, insertedText: "hello")
        )
    }

    func testPreserveTextOnIsolatedPasteboardWritesPlainTextWithoutTouchingSystemClipboard() {
        let injector = TextInjector()
        let uniquePB = NSPasteboard.withUniqueName()
        defer { uniquePB.releaseGlobally() }

        XCTAssertTrue(injector.preserveText("保留到剪贴板的语音内容", on: uniquePB))
        XCTAssertEqual(uniquePB.string(forType: .string), "保留到剪贴板的语音内容")
        XCTAssertFalse(injector.preserveText("", on: uniquePB))
    }
}
