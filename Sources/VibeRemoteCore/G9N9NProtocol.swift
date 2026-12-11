import Foundation

public enum RemoteButton: String, CaseIterable, Codable, Sendable {
    case up
    case down
    case left
    case right
    case ok
    case back
    case home
    case youtube
    case netflix
    case volumeUp
    case volumeDown
    case mute
    case power
    case input
    case mic

    public static var ordinaryButtons: [RemoteButton] {
        allCases.filter { $0 != .mic }
    }

    public var displayName: String {
        switch self {
        case .up: return "上"
        case .down: return "下"
        case .left: return "左"
        case .right: return "右"
        case .ok: return "OK"
        case .back: return "返回"
        case .home: return "主页"
        case .youtube: return "YouTube"
        case .netflix: return "Netflix"
        case .volumeUp: return "音量+"
        case .volumeDown: return "音量-"
        case .mute: return "静音"
        case .power: return "电源"
        case .input: return "输入源"
        case .mic: return "语音键"
        }
    }
}

public enum InputSourceKind: String, Codable, Sendable {
    case iohid
    case btleServerLog = "btle-log"
    case coreBluetoothATVV = "corebluetooth-atvv"
}

public enum QualificationTier: String, Codable, Sendable {
    case native
    case logCompatibility = "log-compatibility"
    case voiceOnly = "voice-only"
    case notQualified = "not-qualified"
}

public enum G9N9NReportLayout: String, Codable, Sendable {
    case indexedReport1
    case consumerLE16Report2
    case auto
}

public enum G9N9NProtocol {
    public static let vendorID: Int = 0x18D1
    public static let productID: Int = 0x9450

    public static func isCandidateName(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        return [
            "chromecast",
            "chromecast remote",
            "chromecast voice remote",
            "chromecast 遥控器",
            "g9n9n"
        ].contains(normalized)
    }

    public static let consumerUsageToButton: [UInt16: RemoteButton] = [
        0x0042: .up,
        0x0043: .down,
        0x0044: .left,
        0x0045: .right,
        0x0041: .ok,
        0x0224: .back,
        0x0223: .home,
        0x00E9: .volumeUp,
        0x00EA: .volumeDown,
        0x00E2: .mute,
        0x0077: .youtube,
        0x0078: .netflix,
        0x0189: .input,
        0x0089: .input,
        0x019E: .power
    ]

    /// Standard Chromecast G9N9N Report ID 1 indexed usage table (1-based index).
    public static let indexedConsumerUsages: [UInt16] = [
        0x019E, // 1: Power
        0x00CD, // 2: Play/Pause (not physically populated on standard G9N9N)
        0x0042, // 3: Up
        0x0043, // 4: Down
        0x0044, // 5: Left
        0x0045, // 6: Right
        0x0041, // 7: OK
        0x00E2, // 8: Mute
        0x0221, // 9: Search/Assistant HID fallback
        0x0223, // 10: Home
        0x0224, // 11: Back
        0x00E9, // 12: Volume+
        0x00EA, // 13: Volume-
        0x0077, // 14: YouTube
        0x0078, // 15: Netflix
        0x0079, // 16: Star/Reserved
        0x0089  // 17: Input
    ]

    public static let indexedDescriptorPrefix = Data([
        0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, 0x85, 0x01,
        0x0A, 0x9E, 0x01, 0x09, 0xCD, 0x09, 0x42, 0x09, 0x43,
        0x09, 0x44, 0x09, 0x45, 0x09, 0x41, 0x09, 0xE2,
        0x0A, 0x21, 0x02, 0x0A, 0x23, 0x02, 0x0A, 0x24, 0x02,
        0x09, 0xE9, 0x09, 0xEA, 0x09, 0x77, 0x09, 0x78,
        0x09, 0x79, 0x09, 0x89, 0x15, 0x01, 0x25, 0x11,
        0x95, 0x02, 0x75, 0x08, 0x81, 0x00, 0xC0
    ])

    public static func detectLayout(descriptor: Data?) -> G9N9NReportLayout {
        if let descriptor, descriptor.starts(with: indexedDescriptorPrefix) {
            return .indexedReport1
        }
        return .auto
    }

