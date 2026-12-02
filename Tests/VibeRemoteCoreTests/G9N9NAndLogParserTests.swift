import Foundation
import XCTest
@testable import VibeRemoteCore

final class G9N9NAndLogParserTests: XCTestCase {
    func testNativeReport1AndShort267And011BDecodingAndStrictRejection() {
        // Native 3-byte Report ID 1 (ID=0x01, index 7=OK, index 0=none)
        let nativeOK = G9N9NProtocol.decodeReport(reportID: 1, data: Data([0x01, 0x07, 0x00]), layout: .indexedReport1, payloadOnly: false)
        XCTAssertEqual(nativeOK, [.ok])

        let nativeRelease = G9N9NProtocol.decodeReport(reportID: 1, data: Data([0x01, 0x00, 0x00]), layout: .indexedReport1, payloadOnly: false)
        XCTAssertEqual(nativeRelease, [])

        // Native 1-byte or ambiguous 2-byte Report ID 1 is rejected (must be 3 bytes with ID prefix or [0x00] release)
        XCTAssertNil(G9N9NProtocol.decodeReport(reportID: 1, data: Data([0x03]), layout: .indexedReport1, payloadOnly: false))
        XCTAssertNil(G9N9NProtocol.decodeReport(reportID: 1, data: Data([0x01, 0x07]), layout: .indexedReport1, payloadOnly: false))

        // FW 26.7 short 1-byte payload (index 3 = Up, 0 = release)
        let shortUp = G9N9NProtocol.decodeReport(reportID: 1, data: Data([0x03]), layout: .indexedReport1, payloadOnly: true)
        XCTAssertEqual(shortUp, [.up])
        let shortRel = G9N9NProtocol.decodeReport(reportID: 1, data: Data([0x00]), layout: .indexedReport1, payloadOnly: true)
        XCTAssertEqual(shortRel, [])

        // HID 0x011B Report ID 2 2-byte LE consumer usage
        XCTAssertEqual(G9N9NProtocol.decodeReport(reportID: 2, data: Data([0x41, 0x00]), layout: .consumerLE16Report2, payloadOnly: true), [.ok])
        XCTAssertEqual(G9N9NProtocol.decodeReport(reportID: 2, data: Data([0x24, 0x02]), layout: .consumerLE16Report2, payloadOnly: true), [.back])
        XCTAssertEqual(G9N9NProtocol.decodeReport(reportID: 2, data: Data([0x77, 0x00]), layout: .consumerLE16Report2, payloadOnly: true), [.youtube])
        XCTAssertEqual(G9N9NProtocol.decodeReport(reportID: 2, data: Data([0x78, 0x00]), layout: .consumerLE16Report2, payloadOnly: true), [.netflix])
        XCTAssertEqual(G9N9NProtocol.decodeReport(reportID: 2, data: Data([0x00, 0x00]), layout: .consumerLE16Report2, payloadOnly: true), [])

        // All-unknown non-zero usage in Report ID 2 MUST return nil (not release-all!)
        XCTAssertNil(G9N9NProtocol.decodeReport(reportID: 2, data: Data([0xFF, 0x09]), layout: .consumerLE16Report2, payloadOnly: true))
        // Unsupported length (6 bytes) in Report ID 2 rejected
        XCTAssertNil(G9N9NProtocol.decodeReport(reportID: 2, data: Data([0x41, 0x00, 0x00, 0x00, 0x00, 0x00]), layout: .consumerLE16Report2, payloadOnly: true))
    }

