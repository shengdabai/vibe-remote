import AppKit
import ApplicationServices
import Carbon
import Foundation
import VibeRemoteCore

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

public enum DraftInsertionOutcome: String, Equatable, Sendable {
    case confirmedAX
    case pastedUnconfirmed
    case copiedToClipboard
    case failed
}

public struct AXTextState: Equatable, Sendable {
    public let value: String?
    public let charCount: Int?
    public let selectedLocation: Int?
    public let selectedLength: Int?

    public init(value: String? = nil, charCount: Int? = nil, selectedLocation: Int? = nil, selectedLength: Int? = nil) {
        self.value = value
        self.charCount = charCount
        self.selectedLocation = selectedLocation
        self.selectedLength = selectedLength
    }

    public var isReadable: Bool {
        value != nil || charCount != nil
    }
}

public final class TextInjector {
    private static let ephemeralPasteType = NSPasteboard.PasteboardType("com.viberemote.ephemeral-paste")
    private static let webOrRichEditorBundleIDs: Set<String> = [
        // Browsers (AXSelectedText frequently returns .success without mutating DOM / React state)
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
        "com.kagi.kagimacOS",
        "ai.perplexity.comet",
        "com.sigmaos.sigmaos.macos",
        "net.waterfox.waterfox",
        // Electron / WebView / rich-editor chat & productivity tools
        "com.tencent.xinWeChat",
        "com.tencent.WeWorkMac",
        "com.electron.lark",
        "com.larksuite.larkApp",
        "com.bytedance.feishu",
        "com.dingtalk.mac",
        "notion.id",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "md.obsidian",
        "com.linear",
        "com.figma.Desktop",
        "ru.keepcoder.Telegram",
        "com.openai.chat",
        "com.openai.codex",
        "com.anthropic.claudefordesktop",
        "com.google.antigravity",
        "com.todesktop.230313mzl4w4u92",
        "com.microsoft.VSCode",
        "com.stablyai.orca",
        "com.claudepot.app"
    ]
    private static let containerPasteOnlyRoles: Set<String> = [
        "AXWebArea", "AXGroup", "AXScrollArea", "AXWindow", "AXStaticText"
    ]
    private let pasteLock = NSLock()
    private let pinLock = NSLock()
    private var pinnedElements: [String: (element: AXUIElement, windowID: UInt32?, bundleID: String, pid: pid_t)] = [:]
    private var clipboardTransactionSeq: UInt64 = 0
    private var preservedOriginalClipboard: [[NSPasteboard.PasteboardType: Data]]?
    private var activeTempPasteboardChangeCount: Int?
    private var activeTempPasteboardToken: String?
    private var failedRestoreChangeCount: Int?
    private var manualAXEnabledPIDs: Set<pid_t> = []
    private var manualAXLastFailTime: [pid_t: TimeInterval] = [:]
    public var onUnobservedPaste: ((TargetSnapshot, String) -> Void)?

    public init() {}

    public static func shouldPreferClipboardPaste(
        bundleID: String,
        role: String,
        subrole: String = "",
        isTerminal: Bool,
        profile: AppSurfaceProfile?,
        isWebDOMElement: Bool
    ) -> Bool {
        if isTerminal || profile?.isTerminal == true || profile?.avoidAXSelectedText == true {
            return true
        }
        if webOrRichEditorBundleIDs.contains(bundleID) {
            return true
        }
        if isWebDOMElement || subrole == "AXContentEditable" {
            return true
        }
        return containerPasteOnlyRoles.contains(role)
    }

    /// Verifies that an AX insertion or Cmd+V paste actually mutated the element's text state.
    public static func didAXInsertionTakeEffect(
        before: AXTextState,
        after: AXTextState,
        insertedText: String
    ) -> Bool {
        guard !insertedText.isEmpty else { return false }
        let insertedUTF16 = insertedText.utf16.count
        let replacedLen = max(0, before.selectedLength ?? 0)

        if let bVal = before.value, let aVal = after.value {
            if aVal != bVal {
                if aVal.contains(insertedText) {
                    return true
                }
                let normalizedInserted = insertedText.replacingOccurrences(of: "\r\n", with: "\n")
                let normalizedAfter = aVal.replacingOccurrences(of: "\r\n", with: "\n")
                if normalizedAfter.contains(normalizedInserted) {
                    return true
                }
                let expectedMin = bVal.utf16.count - replacedLen + normalizedInserted.utf16.count
                return normalizedAfter.utf16.count >= expectedMin && normalizedAfter.utf16.count > bVal.utf16.count - replacedLen
            }
            if replacedLen == insertedUTF16,
               let bLoc = before.selectedLocation,
               let aLoc = after.selectedLocation,
               (after.selectedLength ?? 0) == 0,
               aLoc == bLoc + insertedUTF16 {
                return true
            }
            return false
        }

        if let bCount = before.charCount, let aCount = after.charCount {
            let expectedMin = bCount - replacedLen + insertedUTF16
            if aCount >= expectedMin && aCount > bCount - replacedLen {
                return true
            }
            if replacedLen == insertedUTF16,
               let bLoc = before.selectedLocation,
               let aLoc = after.selectedLocation,
               (after.selectedLength ?? 0) == 0,
               aLoc == bLoc + insertedUTF16 {
                return true
            }
            return false
        }

        return false
    }

