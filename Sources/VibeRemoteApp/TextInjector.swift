import AppKit
import ApplicationServices
import Carbon
import Foundation
import VibeRemoteCore

public enum DraftInsertionOutcome: Equatable, Sendable {
    case confirmedAX
    case pastedUnconfirmed
    case failed
}

public final class TextInjector {
    private let pasteLock = NSLock()
    private var clipboardTransactionSeq: UInt64 = 0
    private var preservedOriginalClipboard: [[NSPasteboard.PasteboardType: Data]]?
    private var activeTempPasteboardChangeCount: Int?

    public init() {}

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
        let running = NSWorkspace.shared.runningApplications
            .compactMap { $0.bundleIdentifier }

        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier else {
            return (nil, nil, running)
        }

        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)

        var windowTitle = ""
        var windowResolved = false
        var windowObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowObj) == .success,
           let win = windowObj {
            windowResolved = true
            var titleObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(win as! AXUIElement, kAXTitleAttribute as CFString, &titleObj) == .success,
               let title = titleObj as? String {
                windowTitle = title
            }
        }

        var elemFingerprint = ""
        var isSecureField = false
        var focusedElement: AXUIElement?
        var elemObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &elemObj) == .success,
           let elem = elemObj {
            let axElem = elem as! AXUIElement
            focusedElement = axElem
            var roleObj: CFTypeRef?
            var subroleObj: CFTypeRef?
            var descObj: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(axElem, kAXRoleAttribute as CFString, &roleObj) == .success ? (roleObj as? String) : nil) ?? ""
            let subrole = (AXUIElementCopyAttributeValue(axElem, kAXSubroleAttribute as CFString, &subroleObj) == .success ? (subroleObj as? String) : nil) ?? ""
            let desc = (AXUIElementCopyAttributeValue(axElem, kAXDescriptionAttribute as CFString, &descObj) == .success ? (descObj as? String) : nil) ?? ""
            isSecureField = (subrole == (kAXSecureTextFieldSubrole as String))
            elemFingerprint = "\(role)|\(subrole)|\(desc)"
        }

        let focusResolved = windowResolved && (focusedElement != nil)
        let snap = TargetSnapshot(
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            focusedElementFingerprint: elemFingerprint,
            focusResolved: focusResolved,
            isSecureField: isSecureField
        )
        return (snap, focusedElement, running)
    }

    public func captureCurrentTarget() -> (TargetSnapshot?, [String]) {
        let cap = captureCurrentTargetWithElement()
        return (cap.snapshot, cap.running)
    }

    public func insertDraft(_ text: String, expectedTarget: TargetSnapshot, profile: AppSurfaceProfile) -> DraftInsertionOutcome {
        return performInsertion(text, expectedTarget: expectedTarget, useAXSelectedText: !profile.isTerminal && !profile.avoidAXSelectedText)
    }

    public func insertTextIntoCurrentFocus(_ text: String) -> DraftInsertionOutcome {
        guard !text.isEmpty, hasAccessibilityPermission(prompt: false) else { return .failed }
        let liveCapture = captureCurrentTargetWithElement()
        guard let live = liveCapture.snapshot, live.focusResolved, !live.isSecureField else {
            return .failed
        }
        let profile = AppSurfaceProfile.defaultCatalog[live.bundleID]
        let allowAX = (profile.map { !$0.isTerminal && !$0.avoidAXSelectedText }) ?? true
        return performInsertion(text, expectedTarget: live, useAXSelectedText: allowAX)
    }

    private func performInsertion(_ text: String, expectedTarget: TargetSnapshot, useAXSelectedText: Bool) -> DraftInsertionOutcome {
        guard !isSecureInputActive() else { return .failed }
        let liveCapture = captureCurrentTargetWithElement()
        guard let live = liveCapture.snapshot,
              live.focusResolved,
              live.matchesSurface(expectedTarget),
              !live.isSecureField,
              let axElem = liveCapture.element,
              !isElementSecure(axElem) else {
            return .failed
        }

        // 1. Try AXSelectedText for verified native non-terminal surfaces using the exact inspected AXUIElement
        if useAXSelectedText {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(axElem, kAXSelectedTextAttribute as CFString, &settable) == .success,
               settable.boolValue {
                let recheck = captureCurrentTargetWithElement()
                if !isSecureInputActive(),
                   let recheckElem = recheck.element,
                   CFEqual(axElem, recheckElem),
                   !isElementSecure(recheckElem),
                   recheck.snapshot?.isSecureField != true,
                   recheck.snapshot?.matchesSurface(expectedTarget) == true,
                   AXUIElementSetAttributeValue(recheckElem, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success {
                    return .confirmedAX
                }
            }
        }

        // 2. Serialized clipboard-safe Cmd+V fallback (unconfirmed consumption -> does NOT arm blind Return)
        pasteLock.lock()
        let pb = NSPasteboard.general
        // If an earlier VibeRemote paste still owns the pasteboard, keep that original user snapshot instead of snapshotting our temp draft!
        if activeTempPasteboardChangeCount != pb.changeCount || preservedOriginalClipboard == nil {
            preservedOriginalClipboard = snapshotPasteboard(pb)
        }
        let savedItems = preservedOriginalClipboard ?? []
        clipboardTransactionSeq &+= 1
        let txSeq = clipboardTransactionSeq
        pb.clearContents()
        let wrote = pb.setString(text, forType: .string)
        let ownedChangeCount = pb.changeCount
        activeTempPasteboardChangeCount = wrote ? ownedChangeCount : nil
        pasteLock.unlock()

        guard wrote else {
            restoreIfOwned(pb: pb, txSeq: txSeq, ownedChangeCount: ownedChangeCount, savedItems: savedItems)
            return .failed
        }

        // Recheck exact focused element & security right before posting Cmd+V; restore clipboard if unsafe!
        let recheckBeforePaste = captureCurrentTargetWithElement()
        guard !isSecureInputActive(),
              let recheckElem = recheckBeforePaste.element,
              CFEqual(axElem, recheckElem),
              !isElementSecure(recheckElem),
              recheckBeforePaste.snapshot?.isSecureField != true,
              recheckBeforePaste.snapshot?.matchesSurface(expectedTarget) == true else {
            restoreIfOwned(pb: pb, txSeq: txSeq, ownedChangeCount: ownedChangeCount, savedItems: savedItems)
            return .failed
        }

        let posted = postKey(virtualKey: CGKeyCode(kVK_ANSI_V), flags: .maskCommand, targetPID: live.pid, useHIDTap: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.restoreIfOwned(pb: pb, txSeq: txSeq, ownedChangeCount: ownedChangeCount, savedItems: savedItems)
        }
        return posted ? .pastedUnconfirmed : .failed
    }

    private func restoreIfOwned(
        pb: NSPasteboard,
        txSeq: UInt64,
        ownedChangeCount: Int,
        savedItems: [[NSPasteboard.PasteboardType: Data]]
    ) {
        pasteLock.lock()
        defer { pasteLock.unlock() }
        guard clipboardTransactionSeq == txSeq, pb.changeCount == ownedChangeCount else {
            return
        }
        restorePasteboard(pb, items: savedItems)
        preservedOriginalClipboard = nil
        activeTempPasteboardChangeCount = nil
    }

    public func execute(_ effect: PolicyEffect, catalog: [String: AppSurfaceProfile]) -> Bool {
        if case .switchApp(let bundleID) = effect {
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) else {
                return false
            }
            return app.activate()
        }

        guard !isSecureInputActive(), hasAccessibilityPermission(prompt: false) else { return false }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let (live, _) = captureCurrentTarget()

        func matchesFrontmostApp(_ target: TargetSnapshot) -> Bool {
            guard let frontApp,
                  frontApp.bundleIdentifier == target.bundleID,
                  frontApp.processIdentifier == target.pid,
                  live?.isSecureField != true else {
                return false
            }
            return true
        }

        switch effect {
        case .sendConfirmReturn(let target), .sendReturn(let target):
            guard matchesFrontmostApp(target) else { return false }
            return postKey(virtualKey: CGKeyCode(kVK_Return), flags: [], targetPID: target.pid, useHIDTap: true)

        case .sendEscape(let target):
            guard matchesFrontmostApp(target) else { return false }
            return postKey(virtualKey: CGKeyCode(kVK_Escape), flags: [], targetPID: target.pid, useHIDTap: true)

        case .sendCtrlC(let target):
            guard matchesFrontmostApp(target) else { return false }
            return postKey(virtualKey: CGKeyCode(kVK_ANSI_C), flags: .maskControl, targetPID: target.pid, useHIDTap: true)

        case .arrowKey(let direction, let target):
            guard matchesFrontmostApp(target) else { return false }
            let code = CGKeyCode(direction == .up ? kVK_UpArrow : kVK_DownArrow)
            return postKey(virtualKey: code, flags: [], targetPID: target.pid, useHIDTap: true)

        case .scroll(let direction, let target, let useTerminalBinding):
            guard matchesFrontmostApp(target) else { return false }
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
    public func executeIPhoneMirrorGesture(op: String, shouldAbort: (() -> Bool)? = nil) -> Bool {
        guard shouldAbort?() != true, !isSecureInputActive(), hasAccessibilityPermission(prompt: false) else { return false }
        guard let mirrorApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.ScreenContinuity" }) else {
            return false
        }
        let pid = mirrorApp.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            mirrorApp.activate()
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
            return postKey(virtualKey: CGKeyCode(kVK_ANSI_1), flags: .maskCommand, targetPID: pid, useHIDTap: false)
        case "recents", "app_switcher":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postKey(virtualKey: CGKeyCode(kVK_ANSI_2), flags: .maskCommand, targetPID: pid, useHIDTap: false)
        case "spotlight":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postKey(virtualKey: CGKeyCode(kVK_ANSI_3), flags: .maskCommand, targetPID: pid, useHIDTap: false)
        case "back":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postKey(virtualKey: CGKeyCode(kVK_Escape), flags: [], targetPID: pid, useHIDTap: false)
        case "ok":
            guard shouldAbort?() != true, !isSecureInputActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            return postKey(virtualKey: CGKeyCode(kVK_Return), flags: [], targetPID: pid, useHIDTap: false)
        case "scroll_up", "scroll_down", "swipe_left", "swipe_right", "tap":
            guard shouldAbort?() != true, !isSecureInputActive() else { return false }
            let prevLoc = CGEvent(source: nil)?.location
            CGWarpMouseCursorPosition(center)
            guard shouldAbort?() != true,
                  !isSecureInputActive(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let freshCenter = mirrorWindowCenter(pid: pid) else {
                if let prevLoc { CGWarpMouseCursorPosition(prevLoc) }
                return false
            }
            if hypot(freshCenter.x - center.x, freshCenter.y - center.y) > 1.0 {
                CGWarpMouseCursorPosition(freshCenter)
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
                    CGWarpMouseCursorPosition(postCenter)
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
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                    ok = true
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
                    CGWarpMouseCursorPosition(postCenter)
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
                    ev.post(tap: .cghidEventTap)
                    ok = true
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

    private func postKey(virtualKey: CGKeyCode, flags: CGEventFlags, targetPID: pid_t, useHIDTap: Bool = false) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            return false
        }
        down.flags = flags
        up.flags = flags
        if useHIDTap {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        } else {
            down.postToPid(targetPID)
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

    private func restorePasteboard(_ pb: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        let restored: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (t, d) in dict {
                item.setData(d, forType: t)
            }
            return item
        }
        pb.writeObjects(restored)
    }
}
