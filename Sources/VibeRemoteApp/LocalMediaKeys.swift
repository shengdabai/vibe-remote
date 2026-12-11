import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics
import IOKit.hidsystem
import VibeRemoteCore

enum LocalMediaRoute: Equatable {
    case systemMediaKey(LocalMediaKey)
    case localDeviceBackend(command: String, title: String)
}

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

    /// Returns true when the current macOS default audio output exposes a settable system volume
    /// (HDMI/DisplayPort monitors typically do not and rely on BetterDisplay DDC fallback).
    static func supportsSystemVolumeControl() -> Bool {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return false }

        var virtualVolAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualVolAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &virtualVolAddr, &settable) == noErr && settable.boolValue {
                return true
            }
        }

        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            var scalarAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            if AudioObjectHasProperty(deviceID, &scalarAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(deviceID, &scalarAddr, &settable) == noErr && settable.boolValue {
                    return true
                }
            }
        }
        return false
    }

    static func route(
        for key: LocalMediaKey,
        supportsSystemVolume: Bool,
        deviceControlAvailable: Bool
    ) -> LocalMediaRoute {
        if !supportsSystemVolume && deviceControlAvailable {
            switch key {
            case .volumeUp:
                return .localDeviceBackend(command: "local_mac:volume_up", title: "音量 +")
            case .volumeDown:
                return .localDeviceBackend(command: "local_mac:volume_down", title: "音量 -")
            case .mute:
                return .localDeviceBackend(command: "local_mac:mute", title: "切换静音")
            case .playPause, .next, .previous:
                break
            }
        }
        return .systemMediaKey(key)
    }

    static func send(_ key: LocalMediaKey) -> Bool {
        guard CGPreflightPostEventAccess(), let pair = events(for: key) else { return false }
        // The delegate handles HID callbacks on the main queue. Post a full pair per press.
        pair.forEach { $0.post(tap: .cghidEventTap) }
        return true
    }
}