    private func isWebDOMElement(_ axElem: AXUIElement) -> Bool {
        var domObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(axElem, "AXDOMIdentifier" as CFString, &domObj) == .success {
            return true
        }
        domObj = nil
        if AXUIElementCopyAttributeValue(axElem, "AXDOMClassList" as CFString, &domObj) == .success {
            return true
        }
        domObj = nil
        if AXUIElementCopyAttributeValue(axElem, "AXLoaded" as CFString, &domObj) == .success {
            return true
        }
        var cur: AXUIElement = axElem
        for _ in 0..<4 {
            var parentObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &parentObj) == .success,
                  let parentVal = parentObj,
                  CFGetTypeID(parentVal) == AXUIElementGetTypeID() else {
                break
            }
            let parent = parentVal as! AXUIElement
            var roleObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(parent, kAXRoleAttribute as CFString, &roleObj) == .success,
               (roleObj as? String) == "AXWebArea" {
                return true
            }
            cur = parent
        }
        return false
    }

    private func readAXTextState(_ axElem: AXUIElement) -> AXTextState {
        var valObj: CFTypeRef?
        let val = (AXUIElementCopyAttributeValue(axElem, kAXValueAttribute as CFString, &valObj) == .success)
            ? (valObj as? String)
            : nil
        var countObj: CFTypeRef?
        let count = (AXUIElementCopyAttributeValue(axElem, kAXNumberOfCharactersAttribute as CFString, &countObj) == .success)
            ? (countObj as? Int)
            : nil
        var rangeObj: CFTypeRef?
        var loc: Int?
        var len: Int?
        if AXUIElementCopyAttributeValue(axElem, kAXSelectedTextRangeAttribute as CFString, &rangeObj) == .success,
           let rVal = rangeObj,
           CFGetTypeID(rVal) == AXValueGetTypeID() {
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(rVal as! AXValue, .cfRange, &cfRange) {
                loc = cfRange.location
                len = cfRange.length
            }
        }
        return AXTextState(value: val, charCount: count, selectedLocation: loc, selectedLength: len)
    }

    @discardableResult
    public func preserveTextOnClipboard(_ text: String) -> Bool {
        preserveText(text, on: .general)
    }

    @discardableResult
    public func preserveText(_ text: String, on pb: NSPasteboard) -> Bool {
        guard !text.isEmpty else { return false }
        pasteLock.lock()
        defer { pasteLock.unlock() }
        return preserveTextLocked(text, on: pb)
    }

    private func preserveTextLocked(_ text: String, on pb: NSPasteboard) -> Bool {
        clipboardTransactionSeq &+= 1
        preservedOriginalClipboard = nil
        activeTempPasteboardChangeCount = nil
        activeTempPasteboardToken = nil
        failedRestoreChangeCount = nil
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        pb.clearContents()
        return pb.writeObjects([item])
    }

    private func promoteEphemeralClipboardToPermanent(
        pb: NSPasteboard,
        txSeq: UInt64,
        ownedChangeCount: Int,
        markerToken: String
    ) {
        pasteLock.lock()
        defer { pasteLock.unlock() }
        guard clipboardTransactionSeq == txSeq,
              pb.changeCount == ownedChangeCount,
              pb.string(forType: Self.ephemeralPasteType) == markerToken else {
            return
        }
        preservedOriginalClipboard = nil
        activeTempPasteboardChangeCount = nil
        activeTempPasteboardToken = nil
        failedRestoreChangeCount = nil
    }

    public func resetManualAXCache() {
        manualAXEnabledPIDs.removeAll()
        manualAXLastFailTime.removeAll()
    }

    private func safeRoundedInt(_ value: CGFloat) -> Int? {
        guard value.isFinite else { return nil }
        return Int(exactly: value.rounded())
    }

    private func resolveWindowID(_ element: AXUIElement) -> UInt32? {
        var wid: CGWindowID = 0
        let err = _AXUIElementGetWindow(element, &wid)
        guard err == .success, wid != 0 else { return nil }
        return UInt32(wid)
    }

    private func formatRectGeometry(_ pt: CGPoint, _ sz: CGSize) -> String {
        guard let x = safeRoundedInt(pt.x),
              let y = safeRoundedInt(pt.y),
              let w = safeRoundedInt(sz.width),
              let h = safeRoundedInt(sz.height) else {
            return "geom=na"
        }
        return "\(x),\(y),\(w),\(h)"
    }

    public func pinFocusedElement(forKey key: String, expectedTarget: TargetSnapshot) {
        let liveCapture = captureCurrentTargetWithElement()
        guard let snap = liveCapture.snapshot,
              let elem = liveCapture.element,
              snap.focusResolved,
              !snap.isSecureField,
              !isElementSecure(elem),
              snap.bundleID == expectedTarget.bundleID,
              snap.pid == expectedTarget.pid,
              snap.windowID == expectedTarget.windowID,
              snap.matchesSameBoundControl(expectedTarget) else {
            return
        }
        pinLock.lock()
        if pinnedElements.count >= 32 {
            pinnedElements.removeAll()
        }
        pinnedElements[key] = (elem, snap.windowID, snap.bundleID, snap.pid)
        pinLock.unlock()
    }

    public func verifyPinnedElement(forKey key: String, expectedTarget: TargetSnapshot, consume: Bool = false) -> Bool {
        pinLock.lock()
        let pinned = consume ? pinnedElements.removeValue(forKey: key) : pinnedElements[key]
        pinLock.unlock()
        guard let pinned,
              !isSecureInputActive(),
              hasAccessibilityPermission(prompt: false),
              let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier == expectedTarget.bundleID,
              frontApp.processIdentifier == expectedTarget.pid else {
            return false
        }
        let liveCapture = captureCurrentTargetWithElement()
        guard let live = liveCapture.snapshot,
              let liveElem = liveCapture.element,
              live.focusResolved,
              !live.isSecureField,
              !isElementSecure(liveElem),
              live.matchesSameBoundControl(expectedTarget),
              pinned.bundleID == live.bundleID,
              pinned.pid == live.pid,
              pinned.windowID == live.windowID,
              CFEqual(pinned.element, liveElem) else {
            return false
        }
        return true
    }

    public func unpinElement(forKey key: String) {
        pinLock.lock()
        pinnedElements.removeValue(forKey: key)
        pinLock.unlock()
    }

    public func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    private func isElementSecure(_ axElem: AXUIElement) -> Bool {
        var subroleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(axElem, kAXSubroleAttribute as CFString, &subroleObj) == .success,
           (subroleObj as? String) == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        return false
    }

    public func captureCurrentTargetWithElement() -> (snapshot: TargetSnapshot?, element: AXUIElement?, running: [String]) {
        let runningApps = NSWorkspace.shared.runningApplications
        let running = runningApps.compactMap { $0.bundleIdentifier }
        let runningPIDs = Set(runningApps.map { $0.processIdentifier })
        manualAXEnabledPIDs = manualAXEnabledPIDs.intersection(runningPIDs)
        manualAXLastFailTime = manualAXLastFailTime.filter { runningPIDs.contains($0.key) }

        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier else {
            return (nil, nil, running)
        }

        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)

        var windowTitle = ""
        var windowResolved = false
        var windowBoxKey = ""
        var resolvedWindowID: UInt32?
        var windowObj: CFTypeRef?
        func extractWindowMeta(_ win: AXUIElement) -> (title: String, boxKey: String, windowID: UInt32?) {
            var titleObj: CFTypeRef?
            var winIDObj: CFTypeRef?
            var posObj: CFTypeRef?
            var sizeObj: CFTypeRef?
            let title = (AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleObj) == .success ? (titleObj as? String) : nil) ?? ""
            let winIDAttr = (AXUIElementCopyAttributeValue(win, kAXIdentifierAttribute as CFString, &winIDObj) == .success ? (winIDObj as? String) : nil) ?? ""
            let cgWid = resolveWindowID(win)
            var pt = CGPoint.zero
            var sz = CGSize.zero
            var hasPos = false
            var hasSize = false
            if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posObj) == .success,
               let posVal = posObj, CFGetTypeID(posVal) == AXValueGetTypeID() {
                hasPos = AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
            }
            if AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeObj) == .success,
               let sizeVal = sizeObj, CFGetTypeID(sizeVal) == AXValueGetTypeID() {
                hasSize = AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
            }
            let geom = (hasPos && hasSize) ? formatRectGeometry(pt, sz) : "geom=na"
            let widTag = cgWid.map(String.init) ?? "nowid"
            return (title, "\(widTag):\(winIDAttr)@\(geom)", cgWid)
        }
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowObj) == .success,
           let win = windowObj {
            windowResolved = true
            let meta = extractWindowMeta(win as! AXUIElement)
            windowTitle = meta.title
            windowBoxKey = meta.boxKey
            resolvedWindowID = meta.windowID
        }

        var elemObj: CFTypeRef?
        var elemResult = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &elemObj)
        let initialElemIsWindowOnly: Bool = {
            guard elemResult == .success, let el = elemObj, CFGetTypeID(el) == AXUIElementGetTypeID() else { return false }
            var rObj: CFTypeRef?
            let r = (AXUIElementCopyAttributeValue(el as! AXUIElement, kAXRoleAttribute as CFString, &rObj) == .success) ? (rObj as? String) : nil
            return r == "AXWindow"
        }()
        let needsManualAXHydration = (elemResult != .success) || (Self.webOrRichEditorBundleIDs.contains(bundleID) && initialElemIsWindowOnly)
        if needsManualAXHydration && !manualAXEnabledPIDs.contains(pid) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - (manualAXLastFailTime[pid] ?? -10.0) >= 2.0 {
                let r1 = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                let r2 = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                if r1 == .success || r2 == .success {
                    elemObj = nil
                    elemResult = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &elemObj)
                    if !windowResolved {
                        var retryWinObj: CFTypeRef?
                        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &retryWinObj) == .success,
                           let win = retryWinObj {
                            windowResolved = true
                            let meta = extractWindowMeta(win as! AXUIElement)
                            windowTitle = meta.title
                            windowBoxKey = meta.boxKey
                            resolvedWindowID = meta.windowID
                        }
                    }
                    if elemResult == .success && elemObj != nil {
                        manualAXEnabledPIDs.insert(pid)
                        manualAXLastFailTime.removeValue(forKey: pid)
                    } else {
                        manualAXLastFailTime[pid] = now
                    }
                } else {
                    manualAXLastFailTime[pid] = now
                }
            }
        }

        if elemResult != .success || elemObj == nil {
            let sysWide = AXUIElementCreateSystemWide()
            var sysElemObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &sysElemObj) == .success,
               let sysVal = sysElemObj,
               CFGetTypeID(sysVal) == AXUIElementGetTypeID() {
                var sysPid: pid_t = 0
                if AXUIElementGetPid(sysVal as! AXUIElement, &sysPid) == .success, sysPid == pid {
                    elemObj = sysVal
                    elemResult = .success
                }
            }
        }
        if (elemResult != .success || elemObj == nil), windowResolved, let win = windowObj {
            elemObj = win
            elemResult = .success
        }

        var elemFingerprint = ""
        var isSecureField = false
        var isEditableTextFocus = false
        var isTerminalInput = false
        var focusedElement: AXUIElement?
        if elemResult == .success, let elem = elemObj {
            let axElem = elem as! AXUIElement
            focusedElement = axElem
            if resolvedWindowID == nil {
                resolvedWindowID = resolveWindowID(axElem)
            }
            var roleObj: CFTypeRef?
            var subroleObj: CFTypeRef?
            var descObj: CFTypeRef?
            var titleObj: CFTypeRef?
            var idObj: CFTypeRef?
            var placeholderObj: CFTypeRef?
            var posObj: CFTypeRef?
            var sizeObj: CFTypeRef?
            var editableObj: CFTypeRef?
            var enabledObj: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(axElem, kAXRoleAttribute as CFString, &roleObj) == .success ? (roleObj as? String) : nil) ?? ""
            let subrole = (AXUIElementCopyAttributeValue(axElem, kAXSubroleAttribute as CFString, &subroleObj) == .success ? (subroleObj as? String) : nil) ?? ""
            let desc = (AXUIElementCopyAttributeValue(axElem, kAXDescriptionAttribute as CFString, &descObj) == .success ? (descObj as? String) : nil) ?? ""
            let elemTitle = (AXUIElementCopyAttributeValue(axElem, kAXTitleAttribute as CFString, &titleObj) == .success ? (titleObj as? String) : nil) ?? ""
            let elemIdentifier = (AXUIElementCopyAttributeValue(axElem, kAXIdentifierAttribute as CFString, &idObj) == .success ? (idObj as? String) : nil) ?? ""
            let elemPlaceholder = (AXUIElementCopyAttributeValue(axElem, "AXPlaceholderValue" as CFString, &placeholderObj) == .success ? (placeholderObj as? String) : nil) ?? ""
            var elemPt = CGPoint.zero
            var elemSz = CGSize.zero
            var hasElemPos = false
            var hasElemSize = false
            if AXUIElementCopyAttributeValue(axElem, kAXPositionAttribute as CFString, &posObj) == .success,
               let pVal = posObj, CFGetTypeID(pVal) == AXValueGetTypeID() {
                hasElemPos = AXValueGetValue(pVal as! AXValue, .cgPoint, &elemPt)
            }
            if AXUIElementCopyAttributeValue(axElem, kAXSizeAttribute as CFString, &sizeObj) == .success,
               let sVal = sizeObj, CFGetTypeID(sVal) == AXValueGetTypeID() {
                hasElemSize = AXValueGetValue(sVal as! AXValue, .cgSize, &elemSz)
            }
            let axEditable = (AXUIElementCopyAttributeValue(axElem, "AXEditable" as CFString, &editableObj) == .success ? (editableObj as? Bool) : nil) ?? false
            let axEnabled = (AXUIElementCopyAttributeValue(axElem, kAXEnabledAttribute as CFString, &enabledObj) == .success ? (enabledObj as? Bool) : nil) ?? true
            isSecureField = (subrole == (kAXSecureTextFieldSubrole as String))
            let elemGeometry = (hasElemPos && hasElemSize) ? formatRectGeometry(elemPt, elemSz) : "geom=na"
            elemFingerprint = "\(role)|\(subrole)|\(desc)|\(elemIdentifier)|\(elemPlaceholder)|\(elemTitle)|\(elemGeometry)|\(windowBoxKey)"

            let nonTextControlRoles: Set<String> = [
                "AXWindow", "AXButton", "AXOutline",
                "AXTable", "AXList", "AXMenu", "AXMenuBar", "AXMenuItem", "AXToolbar",
                "AXSplitGroup", "AXTabGroup", "AXSlider",
                "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
                "AXImage", "AXProgressIndicator", "AXIncrementor", "AXLink",
                "AXHeading", "AXSplitter", "AXBusyIndicator", "AXDisclosureTriangle",
                "AXColorWell", "AXSheet"
            ]
            let webEditableContainerRoles: Set<String> = ["AXGroup", "AXWebArea", "AXScrollArea", "AXGenericElement", "AXStaticText"]
            let terminalTextContainerRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXGroup", "AXScrollArea"]
            let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField"]
            let explicitTerminalLabel = (desc.localizedCaseInsensitiveContains("terminal input") || elemTitle.localizedCaseInsensitiveContains("terminal input"))
                && terminalTextContainerRoles.contains(role)
                && axEnabled
            let catalogTerminalFocused = (AppSurfaceProfile.defaultCatalog[bundleID]?.isTerminal == true) && terminalTextContainerRoles.contains(role)
            if explicitTerminalLabel || catalogTerminalFocused {
                isTerminalInput = true
            }
            if !isSecureField && !isSecureInputActive() && axEnabled && !isElementSecure(axElem) {
                if isTerminalInput {
                    isEditableTextFocus = true
                } else {
                    var selectedSettable = DarwinBoolean(false)
                    let hasSettableSelected = AXUIElementIsAttributeSettable(axElem, kAXSelectedTextAttribute as CFString, &selectedSettable) == .success && selectedSettable.boolValue
                    var valueSettable = DarwinBoolean(false)
                    let hasSettableValue = AXUIElementIsAttributeSettable(axElem, kAXValueAttribute as CFString, &valueSettable) == .success && valueSettable.boolValue
                    if textInputRoles.contains(role) && (axEditable || hasSettableSelected || hasSettableValue || isWebDOMElement(axElem)) {
                        isEditableTextFocus = true
                    } else if role == "AXComboBox" && (axEditable || hasSettableSelected || hasSettableValue) {
                        isEditableTextFocus = true
                    } else if subrole == "AXContentEditable" {
                        isEditableTextFocus = true
                    } else if axEditable && webEditableContainerRoles.contains(role) {
                        isEditableTextFocus = true
                    } else if axEditable && (hasSettableSelected || hasSettableValue) && !nonTextControlRoles.contains(role) {
                        isEditableTextFocus = true
                    }
                }
            }
        }

        let focusResolved = windowResolved && (focusedElement != nil)
        let snap = TargetSnapshot(
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            focusedElementFingerprint: elemFingerprint,
            focusResolved: focusResolved,
            isSecureField: isSecureField,
            isEditableTextFocus: isEditableTextFocus,
            isTerminalInput: isTerminalInput,
            appDisplayName: app.localizedName ?? bundleID,
            windowID: resolvedWindowID
        )
        return (snap, focusedElement, running)
    }

    public func captureCurrentTarget() -> (TargetSnapshot?, [String]) {
        let cap = captureCurrentTargetWithElement()
        return (cap.snapshot, cap.running)
    }

    public func insertDraft(
        _ text: String,
        expectedTarget: TargetSnapshot,
        profile: AppSurfaceProfile?,
        pinKey: String? = nil,
        saveDraftPinKey: String? = nil,
        allowUniversalPaste: Bool = false
    ) -> DraftInsertionOutcome {
        let isTerm = expectedTarget.isTerminalInput || (profile?.isTerminal == true)
        let parts = expectedTarget.focusedElementFingerprint.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let role = parts.first.map(String.init) ?? ""
        let subrole = (parts.count > 1) ? String(parts[1]) : ""
        let preferPaste = Self.shouldPreferClipboardPaste(
            bundleID: expectedTarget.bundleID,
            role: role,
            subrole: subrole,
            isTerminal: isTerm,
            profile: profile,
            isWebDOMElement: false
        )
        return performInsertion(
            text,
            expectedTarget: expectedTarget,
            profile: profile,
            useAXSelectedText: !preferPaste,
            pinKey: pinKey,
            saveDraftPinKey: saveDraftPinKey,
            allowUniversalPaste: allowUniversalPaste
        )
    }

    public func insertTextIntoCurrentFocus(_ text: String) -> DraftInsertionOutcome {
        guard !text.isEmpty else { return .failed }
        guard hasAccessibilityPermission(prompt: false), !isSecureInputActive() else {
            return preserveTextOnClipboard(text) ? .copiedToClipboard : .failed
        }
        let liveCapture = captureCurrentTargetWithElement()
        guard let live = liveCapture.snapshot,
              live.focusResolved,
              !live.isSecureField,
              liveCapture.element != nil else {
            return preserveTextOnClipboard(text) ? .copiedToClipboard : .failed
        }
        let profile = AppSurfaceProfile.defaultCatalog[live.bundleID]
        return insertDraft(text, expectedTarget: live, profile: profile, allowUniversalPaste: true)
    }

    private func performInsertion(
        _ text: String,
        expectedTarget: TargetSnapshot,
        profile: AppSurfaceProfile?,
        useAXSelectedText: Bool,
        pinKey: String? = nil,
        saveDraftPinKey: String? = nil,
        allowUniversalPaste: Bool = false
    ) -> DraftInsertionOutcome {
        func fallbackCopyToClipboard() -> DraftInsertionOutcome {
            preserveTextOnClipboard(text) ? .copiedToClipboard : .failed
        }
        guard !text.isEmpty else { return .failed }
        guard !isSecureInputActive() else { return fallbackCopyToClipboard() }
        let liveCapture = captureCurrentTargetWithElement()
        guard let live = liveCapture.snapshot,
              live.focusResolved,
              !live.isSecureField,
              let axElem = liveCapture.element,
              !isElementSecure(axElem) else {
            return fallbackCopyToClipboard()
        }
        let exactElementMatch = live.matchesInputElement(expectedTarget)
        let sameControlIgnoringGeom = live.matchesInputElementIgnoringGeometry(expectedTarget)
        let sameAppAndWindow = (
            live.bundleID == expectedTarget.bundleID
            && live.pid == expectedTarget.pid
            && (expectedTarget.windowID == nil || live.windowID == expectedTarget.windowID)
        )
        guard sameAppAndWindow else {
            return fallbackCopyToClipboard()
        }
        let editableOrAllowed = live.isEditableTextFocus || live.isTerminalInput || allowUniversalPaste
        guard editableOrAllowed else {
            return fallbackCopyToClipboard()
        }
        var pinMatchesExactly = true
        if let pinKey {
            pinLock.lock()
            let pinned = pinnedElements.removeValue(forKey: pinKey)
            pinLock.unlock()
            if let pinned,
               pinned.bundleID == live.bundleID,
               pinned.pid == live.pid,
               pinned.windowID == live.windowID,
               CFEqual(pinned.element, axElem) {
                pinMatchesExactly = true
            } else {
                pinMatchesExactly = false
            }
        }
        guard exactElementMatch || sameControlIgnoringGeom || allowUniversalPaste else {
            return fallbackCopyToClipboard()
        }

        let liveIsWebDOM = isWebDOMElement(axElem)
        let liveParts = live.focusedElementFingerprint.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        let liveRole = liveParts.first.map(String.init) ?? ""
        let liveSubrole = (liveParts.count > 1) ? String(liveParts[1]) : ""
        let allowAXAttempt = useAXSelectedText
            && exactElementMatch
            && pinMatchesExactly
            && (live.isEditableTextFocus || live.isTerminalInput)
            && !Self.shouldPreferClipboardPaste(
                bundleID: live.bundleID,
                role: liveRole,
                subrole: liveSubrole,
                isTerminal: live.isTerminalInput,
                profile: profile,
                isWebDOMElement: liveIsWebDOM
            )

        // 1. Try AXSelectedText ONLY for verified native non-web surfaces, with mandatory readback verification.
        if allowAXAttempt {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(axElem, kAXSelectedTextAttribute as CFString, &settable) == .success,
               settable.boolValue {
                let recheck = captureCurrentTargetWithElement()
                if !isSecureInputActive(),
                   let recheckElem = recheck.element,
                   CFEqual(axElem, recheckElem),
                   !isElementSecure(recheckElem),
                   recheck.snapshot?.isSecureField != true,
                   recheck.snapshot?.matchesInputElement(expectedTarget) == true {
                    let beforeState = readAXTextState(recheckElem)
                    if beforeState.isReadable,
                       AXUIElementSetAttributeValue(recheckElem, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success {
                        let afterState = readAXTextState(recheckElem)
                        if Self.didAXInsertionTakeEffect(before: beforeState, after: afterState, insertedText: text) {
                            if let saveDraftPinKey {
                                pinLock.lock()
                                if pinnedElements.count >= 32 {
                                    pinnedElements.removeAll()
                                }
                                pinnedElements["draft:\(saveDraftPinKey)"] = (recheckElem, recheck.snapshot?.windowID, live.bundleID, live.pid)
                                pinLock.unlock()
                            }
                            return .confirmedAX
                        }
                    }
                }
            }
        }

        // 2. Universal Cmd+V paste fallback (never arms blind Return; preserves text on clipboard unless readback proves delivery)
        return performClipboardPasteFallback(
            text,
            expectedTarget: live,
            observedElement: axElem,
            beforePasteState: readAXTextState(axElem)
        )
    }

    private func performClipboardPasteFallback(
        _ text: String,
        expectedTarget: TargetSnapshot,
        observedElement: AXUIElement? = nil,
        beforePasteState: AXTextState? = nil
    ) -> DraftInsertionOutcome {
        pasteLock.lock()
        let pb = NSPasteboard.general
        let holdingOurEmptyBoard = (
            preservedOriginalClipboard != nil
            && failedRestoreChangeCount != nil
            && pb.changeCount == failedRestoreChangeCount
            && (pb.pasteboardItems?.isEmpty ?? true)
        )
        let holdingOurEphemeralPaste = (
            preservedOriginalClipboard != nil
            && activeTempPasteboardToken != nil
            && activeTempPasteboardChangeCount == pb.changeCount
            && pb.string(forType: Self.ephemeralPasteType) == activeTempPasteboardToken
        )
        if !holdingOurEmptyBoard && !holdingOurEphemeralPaste {
            preservedOriginalClipboard = snapshotPasteboard(pb)
            failedRestoreChangeCount = nil
        }
        let savedItems = preservedOriginalClipboard ?? []
        clipboardTransactionSeq &+= 1
        let txSeq = clipboardTransactionSeq
        let markerToken = UUID().uuidString
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString(markerToken, forType: Self.ephemeralPasteType)
        let clearedChangeCount = pb.clearContents()
        let wrote = pb.writeObjects([item])
        if !wrote {
            let isEmpty = (pb.pasteboardItems?.isEmpty ?? true)
            if clipboardTransactionSeq == txSeq && pb.changeCount == clearedChangeCount && isEmpty {
                if restorePasteboard(pb, items: savedItems) {
                    preservedOriginalClipboard = nil
                    activeTempPasteboardChangeCount = nil
                    activeTempPasteboardToken = nil
                    failedRestoreChangeCount = nil
                } else {
                    preservedOriginalClipboard = savedItems
                    let failedCount = pb.changeCount
                    failedRestoreChangeCount = failedCount
                    activeTempPasteboardChangeCount = nil
                    activeTempPasteboardToken = nil
                    scheduleClipboardRestoreRetryLocked(pb: pb, txSeq: txSeq, failedCount: failedCount, savedItems: savedItems)
                }
            }
            pasteLock.unlock()
            return .failed
        }
        failedRestoreChangeCount = nil
        let ownedChangeCount = pb.changeCount
        activeTempPasteboardChangeCount = ownedChangeCount
        activeTempPasteboardToken = markerToken
        pasteLock.unlock()

        // Recheck target app, window & security right before posting Cmd+V.
        // If focus changed or became secure, abort Cmd+V but KEEP the transcribed text on the clipboard!
        let recheckBeforePaste = captureCurrentTargetWithElement()
        guard !isSecureInputActive(),
              let recheckSnap = recheckBeforePaste.snapshot,
              !recheckSnap.isSecureField,
              recheckSnap.bundleID == expectedTarget.bundleID,
              recheckSnap.pid == expectedTarget.pid,
              (expectedTarget.windowID == nil || recheckSnap.windowID == expectedTarget.windowID) else {
            return preserveTextOnClipboard(text) ? .copiedToClipboard : .failed
        }
        if let recheckElem = recheckBeforePaste.element, isElementSecure(recheckElem) {
            return preserveTextOnClipboard(text) ? .copiedToClipboard : .failed
        }

        let posted = postClipboardPasteKey(
            targetPID: recheckSnap.pid,
            expectedElement: recheckBeforePaste.element
        ) { [self] in
            pasteLock.lock()
            defer { pasteLock.unlock() }
            return clipboardTransactionSeq == txSeq
                && pb.changeCount == ownedChangeCount
                && pb.string(forType: Self.ephemeralPasteType) == markerToken
        }
        guard posted else {
            return preserveTextOnClipboard(text) ? .copiedToClipboard : .failed
        }

        // Verify post-paste delivery asynchronously when AX text state is readable.
        // Only restore the previous clipboard if readback PROVES the text landed; otherwise keep
        // the transcribed text permanently on the clipboard so the user never has to re-record.
        let checkElem = recheckBeforePaste.element ?? observedElement
        let readableBefore = (beforePasteState?.isReadable == true) ? beforePasteState : nil
        let isOpaqueWebContainer = Self.webOrRichEditorBundleIDs.contains(expectedTarget.bundleID)
            && ((beforePasteState?.value ?? "").isEmpty && (beforePasteState?.charCount ?? 0) == 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            if let before = readableBefore, let elem = checkElem {
                let after = self.readAXTextState(elem)
                if Self.didAXInsertionTakeEffect(before: before, after: after, insertedText: text) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.60) { [weak self] in
                        self?.restoreIfOwned(pb: pb, txSeq: txSeq, ownedChangeCount: ownedChangeCount, markerToken: markerToken, savedItems: savedItems)
                    }
                    return
                }
                self.promoteEphemeralClipboardToPermanent(pb: pb, txSeq: txSeq, ownedChangeCount: ownedChangeCount, markerToken: markerToken)
                if !isOpaqueWebContainer {
                    self.onUnobservedPaste?(expectedTarget, text)
                }
                return
            }
            // Non-readable surface (web canvas, terminal, opaque webview): keep text on clipboard as safety net.
            self.promoteEphemeralClipboardToPermanent(pb: pb, txSeq: txSeq, ownedChangeCount: ownedChangeCount, markerToken: markerToken)
        }
        return .pastedUnconfirmed
    }

    private func restoreIfOwned(
        pb: NSPasteboard,
        txSeq: UInt64,
        ownedChangeCount: Int,
        markerToken: String,
        savedItems: [[NSPasteboard.PasteboardType: Data]]
    ) {
        pasteLock.lock()
        defer { pasteLock.unlock() }
        guard clipboardTransactionSeq == txSeq,
              pb.changeCount == ownedChangeCount,
              pb.string(forType: Self.ephemeralPasteType) == markerToken else {
            return
        }
        if restorePasteboard(pb, items: savedItems) {
            preservedOriginalClipboard = nil
            activeTempPasteboardChangeCount = nil
            activeTempPasteboardToken = nil
            failedRestoreChangeCount = nil
        } else {
            preservedOriginalClipboard = savedItems
            let failedCount = pb.changeCount
            failedRestoreChangeCount = failedCount
            activeTempPasteboardChangeCount = nil
            activeTempPasteboardToken = nil
            scheduleClipboardRestoreRetryLocked(pb: pb, txSeq: txSeq, failedCount: failedCount, savedItems: savedItems)
        }
    }

    private func scheduleClipboardRestoreRetryLocked(
        pb: NSPasteboard,
        txSeq: UInt64,
        failedCount: Int,
        savedItems: [[NSPasteboard.PasteboardType: Data]]
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.pasteLock.lock()
            defer { self.pasteLock.unlock() }
            guard self.clipboardTransactionSeq == txSeq,
                  self.failedRestoreChangeCount == failedCount,
                  pb.changeCount == failedCount,
                  (pb.pasteboardItems?.isEmpty ?? true) else {
                return
            }
            if self.restorePasteboard(pb, items: savedItems) {
                self.preservedOriginalClipboard = nil
                self.activeTempPasteboardChangeCount = nil
                self.activeTempPasteboardToken = nil
                self.failedRestoreChangeCount = nil
            }
        }
    }

    private enum ButtonConfirmResult {
        case pressed
        case notApplicable
        case aborted
    }

    private func verifyLiveTargetBeforeKey(_ target: TargetSnapshot, pinnedKey: String? = nil) -> Bool {
        verifiedLiveElement(target, pinnedKey: pinnedKey) != nil
    }

    /// Verifies the live target and returns the focused element it was proven against
    /// (`.some(nil)` when the app exposes no focused element but every other check passed).
    private func verifiedLiveElement(_ target: TargetSnapshot, pinnedKey: String? = nil, extraPins: [String] = []) -> AXUIElement?? {
        guard !isSecureInputActive(),
              hasAccessibilityPermission(prompt: false) else {
            return nil
        }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let cap = captureCurrentTargetWithElement()
        guard target.matchesLiveExecutionTarget(
            cap.snapshot,
            frontmostBundleID: frontApp?.bundleIdentifier,
            frontmostPID: frontApp?.processIdentifier,
            requireResolvedFocus: true
        ) else {
            return nil
        }
        guard pinnedKeyMatches(pinnedKey, liveElement: cap.element),
              extraPins.allSatisfy({ pinnedKeyMatches($0, liveElement: cap.element) }) else { return nil }
        return .some(cap.element)
    }

    /// Verify, then post through the HID tap only if the same element is still focused.
    private func verifiedKey(_ code: CGKeyCode, flags: CGEventFlags = [], target: TargetSnapshot, pinnedKey: String?) -> Bool {
        guard let proven = verifiedLiveElement(target, pinnedKey: pinnedKey, extraPins: extraPinKeys) else { return false }
        return postKeyVerified(virtualKey: code, flags: flags, targetPID: target.pid, expectedElement: proven)
    }

    /// The last check before a key: the element focused now must be the pinned AX element itself (CFEqual),
    /// not one that only looks like it. No key means nothing was pinned for this action.
    private func pinnedKeyMatches(_ key: String?, liveElement: AXUIElement?) -> Bool {
        guard let key else { return true }
        pinLock.lock()
        let pinned = pinnedElements[key]
        pinLock.unlock()
        guard let pinned, let liveElement else { return false }
        return CFEqual(pinned.element, liveElement)
    }

    /// Bindings that must also hold at the final check (set only for the duration of one execute call).
    private var extraPinKeys: [String] = []

    /// `extraPins`: further pinned keys (direct-confirm or voice bindings) that the focused element must
    /// still equal at the last check, so a binding verified earlier is not lost before the key is sent.
    public func execute(_ effect: PolicyEffect, catalog: [String: AppSurfaceProfile], pinnedKey: String? = nil,
                        extraPins: [String]) -> Bool {
        extraPinKeys = extraPins
        defer { extraPinKeys = [] }
        return execute(effect, catalog: catalog, pinnedKey: pinnedKey)
    }

    /// `pinnedKey`: when set, every key is sent only while the focused element is that pinned AX element,
    /// checked on the same capture the key is sent against.
    public func execute(_ effect: PolicyEffect, catalog: [String: AppSurfaceProfile], pinnedKey: String? = nil) -> Bool {
        if case .switchApp(let bundleID) = effect {
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) else {
                return false
            }
            return app.activate()
        }

        guard !isSecureInputActive(), hasAccessibilityPermission(prompt: false) else { return false }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let liveCap = captureCurrentTargetWithElement()
        let live = liveCap.snapshot

        func matchesFrontmostTarget(_ target: TargetSnapshot, requireSameElement: Bool = true) -> Bool {
            target.matchesLiveExecutionTarget(
                live,
                frontmostBundleID: frontApp?.bundleIdentifier,
                frontmostPID: frontApp?.processIdentifier,
                requireResolvedFocus: true,
                requireSameElement: requireSameElement
            ) && (!requireSameElement || pinnedKeyMatches(pinnedKey, liveElement: liveCap.element))
        }

        switch effect {
        case .sendConfirmReturn(let target):
            guard matchesFrontmostTarget(target) else { return false }
            switch pressFocusedOrDefaultButtonIfApplicable(target: target, pinnedKey: pinnedKey) {
            case .pressed:
                return true
            case .aborted:
                return false
            case .notApplicable:
                return verifiedKey(CGKeyCode(kVK_Return), target: target, pinnedKey: pinnedKey)
            }

        case .sendReturn(let target):
            guard matchesFrontmostTarget(target) else { return false }
            return verifiedKey(CGKeyCode(kVK_Return), target: target, pinnedKey: pinnedKey)

        case .sendEscape(let target):
            guard matchesFrontmostTarget(target) else { return false }
            return verifiedKey(CGKeyCode(kVK_Escape), target: target, pinnedKey: pinnedKey)

        case .sendCtrlC(let target):
            guard matchesFrontmostTarget(target) else { return false }
            return verifiedKey(CGKeyCode(kVK_ANSI_C), flags: .maskControl, target: target, pinnedKey: nil)

        case .arrowKey(let direction, let target):
            guard matchesFrontmostTarget(target) else { return false }
            let code = CGKeyCode(direction == .up ? kVK_UpArrow : kVK_DownArrow)
            return verifiedKey(code, target: target, pinnedKey: pinnedKey)

        case .navKey(let key, let target):
            guard matchesFrontmostTarget(target) else { return false }
            guard let code = virtualKey(for: key) else { return false }
            return verifiedKey(code, target: target, pinnedKey: pinnedKey)

        case .scroll(let direction, let target, let useTerminalBinding):
            guard matchesFrontmostTarget(target, requireSameElement: false) else { return false }
            if useTerminalBinding {
                let code = CGKeyCode(direction == .up ? kVK_PageUp : kVK_PageDown)
                return postKey(virtualKey: code, flags: .maskShift, targetPID: target.pid, useHIDTap: true)
            } else {
                let delta: Int32 = (direction == .up) ? 6 : -6
                guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) else {
                    return false
                }
                ev.post(tap: .cghidEventTap)
                return true
            }

        default:
            return true
        }
    }

    /// Sends low-latency native gestures/shortcuts to a running macOS iPhone Mirroring window (`com.apple.ScreenContinuity`).
    public func executeIPhoneMirrorGesture(
        op: String,
        shouldAbort: (() -> Bool)? = nil,
        commitPost: ((() -> Bool) -> Bool)? = nil
    ) -> Bool {
        guard shouldAbort?() != true, !isSecureInputActive(), hasAccessibilityPermission(prompt: false) else { return false }
        guard let mirrorApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.ScreenContinuity" }) else {
            return false
        }
        func postGuarded(_ body: () -> Bool) -> Bool {
            if let commitPost {
                return commitPost(body)
            }
            return body()
        }
        let pid = mirrorApp.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            guard postGuarded({
                mirrorApp.activate()
                return true
            }) else { return false }
            let deadline = Date().addingTimeInterval(0.25)
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid && Date() < deadline && shouldAbort?() != true {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }
        guard shouldAbort?() != true,
              !isSecureInputActive(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return false
        }
        guard let center = mirrorWindowCenter(pid: pid) else {
            return false
        }

        let normalizedOp: String
        switch op {
        case "up": normalizedOp = "scroll_up"
        case "down": normalizedOp = "scroll_down"
        case "left": normalizedOp = "swipe_left"
        case "right": normalizedOp = "swipe_right"
        default: normalizedOp = op
        }

        switch normalizedOp {
        case "home":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postGuarded { postKey(virtualKey: CGKeyCode(kVK_ANSI_1), flags: .maskCommand, targetPID: pid, useHIDTap: false) }
        case "recents", "app_switcher":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postGuarded { postKey(virtualKey: CGKeyCode(kVK_ANSI_2), flags: .maskCommand, targetPID: pid, useHIDTap: false) }
        case "spotlight":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postGuarded { postKey(virtualKey: CGKeyCode(kVK_ANSI_3), flags: .maskCommand, targetPID: pid, useHIDTap: false) }
        case "back":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postGuarded { postKey(virtualKey: CGKeyCode(kVK_Escape), flags: [], targetPID: pid, useHIDTap: false) }
        case "ok":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postGuarded { postKey(virtualKey: CGKeyCode(kVK_Return), flags: [], targetPID: pid, useHIDTap: false) }
        case "scroll_up", "scroll_down", "swipe_left", "swipe_right", "tap":
            guard shouldAbort?() != true, !isSecureInputActive() else { return false }
            let prevLoc = CGEvent(source: nil)?.location
            guard postGuarded({
                CGWarpMouseCursorPosition(center)
                return true
            }) else { return false }
            guard shouldAbort?() != true,
                  !isSecureInputActive(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let freshCenter = mirrorWindowCenter(pid: pid) else {
                if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                return false
            }
            if hypot(freshCenter.x - center.x, freshCenter.y - center.y) > 1.0 {
                guard postGuarded({
                    CGWarpMouseCursorPosition(freshCenter)
                    return true
                }) else {
                    if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                    return false
                }
            }
            var ok = false
            if normalizedOp == "tap" {
                guard shouldAbort?() != true,
                      !isSecureInputActive(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      let postCenter = mirrorWindowCenter(pid: pid) else {
                    if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                    return false
                }
                if hypot(postCenter.x - freshCenter.x, postCenter.y - freshCenter.y) > 1.0 {
                    guard postGuarded({
                        CGWarpMouseCursorPosition(postCenter)
                        return true
                    }) else {
                        if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                        return false
                    }
                }
                guard shouldAbort?() != true, !isSecureInputActive() else {
                    if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                    return false
                }
                if let src = CGEventSource(stateID: .hidSystemState),
                   let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: postCenter, mouseButton: .left),
                   let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: postCenter, mouseButton: .left) {
                    down.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
                    up.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
                    ok = postGuarded {
                        down.post(tap: .cghidEventTap)
                        up.post(tap: .cghidEventTap)
                        return true
                    }
                }
            } else {
                guard shouldAbort?() != true,
                      !isSecureInputActive(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      let postCenter = mirrorWindowCenter(pid: pid) else {
                    if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                    return false
                }
                if hypot(postCenter.x - freshCenter.x, postCenter.y - freshCenter.y) > 1.0 {
                    guard postGuarded({
                        CGWarpMouseCursorPosition(postCenter)
                        return true
                    }) else {
                        if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                        return false
                    }
                }
                guard shouldAbort?() != true, !isSecureInputActive() else {
                    if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                    return false
                }
                let w1: Int32 = (normalizedOp == "scroll_up") ? 6 : ((normalizedOp == "scroll_down") ? -6 : 0)
                let w2: Int32 = (normalizedOp == "swipe_left") ? -6 : ((normalizedOp == "swipe_right") ? 6 : 0)
                if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: w1, wheel2: w2, wheel3: 0) {
                    ev.location = postCenter
                    ev.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
                    ok = postGuarded {
                        ev.post(tap: .cghidEventTap)
                        return true
                    }
                }
            }
            if let prevLoc {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                    CGWarpMouseCursorPosition(prevLoc)
                }
            }
            return ok
        default:
            return false
        }
    }

    private func mirrorWindowCenter(pid: pid_t) -> CGPoint? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var earlierOccludingRects: [CGRect] = []
        var bestBounds: CGRect?
        for item in list {
            guard let ownerPID = item[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let layer = (item[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (item[kCGWindowAlpha as String] as? Double) ?? 1.0
            if ownerPID == pid {
                guard rect.height > 200 && rect.width > 120 else { continue }
                let candidateCenter = CGPoint(x: rect.midX, y: rect.midY)
                if earlierOccludingRects.contains(where: { $0.contains(candidateCenter) }) {
                    // Window center is obscured by another foreground or floating window; fail closed.
                    return nil
                }
                if bestBounds == nil || (rect.width * rect.height) > (bestBounds!.width * bestBounds!.height) {
                    bestBounds = rect
                }
            } else if ownerPID != pid && layer >= 0 && alpha > 0.0 && rect.width > 0 && rect.height > 0 {
                earlierOccludingRects.append(rect)
            }
        }
        guard let rect = bestBounds else { return nil }
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    private func virtualKey(for key: NavKey) -> CGKeyCode? {
        switch key {
        case .up: return CGKeyCode(kVK_UpArrow)
        case .down: return CGKeyCode(kVK_DownArrow)
        case .left: return CGKeyCode(kVK_LeftArrow)
        case .right: return CGKeyCode(kVK_RightArrow)
        case .tab: return CGKeyCode(kVK_Tab)
        case .digit(let n):
            switch n {
            case 1: return CGKeyCode(kVK_ANSI_1)
            case 2: return CGKeyCode(kVK_ANSI_2)
            case 3: return CGKeyCode(kVK_ANSI_3)
            case 4: return CGKeyCode(kVK_ANSI_4)
            case 5: return CGKeyCode(kVK_ANSI_5)
            case 6: return CGKeyCode(kVK_ANSI_6)
            case 7: return CGKeyCode(kVK_ANSI_7)
            case 8: return CGKeyCode(kVK_ANSI_8)
            case 9: return CGKeyCode(kVK_ANSI_9)
            default: return nil
            }
        }
    }

    public func executeDraftReturn(target: TargetSnapshot, draftToken: String) -> Bool {
        pinLock.lock()
        let pinned = pinnedElements.removeValue(forKey: "draft:\(draftToken)")
        pinLock.unlock()
        guard !isSecureInputActive(),
              hasAccessibilityPermission(prompt: false),
              let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier == target.bundleID,
              frontApp.processIdentifier == target.pid else {
            return false
        }
        let liveCapture = captureCurrentTargetWithElement()
        guard let live = liveCapture.snapshot,
              let liveElem = liveCapture.element,
              live.focusResolved,
              !live.isSecureField,
              !isElementSecure(liveElem),
              live.matchesInputElement(target),
              let pinned,
              pinned.bundleID == live.bundleID,
              pinned.pid == live.pid,
              pinned.windowID == live.windowID,
              CFEqual(pinned.element, liveElem) else {
            return false
        }
        return postKeyVerified(virtualKey: CGKeyCode(kVK_Return), flags: [], targetPID: target.pid, expectedElement: liveElem)
    }

    private func pressFocusedOrDefaultButtonIfApplicable(target: TargetSnapshot, pinnedKey: String? = nil) -> ButtonConfirmResult {
        let live = captureCurrentTargetWithElement()
        let frontApp = NSWorkspace.shared.frontmostApplication
        guard !isSecureInputActive(),
              target.matchesLiveExecutionTarget(
                live.snapshot,
                frontmostBundleID: frontApp?.bundleIdentifier,
                frontmostPID: frontApp?.processIdentifier,
                requireResolvedFocus: true
              ),
              pinnedKeyMatches(pinnedKey, liveElement: live.element) else {
            return .aborted
        }
        if let elem = live.element {
            guard !isElementSecure(elem) else { return .aborted }
            if let liveSnap = live.snapshot, liveSnap.matchesInputElement(target) {
                var elemPid: pid_t = 0
                AXUIElementGetPid(elem, &elemPid)
                var roleObj: CFTypeRef?
                let role = (AXUIElementCopyAttributeValue(elem, kAXRoleAttribute as CFString, &roleObj) == .success ? (roleObj as? String) : nil) ?? ""
                if role == "AXButton" {
                    var enabledObj: CFTypeRef?
                    let isEnabled = (AXUIElementCopyAttributeValue(elem, kAXEnabledAttribute as CFString, &enabledObj) == .success ? (enabledObj as? Bool) : nil) ?? true
                    guard elemPid == target.pid, isEnabled else {
                        return .aborted
                    }
                    return AXUIElementPerformAction(elem, kAXPressAction as CFString) == .success ? .pressed : .aborted
                }
            }
        }
        guard !target.isTerminalInput && !target.isEditableTextFocus else {
            return .notApplicable
        }
        guard let expectedWid = target.windowID else {
            return .aborted
        }
        let axApp = AXUIElementCreateApplication(target.pid)
        var winObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winObj) == .success,
              let win = winObj else {
            return .aborted
        }
        let winElem = win as! AXUIElement
        var winPid: pid_t = 0
        guard AXUIElementGetPid(winElem, &winPid) == .success,
              winPid == target.pid,
              resolveWindowID(winElem) == expectedWid else {
            return .aborted
        }
        var defBtnObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(winElem, kAXDefaultButtonAttribute as CFString, &defBtnObj) == .success,
              let defBtn = defBtnObj else {
            return .notApplicable
        }
        let btnElem = defBtn as! AXUIElement
        var btnPid: pid_t = 0
        guard AXUIElementGetPid(btnElem, &btnPid) == .success, btnPid == target.pid, !isElementSecure(btnElem) else {
            return .aborted
        }
        var enabledObj: CFTypeRef?
        let isEnabled = (AXUIElementCopyAttributeValue(btnElem, kAXEnabledAttribute as CFString, &enabledObj) == .success ? (enabledObj as? Bool) : nil) ?? true
        guard isEnabled else { return .aborted }
        return AXUIElementPerformAction(btnElem, kAXPressAction as CFString) == .success ? .pressed : .aborted
    }

    /// The element focused in `pid` right now, read straight from AX (no snapshot reuse).
    private func focusedElementNow(pid: pid_t) -> AXUIElement? {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as CFString, &obj) == .success,
              let obj, CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
        return (obj as! AXUIElement)
    }

    /// HID-tap delivery goes to whichever app is frontmost, and Electron terminals ignore postToPid,
    /// so the target is re-proven immediately before posting: same frontmost PID and, when an element
    /// was verified, the same focused AX element (CFEqual). Down and up are posted back to back so both
    /// events reach the same target; there is no gap in which focus can move between them.
    private func postKeyVerified(virtualKey: CGKeyCode, flags: CGEventFlags, targetPID: pid_t, expectedElement: AXUIElement?,
                                 lastCheck: () -> Bool = { true }) -> Bool {
        // Build the events first so nothing slow sits between the final checks and the post.
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            return false
        }
        down.flags = flags
        up.flags = flags
        if let expectedElement {
            guard let now = focusedElementNow(pid: targetPID), CFEqual(now, expectedElement) else { return false }
        }
        // Cheap checks last, immediately before the post.
        guard lastCheck(), NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else { return false }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postClipboardPasteKey(
        targetPID: pid_t,
        expectedElement: AXUIElement? = nil,
        lastCheck: () -> Bool = { true }
    ) -> Bool {
        let source = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState)
        guard let source,
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        if let expectedElement {
            guard let now = focusedElementNow(pid: targetPID), CFEqual(now, expectedElement) else { return false }
        }
        guard !isSecureInputActive(),
              lastCheck(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
            return false
        }
        down.post(tap: .cghidEventTap)
        usleep(12_000)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func postKey(virtualKey: CGKeyCode, flags: CGEventFlags, targetPID: pid_t, useHIDTap: Bool = false) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            return false
        }
        down.flags = flags
        up.flags = flags
        if useHIDTap {
            // The HID tap delivers to whatever app is frontmost (postToPid does not reach
            // Electron terminals), so re-check the frontmost PID right before posting.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else { return false }
            down.post(tap: .cghidEventTap)
            usleep(15_000)
            up.post(tap: .cghidEventTap)
        } else {
            down.postToPid(targetPID)
            usleep(15_000)
            up.postToPid(targetPID)
        }
        return true
    }

    private func snapshotPasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pb.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types {
                if let d = item.data(forType: t) {
                    dict[t] = d
                }
            }
            return dict
        }
    }

    @discardableResult
    private func restorePasteboard(_ pb: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) -> Bool {
        pb.clearContents()
        guard !items.isEmpty else { return true }
        let restored: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (t, d) in dict {
                item.setData(d, forType: t)
            }
            return item
        }
        return pb.writeObjects(restored)
    }
}