    /// Strict HID report decoder.
    /// - When `payloadOnly == false` (native IOHID): Report ID 1 requires 3-byte `[0x01, idx1, idx2]` or exact 2-byte `[idx1, idx2]` (never guesses ID-prefixed 1-byte short reports as 2-byte payload if first byte == 1 with descriptor mismatch); `[0x00]` is explicit release-all.
    /// - When `payloadOnly == true` (BTLEServer log): Report ID 1 allows 1 or 2 bytes; Report ID 2 requires 2 or 4 bytes and rejects packets where all non-zero usages are unknown.
    public static func decodeReport(
        reportID: UInt32,
        data: Data,
        layout: G9N9NReportLayout = .auto,
        payloadOnly: Bool = false
    ) -> Set<RemoteButton>? {
        let resolvedLayout: G9N9NReportLayout
        if layout == .auto {
            if reportID == 1 {
                resolvedLayout = .indexedReport1
            } else if reportID == 2 {
                resolvedLayout = .consumerLE16Report2
            } else {
                return nil
            }
        } else {
            resolvedLayout = layout
        }

        switch resolvedLayout {
        case .indexedReport1:
            guard reportID == 1 else { return nil }
            var bytes = [UInt8](data)
            if !payloadOnly {
                if bytes == [0x00] { return [] }
                if bytes.count == 3, bytes.first == 0x01 {
                    bytes.removeFirst()
                } else {
                    // Reject ambiguous 1-byte or 2-byte native packets unless BTLEServer log payloadOnly=true
                    return nil
                }
            } else {
                guard bytes.count == 1 || bytes.count == 2 else { return nil }
            }
            guard bytes.allSatisfy({ Int($0) <= indexedConsumerUsages.count }) else {
                return nil
            }
            var pressed = Set<RemoteButton>()
            var sawNonZeroUnknown = false
            for idx in bytes where idx != 0 {
                let usage = indexedConsumerUsages[Int(idx) - 1]
                if let button = consumerUsageToButton[usage] {
                    pressed.insert(button)
                } else {
                    sawNonZeroUnknown = true
                }
            }
            if pressed.isEmpty && sawNonZeroUnknown {
                return nil
            }
            return pressed

        case .consumerLE16Report2:
            guard reportID == 2 else { return nil }
            var bytes = [UInt8](data)
            if !payloadOnly {
                if bytes.count == 3 && bytes.first == 0x02 {
                    bytes.removeFirst()
                } else if bytes.count == 5 && bytes.first == 0x02 {
                    bytes.removeFirst()
                } else if bytes.count != 2 && bytes.count != 4 {
                    return nil
                }
            } else {
                guard bytes.count == 2 || bytes.count == 4 else { return nil }
            }
            var pressed = Set<RemoteButton>()
            var sawNonZeroUnknown = false
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                let usage = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                if usage == 0 { continue }
                if let button = consumerUsageToButton[usage] {
                    pressed.insert(button)
                } else {
                    sawNonZeroUnknown = true
                }
            }
            if pressed.isEmpty && sawNonZeroUnknown {
                return nil
            }
            return pressed

        case .auto:
            return nil
        }
    }
}

public struct ButtonTrialStats: Codable, Equatable, Sendable {
    public var presses: Int = 0
    public var releases: Int = 0
    public var duplicatesSuspected: Int = 0
    public var osLeaksObserved: Int = 0

    public init(presses: Int = 0, releases: Int = 0, duplicatesSuspected: Int = 0, osLeaksObserved: Int = 0) {
        self.presses = presses
        self.releases = releases
        self.duplicatesSuspected = duplicatesSuspected
        self.osLeaksObserved = osLeaksObserved
    }

    public func meetsRequirement(minTrials: Int) -> Bool {
        presses >= minTrials
            && releases >= minTrials
            && duplicatesSuspected == 0
            && osLeaksObserved == 0
    }
}

public struct VoiceProbeStats: Codable, Equatable, Sendable {
    public var packetCount: Int = 0
    public var frameCount: Int = 0
    public var droppedFrames: Int = 0
    public var firstPacketLatencyMs: Double?
    public var measuredDurationSeconds: Double = 0
    public var stopReason: String?

    public init() {}
}

public struct DeviceFingerprint: Codable, Equatable, Sendable {
    public var peripheralUUID: String?
    public var name: String?
    public var vendorID: Int?
    public var productID: Int?
    public var hidVersion: Int?
    public var hidLocationID: Int?
    public var firmwareRevision: String?
    public var hardwareRevision: String?
    public var modelNumber: String?
    public var reportDescriptorHash: String?
    public var observedReportShapes: [String] = []

    public init() {}
}

public struct QualificationValidationResult: Equatable, Sendable {
    public let tier: QualificationTier
    public let passedFullQualification: Bool
    public let failures: [String]
}

/// Independent whole-run observation for the log fallback. Any OS key during the controlled
/// trial is treated as possible pass-through, irrespective of when the BLE log arrives.
public struct LogPassthroughObservation: Codable, Equatable, Sendable {
    private let methodVersion: Int
    public private(set) var systemKeyEvents = 0
    public private(set) var completed = false

