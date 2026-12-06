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