    func testAll14ButtonsCoveredAcrossBothLayouts() {
        let indexExpected: [(UInt8, RemoteButton)] = [
            (1, .power), (3, .up), (4, .down), (5, .left), (6, .right), (7, .ok),
            (8, .mute), (10, .home), (11, .back), (12, .volumeUp), (13, .volumeDown),
            (14, .youtube), (15, .netflix), (17, .input)
        ]
        for (idx, expected) in indexExpected {
            let decoded = G9N9NProtocol.decodeReport(reportID: 1, data: Data([idx]), layout: .indexedReport1, payloadOnly: true)
            XCTAssertEqual(decoded, [expected], "Index \(idx) failed")
        }

        let leExpected: [(UInt16, RemoteButton)] = [
            (0x0042, .up), (0x0043, .down), (0x0044, .left), (0x0045, .right),
            (0x0041, .ok), (0x0224, .back), (0x0223, .home), (0x00E9, .volumeUp),
            (0x00EA, .volumeDown), (0x00E2, .mute), (0x0077, .youtube), (0x0078, .netflix),
            (0x019E, .power), (0x0189, .input)
        ]
        for (usage, expected) in leExpected {
            let lo = UInt8(usage & 0xFF)
            let hi = UInt8((usage >> 8) & 0xFF)
            let decoded = G9N9NProtocol.decodeReport(reportID: 2, data: Data([lo, hi]), layout: .consumerLE16Report2, payloadOnly: true)
            XCTAssertEqual(decoded, [expected], "Usage \(String(usage, radix: 16)) failed")
        }
    }

    func testBTLEServerLogAttributionAndStrictNDJSONGuardrails() {
        let targetUUID = "11111111-2222-3333-4444-555555555555"
        let otherUUID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        let parser = BTLEServerLogParser(enrolledPeripheralUUID: targetUUID)

        // 1. Valid dispatch + report within 40 ms
        XCTAssertNil(parser.ingestMessage("Dispatching GATT notification for device \"\(targetUUID)\" to session \"x\"", processPath: "/usr/sbin/bluetoothd", timestamp: 10.000))
        let ev1 = parser.ingestMessage("Updated input report for ID #2: {length = 2, bytes = 0x4100}", category: "BTLEServer", processPath: "/usr/sbin/bluetoothd", timestamp: 10.040)
        XCTAssertEqual(ev1, .buttons(peripheralUUID: targetUUID, reportID: 2, pressed: [.ok], timestamp: 10.040))

        // 2. Stale (>100 ms) dispatch rejected
        XCTAssertNil(parser.ingestMessage("Dispatching GATT notification for device \"\(targetUUID)\" to session \"x\"", processPath: "/usr/sbin/bluetoothd", timestamp: 20.000))
        let ev2 = parser.ingestMessage("Updated input report for ID #2: {length = 2, bytes = 0x4100}", category: "BTLEServer", processPath: "/usr/sbin/bluetoothd", timestamp: 20.150)
        XCTAssertEqual(ev2, .unattributedDropped(reportID: 2, timestamp: 20.150))

        // 3. Competing peripheral within 100 ms window -> ambiguousDropped!
        XCTAssertNil(parser.ingestMessage("Dispatching GATT notification for device \"\(targetUUID)\" to session \"x\"", processPath: "/usr/sbin/bluetoothd", timestamp: 30.000))
        XCTAssertNil(parser.ingestMessage("Dispatching GATT notification for device \"\(otherUUID)\" to session \"x\"", processPath: "/usr/sbin/bluetoothd", timestamp: 30.020))
        let ev3 = parser.ingestMessage("Updated input report for ID #2: {length = 2, bytes = 0x4100}", category: "BTLEServer", processPath: "/usr/sbin/bluetoothd", timestamp: 30.050)
        XCTAssertEqual(ev3, .ambiguousDropped(reason: "competing_peripherals_in_window", timestamp: 30.050))

        // 4. Redacted <private> on report OR dispatch line triggers fail-closed pause signal
        let ev4 = parser.ingestMessage("Updated input report for ID #2: <private>", category: "BTLEServer", processPath: "/usr/sbin/bluetoothd", timestamp: 40.000)
        XCTAssertEqual(ev4, .redactedDetected(timestamp: 40.000))
        let ev5 = parser.ingestMessage("Dispatching GATT indication for device <private>", processPath: "/usr/sbin/bluetoothd", timestamp: 41.000)
        XCTAssertEqual(ev5, .redactedDetected(timestamp: 41.000))

        // 5. Missing processPath MUST be rejected for dispatch attribution
        XCTAssertNil(parser.ingestMessage("Dispatching GATT notification for device \"\(targetUUID)\" to session \"x\"", processPath: "", timestamp: 50.000))
        let ev6 = parser.ingestMessage("Updated input report for ID #2: {length = 2, bytes = 0x4100}", category: "BTLEServer", processPath: "/usr/sbin/bluetoothd", timestamp: 50.020)
        XCTAssertEqual(ev6, .unattributedDropped(reportID: 2, timestamp: 50.020))

        // 6. NDJSON with unparseable timestamp, missing subsystem, missing processImagePath, or wrong subsystem is rejected
        let badTSLine = #"{"subsystem":"com.apple.bluetooth","category":"BTLEServer","processImagePath":"/usr/sbin/bluetoothd","timestamp":"not-a-timestamp","eventMessage":"Updated input report for ID #2: {length = 2, bytes = 0x4100}"}"#
        XCTAssertNil(parser.ingestNDJSONLine(badTSLine))
        let missingSubsystem = #"{"category":"BTLEServer","processImagePath":"/usr/sbin/bluetoothd","timestamp":"2026-12-01 19:30:00.123456+0800","eventMessage":"Updated input report for ID #2: {length = 2, bytes = 0x4100}"}"#
        XCTAssertNil(parser.ingestNDJSONLine(missingSubsystem))
        let wrongSubsystem = #"{"subsystem":"com.example.other","category":"BTLEServer","processImagePath":"/usr/sbin/bluetoothd","timestamp":"2026-12-01 19:30:00.123456+0800","eventMessage":"Updated input report for ID #2: <private>"}"#
        XCTAssertNil(parser.ingestNDJSONLine(wrongSubsystem))
    }