    enum CodingKeys: String, CodingKey { case methodVersion, systemKeyEvents, completed }

    public init() { methodVersion = 4 }
    public mutating func recordSystemKey() { systemKeyEvents += 1 }
    public mutating func finish() { completed = true }
    public var allowsReplay: Bool { methodVersion == 4 && completed && systemKeyEvents == 0 }
}

public struct QualificationReport: Codable, Equatable, Sendable {
    public var timestampISO8601: String
    public var osVersion: String
    public var source: InputSourceKind
    public var requiredButtonTrials: Int
    public var requiredVoiceSeconds: Double
    public var maxDroppedFramesAllowed: Int
    public var leakObservationVerified: Bool
    public var logPassthroughObservation: LogPassthroughObservation?
    public var seizeVerified: Bool
    public var fingerprint: DeviceFingerprint
    public var buttonTrials: [String: ButtonTrialStats]
    public var voiceStats: VoiceProbeStats
    public var tier: QualificationTier
    public var notes: [String]

    enum CodingKeys: String, CodingKey {
        case timestampISO8601
        case osVersion
        case source
        case requiredButtonTrials
        case requiredVoiceSeconds
        case maxDroppedFramesAllowed
        case leakObservationVerified
        case logPassthroughObservation
        case seizeVerified
        case fingerprint
        case buttonTrials
        case voiceStats
        case tier
        case notes
    }

    public init(
        timestampISO8601: String,
        osVersion: String,
        source: InputSourceKind,
        requiredButtonTrials: Int = 3,
        requiredVoiceSeconds: Double = 5.0,
        maxDroppedFramesAllowed: Int = 5,
        leakObservationVerified: Bool = false,
        seizeVerified: Bool = false,
        logPassthroughObservation: LogPassthroughObservation? = nil,
        fingerprint: DeviceFingerprint,
        buttonTrials: [String: ButtonTrialStats],
        voiceStats: VoiceProbeStats,
        tier: QualificationTier,
        notes: [String] = []
    ) {
        self.timestampISO8601 = timestampISO8601
        self.osVersion = osVersion
        self.source = source
        self.requiredButtonTrials = requiredButtonTrials
        self.requiredVoiceSeconds = requiredVoiceSeconds
        self.maxDroppedFramesAllowed = maxDroppedFramesAllowed
        self.leakObservationVerified = leakObservationVerified
        self.seizeVerified = seizeVerified
        self.logPassthroughObservation = logPassthroughObservation
        self.fingerprint = fingerprint
        self.buttonTrials = buttonTrials
        self.voiceStats = voiceStats
        self.tier = tier
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.timestampISO8601 = try container.decode(String.self, forKey: .timestampISO8601)
        self.osVersion = try container.decode(String.self, forKey: .osVersion)
        self.source = try container.decode(InputSourceKind.self, forKey: .source)
        self.requiredButtonTrials = try container.decode(Int.self, forKey: .requiredButtonTrials)
        self.requiredVoiceSeconds = try container.decode(Double.self, forKey: .requiredVoiceSeconds)
        self.maxDroppedFramesAllowed = try container.decode(Int.self, forKey: .maxDroppedFramesAllowed)
        self.leakObservationVerified = try container.decode(Bool.self, forKey: .leakObservationVerified)
        self.seizeVerified = try container.decodeIfPresent(Bool.self, forKey: .seizeVerified) ?? false
        self.logPassthroughObservation = try container.decodeIfPresent(LogPassthroughObservation.self, forKey: .logPassthroughObservation)
        self.fingerprint = try container.decode(DeviceFingerprint.self, forKey: .fingerprint)
        self.buttonTrials = try container.decode([String: ButtonTrialStats].self, forKey: .buttonTrials)
        self.voiceStats = try container.decode(VoiceProbeStats.self, forKey: .voiceStats)
        self.tier = try container.decode(QualificationTier.self, forKey: .tier)
        self.notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
    }

    /// A signed-app restart, OS update, or remote reconnect does not prove old replay evidence
    /// still applies. A fresh live firmware read is required before enabling the log monitor.
    public func matchesLogReplayEnvironment(osVersion: String, live: DeviceFingerprint) -> Bool {
        guard source == .btleServerLog, self.osVersion == osVersion,
              let enrolled = fingerprint.peripheralUUID, !enrolled.isEmpty,
              live.peripheralUUID?.uppercased() == enrolled.uppercased(),
              let firmware = fingerprint.firmwareRevision, !firmware.isEmpty else { return false }
        return live.firmwareRevision == firmware
    }

