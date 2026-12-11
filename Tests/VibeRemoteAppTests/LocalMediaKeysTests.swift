import AppKit
import IOKit.hidsystem
import VibeRemoteCore
import XCTest
@testable import VibeRemoteApp

final class LocalMediaKeysTests: XCTestCase {
    func testFixedSystemMediaPairsWithoutPostingEvents() throws {
        let mapping: [(LocalMediaKey, Int32)] = [
            (.volumeUp, NX_KEYTYPE_SOUND_UP), (.volumeDown, NX_KEYTYPE_SOUND_DOWN),
            (.mute, NX_KEYTYPE_MUTE), (.playPause, NX_KEYTYPE_PLAY),
            (.next, NX_KEYTYPE_NEXT), (.previous, NX_KEYTYPE_PREVIOUS)
        ]
        for (operation, code) in mapping {
            let native = try XCTUnwrap(LocalMediaKeys.events(for: operation))
            XCTAssertEqual(native.count, 2)
            for (index, cgEvent) in native.enumerated() {
                let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
                XCTAssertEqual(event.type, .systemDefined)
                XCTAssertEqual(event.subtype.rawValue, 8)
                XCTAssertEqual(event.data1, (Int(code) << 16) | ((0xA + index) << 8))
            }
        }
    }

    func testLocalVolumeFallsBackToLocalDeviceBackendWhenSystemVolumeUnavailable() {
        XCTAssertEqual(
            LocalMediaKeys.route(for: .volumeUp, supportsSystemVolume: false, deviceControlAvailable: true),
            .localDeviceBackend(command: "local_mac:volume_up", title: "音量 +")
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .volumeDown, supportsSystemVolume: false, deviceControlAvailable: true),
            .localDeviceBackend(command: "local_mac:volume_down", title: "音量 -")
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .mute, supportsSystemVolume: false, deviceControlAvailable: true),
            .localDeviceBackend(command: "local_mac:mute", title: "切换静音")
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .playPause, supportsSystemVolume: false, deviceControlAvailable: true),
            .systemMediaKey(.playPause)
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .volumeUp, supportsSystemVolume: true, deviceControlAvailable: true),
            .systemMediaKey(.volumeUp)
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .mute, supportsSystemVolume: false, deviceControlAvailable: false),
            .systemMediaKey(.mute)
        )
    }
}