    func testQualificationValidatorRejectsIncompleteAndPassesCompleteReport() {
        var fp = DeviceFingerprint()
        fp.peripheralUUID = "11111111-2222-3333-4444-555555555555"
        fp.hidLocationID = 12345

        // 1. Only 1 press per button (even with 65.5s voice) -> MUST NOT qualify as native even if tier string says native!
        var incompleteTrials: [String: ButtonTrialStats] = [:]
        for btn in RemoteButton.ordinaryButtons {
            incompleteTrials[btn.rawValue] = ButtonTrialStats(presses: 1, releases: 1)
        }
        var voice = VoiceProbeStats()
        voice.frameCount = 500
        voice.measuredDurationSeconds = 65.5

        let fakeReport = QualificationReport(
            timestampISO8601: "2026-12-01T20:00:00Z",
            osVersion: "27.2.1",
            source: .iohid,
            requiredButtonTrials: 20,
            requiredVoiceSeconds: 65.0,
            maxDroppedFramesAllowed: 5,
            leakObservationVerified: true,
            seizeVerified: true,
            fingerprint: fp,
            buttonTrials: incompleteTrials,
            voiceStats: voice,
            tier: .native
        )
        let badRes = QualificationReport.validate(fakeReport)
        XCTAssertFalse(badRes.passedFullQualification)
        XCTAssertEqual(badRes.tier, .voiceOnly)

        // 2. Full 3 trials per button + 4s voice against 5s requirement MUST fail!
        voice.measuredDurationSeconds = 4.0
        var fullTrials: [String: ButtonTrialStats] = [:]
        for btn in RemoteButton.ordinaryButtons {
            fullTrials[btn.rawValue] = ButtonTrialStats(presses: 3, releases: 3, duplicatesSuspected: 0, osLeaksObserved: 0)
        }
        let shortVoiceReport = QualificationReport(
            timestampISO8601: "2026-12-01T20:00:00Z",
            osVersion: "27.2.1",
            source: .iohid,
            requiredButtonTrials: 3,
            requiredVoiceSeconds: 5.0,
            maxDroppedFramesAllowed: 5,
            leakObservationVerified: true,
            seizeVerified: true,
            fingerprint: fp,
            buttonTrials: fullTrials,
            voiceStats: voice,
            tier: .native
        )
        let shortVoiceRes = QualificationReport.validate(shortVoiceReport)
        XCTAssertFalse(shortVoiceRes.passedFullQualification)
        XCTAssertTrue(shortVoiceRes.failures.contains("insufficient_voice_duration"))

        // 3. Unverified OS leak observation fails full qualification
        voice.measuredDurationSeconds = 5.5
        let unverifiedLeakReport = QualificationReport(
            timestampISO8601: "2026-12-01T20:00:00Z",
            osVersion: "27.2.1",
            source: .iohid,
            requiredButtonTrials: 3,
            requiredVoiceSeconds: 5.0,
            maxDroppedFramesAllowed: 5,
            leakObservationVerified: false,
            seizeVerified: true,
            fingerprint: fp,
            buttonTrials: fullTrials,
            voiceStats: voice,
            tier: .native
        )
        let leakRes = QualificationReport.validate(unverifiedLeakReport)
        XCTAssertFalse(leakRes.passedFullQualification)
        XCTAssertTrue(leakRes.failures.contains("os_leak_observation_unverified"))

        // 4. Report declaring requiredButtonTrials < 3 MUST fail even if observed counts are 3!
        let lowThresholdReport = QualificationReport(
            timestampISO8601: "2026-12-01T20:00:00Z",
            osVersion: "27.2.1",
            source: .iohid,
            requiredButtonTrials: 2,
            requiredVoiceSeconds: 5.0,
            maxDroppedFramesAllowed: 5,
            leakObservationVerified: true,
            seizeVerified: true,
            fingerprint: fp,
            buttonTrials: fullTrials,
            voiceStats: voice,
            tier: .native
        )
        let lowThreshRes = QualificationReport.validate(lowThresholdReport)
        XCTAssertFalse(lowThreshRes.passedFullQualification)
        XCTAssertTrue(lowThreshRes.failures.contains("required_button_trials_below_3"))

        // 5. Unverified HID seize fails native qualification cleanly (both direct and missing-key JSON decode)
        let unseizedReport = QualificationReport(
            timestampISO8601: "2026-12-01T20:00:00Z",
            osVersion: "27.2.1",
            source: .iohid,
            requiredButtonTrials: 3,
            requiredVoiceSeconds: 5.0,
            maxDroppedFramesAllowed: 5,
            leakObservationVerified: true,
            seizeVerified: false,
            fingerprint: fp,
            buttonTrials: fullTrials,
            voiceStats: voice,
            tier: .native
        )
        let unseizedRes = QualificationReport.validate(unseizedReport)
        XCTAssertFalse(unseizedRes.passedFullQualification)
        XCTAssertEqual(unseizedRes.tier, .voiceOnly)
        XCTAssertTrue(unseizedRes.failures.contains("native_iohid_seize_unverified"))

        let goodReport = QualificationReport(
            timestampISO8601: "2026-12-01T20:00:00Z",
            osVersion: "27.2.1",
            source: .iohid,
            requiredButtonTrials: 3,
            requiredVoiceSeconds: 5.0,
            maxDroppedFramesAllowed: 5,
            leakObservationVerified: true,
            seizeVerified: true,
            fingerprint: fp,
            buttonTrials: fullTrials,
            voiceStats: voice,
            tier: .native
        )
        let goodRes = QualificationReport.validate(goodReport)
        XCTAssertTrue(goodRes.passedFullQualification)
        XCTAssertEqual(goodRes.tier, .native)
        XCTAssertTrue(goodRes.failures.isEmpty)

        // Legacy JSON omitting `seizeVerified` MUST decode with seizeVerified=false and fail native!
        let encodedGood = try! JSONEncoder().encode(goodReport)
        var jsonObj = try! JSONSerialization.jsonObject(with: encodedGood) as! [String: Any]
        jsonObj.removeValue(forKey: "seizeVerified")
        let legacyData = try! JSONSerialization.data(withJSONObject: jsonObj)
        let decodedLegacy = try! JSONDecoder().decode(QualificationReport.self, from: legacyData)
        XCTAssertFalse(decodedLegacy.seizeVerified)
        let legacyRes = QualificationReport.validate(decodedLegacy)
        XCTAssertFalse(legacyRes.passedFullQualification)
        XCTAssertEqual(legacyRes.tier, .voiceOnly)
        XCTAssertTrue(legacyRes.failures.contains("native_iohid_seize_unverified"))
    }
}