    /// Recomputes and validates qualification tier from raw metrics, never trusting a caller-supplied `tier` string.
    public static func validate(_ report: QualificationReport) -> QualificationValidationResult {
        var failures: [String] = []

        if (report.fingerprint.peripheralUUID ?? "").isEmpty {
            failures.append("missing_enrolled_peripheral_uuid")
        }
        if report.source == .iohid && report.fingerprint.hidLocationID == nil {
            failures.append("missing_enrolled_hid_location_id")
        }
        let seizeOK = (report.source != .iohid) || report.seizeVerified
        if !seizeOK {
            failures.append("native_iohid_seize_unverified")
        }
        if report.requiredButtonTrials < 3 {
            failures.append("required_button_trials_below_3")
        }
        if report.requiredVoiceSeconds < 5.0 {
            failures.append("required_voice_seconds_below_5")
        }
        if !report.leakObservationVerified {
            failures.append("os_leak_observation_unverified")
        }

        let logFirmwareAvailable = report.source != .btleServerLog ||
            !(report.fingerprint.firmwareRevision?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        if !logFirmwareAvailable { failures.append("log_firmware_revision_missing_requalify") }
        let replayEvidenceOK = logFirmwareAvailable && (report.source == .iohid || (
            report.source == .btleServerLog && report.logPassthroughObservation?.allowsReplay == true
        ))
        if !replayEvidenceOK { failures.append("log_passthrough_audit_required_or_system_keys_observed") }
        let minTrials = max(3, report.requiredButtonTrials)
        var allButtonsPassed = replayEvidenceOK && report.leakObservationVerified && seizeOK && report.requiredButtonTrials >= 3 && report.requiredVoiceSeconds >= 5.0
        for btn in RemoteButton.ordinaryButtons {
            guard let stat = report.buttonTrials[btn.rawValue] else {
                allButtonsPassed = false
                failures.append("missing_button_\(btn.rawValue)")
                continue
            }
            if stat.presses < minTrials || stat.releases < minTrials {
                allButtonsPassed = false
                failures.append("insufficient_trials_\(btn.rawValue)")
            }
            if stat.duplicatesSuspected > 0 {
                allButtonsPassed = false
                failures.append("duplicate_events_\(btn.rawValue)")
            }
            if stat.osLeaksObserved > 0 {
                allButtonsPassed = false
                failures.append("os_leak_\(btn.rawValue)")
            }
        }

        let voiceDurationOK = report.voiceStats.frameCount > 0
            && report.voiceStats.measuredDurationSeconds >= max(5.0, report.requiredVoiceSeconds)
        let voiceDropOK = report.voiceStats.droppedFrames <= max(0, report.maxDroppedFramesAllowed)
        if !voiceDurationOK {
            failures.append("insufficient_voice_duration")
        }
        if !voiceDropOK {
            failures.append("excessive_voice_frame_drops")
        }

        let voicePassed = voiceDurationOK && voiceDropOK && !(report.fingerprint.peripheralUUID ?? "").isEmpty
        let identityBound = !(report.fingerprint.peripheralUUID ?? "").isEmpty
            && (report.source != .iohid || report.fingerprint.hidLocationID != nil)

        let computedTier: QualificationTier
        if identityBound && seizeOK && allButtonsPassed && voicePassed {
            computedTier = (report.source == .iohid) ? .native : .logCompatibility
        } else if voicePassed {
            computedTier = .voiceOnly
        } else {
            computedTier = .notQualified
        }

        return QualificationValidationResult(
            tier: computedTier,
            passedFullQualification: (computedTier == .native || computedTier == .logCompatibility),
            failures: failures
        )
    }
}

/// Buffers NDJSON chunks for `vibe-remote-probe` and tracks unparsed trailing bytes
/// so qualification never finalizes while a partial line (such as a split `<private>` record) remains unparsed.
public struct LogNDJSONLineBuffer {
    private var buffer = Data()

    public init() {}

    public var hasTrailingBytes: Bool { !buffer.isEmpty }

    public mutating func reset() {
        buffer.removeAll()
    }

    public mutating func append<S: Sequence>(_ bytes: S, parser: BTLEServerLogParser) -> [BTLEServerLogEvent] where S.Element == UInt8 {
        buffer.append(contentsOf: bytes)
        var events: [BTLEServerLogEvent] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: 0..<nl)
            buffer.removeSubrange(0...nl)
            if let line = String(data: lineData, encoding: .utf8),
               let ev = parser.ingestNDJSONLine(line) {
                events.append(ev)
            }
        }
        return events
    }

    public func canFinalize(readerInvalidated: Bool, processRunning: Bool, pipeQuiet: Bool) -> Bool {
        !readerInvalidated && !hasTrailingBytes && processRunning && pipeQuiet
    }
}
