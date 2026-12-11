import AppKit
import CoreGraphics
import IOKit.hidsystem
import VibeRemoteCore

enum LocalMediaKeys {
    // System media events have fixed NX key codes. No app, device alias, or text parser is involved.
    static func events(for key: LocalMediaKey) -> [CGEvent]? {
        let code: Int32
        switch key {
        case .volumeUp: code = NX_KEYTYPE_SOUND_UP
        case .volumeDown: code = NX_KEYTYPE_SOUND_DOWN
        case .mute: code = NX_KEYTYPE_MUTE
        case .playPause: code = NX_KEYTYPE_PLAY
        case .next: code = NX_KEYTYPE_NEXT
        case .previous: code = NX_KEYTYPE_PREVIOUS
        }
        let pair = [0xA, 0xB].compactMap { phase in
            NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 8,
                data1: (Int(code) << 16) | (phase << 8), data2: -1
            )?.cgEvent
        }
        return pair.count == 2 ? pair : nil
    }

    static func send(_ key: LocalMediaKey) -> Bool {
        guard CGPreflightPostEventAccess(), let pair = events(for: key) else { return false }
        // The delegate handles HID callbacks on the main queue. Post a full pair per press.
        pair.forEach { $0.post(tap: .cghidEventTap) }
        return true
    }
}
