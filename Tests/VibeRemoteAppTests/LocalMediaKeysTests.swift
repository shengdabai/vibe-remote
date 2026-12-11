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

    func testLocalVolumeFallsBackToReservedBetterDisplayWhenSystemVolumeUnavailable() {
        let hdmi = SystemAudioOutputStatus(supportsSystemVolume: false, outputDeviceName: "Mi Monitor")
        let speakers = SystemAudioOutputStatus(supportsSystemVolume: true, outputDeviceName: "Mac Studio Speakers")
        XCTAssertEqual(
            LocalMediaKeys.route(for: .volumeUp, output: hdmi, deviceControlAvailable: true),
            .localBetterDisplay(command: "__local_betterdisplay__:volume_up:Mi Monitor", title: "音量 +")
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .volumeDown, output: hdmi, deviceControlAvailable: true),
            .localBetterDisplay(command: "__local_betterdisplay__:volume_down:Mi Monitor", title: "音量 -")
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .mute, output: hdmi, deviceControlAvailable: true),
            .localBetterDisplay(command: "__local_betterdisplay__:mute:Mi Monitor", title: "切换静音")
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .playPause, output: hdmi, deviceControlAvailable: true),
            .systemMediaKey(.playPause)
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .volumeUp, output: speakers, deviceControlAvailable: true),
            .systemMediaKey(.volumeUp)
        )
        XCTAssertEqual(
            LocalMediaKeys.route(for: .mute, output: hdmi, deviceControlAvailable: false),
            .systemMediaKey(.mute)
        )
    }
}
