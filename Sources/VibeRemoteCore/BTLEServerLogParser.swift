import Foundation

public enum BTLEServerLogEvent: Equatable, Sendable {
    case buttons(peripheralUUID: String, reportID: UInt32, pressed: Set<RemoteButton>, timestamp: TimeInterval)
    case redactedDetected(timestamp: TimeInterval)
    case ambiguousDropped(reason: String, timestamp: TimeInterval)
    case unattributedDropped(reportID: UInt32, timestamp: TimeInterval)
}

/// Parses `log stream --style ndjson --level debug --predicate 'subsystem == "com.apple.bluetooth"'`
/// and attributes BTLEServer short HID reports strictly within a 100 ms freshness window.
public final class BTLEServerLogParser {
    public let enrolledPeripheralUUID: String
    public let correlationWindowSeconds: TimeInterval
    private let layout: G9N9NReportLayout

    private struct DispatchEntry {
        let peripheralUUID: String
        let timestamp: TimeInterval
    }

    private var recentDispatches: [DispatchEntry] = []

    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoFormatterPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let usFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        return df
    }()
    private static let secFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ssZ"
        return df
    }()

    public init(
        enrolledPeripheralUUID: String,
        correlationWindowSeconds: TimeInterval = 0.100,
        layout: G9N9NReportLayout = .auto
    ) {
        self.enrolledPeripheralUUID = enrolledPeripheralUUID.uppercased()
        self.correlationWindowSeconds = correlationWindowSeconds
        self.layout = layout
    }

    public func reset() {
        recentDispatches.removeAll()
    }

    /// Processes a single NDJSON line from `/usr/bin/log stream --style ndjson`.
    /// Rejects missing/unexpected subsystem or unparseable timestamps (fail-closed).
    public func ingestNDJSONLine(_ line: String) -> BTLEServerLogEvent? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["eventMessage"] as? String else {
            return nil
        }
        guard let subsystem = obj["subsystem"] as? String, subsystem == "com.apple.bluetooth" else {
            return nil
        }
        guard let ts = parseTimestamp(obj["timestamp"] as? String) else {
            // Never fabricate processing time for unparseable event timestamps.
            return nil
        }
        let category = (obj["category"] as? String) ?? ""
        guard let processPath = obj["processImagePath"] as? String, !processPath.isEmpty else {
            return nil
        }
        return ingestMessage(message, category: category, processPath: processPath, timestamp: ts)
    }

    /// Processes a parsed log message with an explicit event timestamp.
    public func ingestMessage(
        _ message: String,
        category: String = "",
        processPath: String,
        timestamp: TimeInterval
    ) -> BTLEServerLogEvent? {
        pruneDispatches(olderThan: timestamp - correlationWindowSeconds)

        // Check redaction BEFORE any dispatch or report parsing.
        if (message.contains("Updated input report for ID #") || message.contains("Dispatching GATT"))
            && message.contains("<private>") {
            return .redactedDetected(timestamp: timestamp)
        }

        if message.contains("Dispatching GATT") {
            guard processPath.hasSuffix("/bluetoothd") else {
                return nil
            }
            if let uuid = extractDispatchedDeviceUUID(from: message) {
                recentDispatches.append(DispatchEntry(peripheralUUID: uuid.uppercased(), timestamp: timestamp))
            }
            return nil
        }

        guard message.contains("Updated input report for ID #"),
              category == "BTLEServer",
              processPath.hasSuffix("/BTLEServer") || processPath.hasSuffix("/bluetoothd") else {
            return nil
        }

        guard let parsed = extractInputReport(from: message) else {
            return nil
        }

        // Strict window: dispatch must precede report (or align within +-5ms clock jitter) inside 100ms bound.
        let validDispatches = recentDispatches.filter {
            let delta = timestamp - $0.timestamp
            return delta >= -0.005 && delta <= correlationWindowSeconds
        }

        let distinctUUIDs = Set(validDispatches.map { $0.peripheralUUID })
        if distinctUUIDs.isEmpty {
            return .unattributedDropped(reportID: parsed.reportID, timestamp: timestamp)
        }
        if distinctUUIDs.count > 1 {
            return .ambiguousDropped(reason: "competing_peripherals_in_window", timestamp: timestamp)
        }
        guard let attributedUUID = distinctUUIDs.first else {
            return .unattributedDropped(reportID: parsed.reportID, timestamp: timestamp)
        }
        guard attributedUUID == enrolledPeripheralUUID else {
            return .ambiguousDropped(reason: "unenrolled_peripheral", timestamp: timestamp)
        }

        // Consume matched dispatches up to this report.
        recentDispatches.removeAll { $0.peripheralUUID == attributedUUID && $0.timestamp <= timestamp + 0.005 }

        guard let buttons = G9N9NProtocol.decodeReport(
            reportID: parsed.reportID,
            data: parsed.bytes,
            layout: layout,
            payloadOnly: true
        ) else {
            return nil
        }

        return .buttons(
            peripheralUUID: attributedUUID,
            reportID: parsed.reportID,
            pressed: buttons,
            timestamp: timestamp
        )
    }

    private func pruneDispatches(olderThan cutoff: TimeInterval) {
        recentDispatches.removeAll { $0.timestamp < cutoff }
    }

    private func parseTimestamp(_ raw: String?) -> TimeInterval? {
        guard let raw, !raw.isEmpty else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isoCandidate = trimmed.replacingOccurrences(of: " ", with: "T")
        if let date = Self.isoFormatterWithFractional.date(from: isoCandidate) {
            return date.timeIntervalSince1970
        }
        if let date = Self.isoFormatterPlain.date(from: isoCandidate) {
            return date.timeIntervalSince1970
        }
        if let d = Self.usFormatter.date(from: trimmed) {
            return d.timeIntervalSince1970
        }
        return Self.secFormatter.date(from: trimmed)?.timeIntervalSince1970
    }

    private func extractDispatchedDeviceUUID(from message: String) -> String? {
        let pattern = #"for device \"([0-9A-Fa-f-]{36})\""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
              let range = Range(match.range(at: 1), in: message) else {
            return nil
        }
        return String(message[range])
    }

    private func extractInputReport(from message: String) -> (reportID: UInt32, bytes: Data)? {
        let pattern = #"Updated input report for ID #(\d+):\s*\{length = \d+,\s*bytes = 0x([0-9A-Fa-f]+)\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
              let idRange = Range(match.range(at: 1), in: message),
              let hexRange = Range(match.range(at: 2), in: message),
              let reportID = UInt32(message[idRange]),
              let data = Self.dataFromHex(String(message[hexRange])) else {
            return nil
        }
        return (reportID, data)
    }

    private static func dataFromHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var data = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}
