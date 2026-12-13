import Foundation

public enum TextSanitizer {
    public static let maxInsertionCharacters = 65536

    /// Sanitizes dictated or canned text before terminal paste:
    /// - Flattens embedded newlines/CRs into single spaces so multi-line ASR cannot trigger accidental command execution.
    /// - Strips ASCII control characters (0x00...0x1F, 0x7F) and Unicode format/bidi control chars.
    /// - Trims surrounding whitespace and clamps length.
    public static func sanitizeForTerminal(_ raw: String) -> String {
        var result = String()
        result.reserveCapacity(min(raw.count, maxInsertionCharacters))
        var pendingSpace = false

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x09 || v == 0x20 {
                if !result.isEmpty {
                    pendingSpace = true
                }
                continue
            }
            if v < 0x20 || v == 0x7F {
                continue
            }
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format {
                continue
            }
            if pendingSpace {
                result.append(" ")
                pendingSpace = false
            }
            result.unicodeScalars.append(scalar)
            if result.count >= maxInsertionCharacters {
                break
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sanitizes text for desktop chat/IDE composers:
    /// - Strips control & format chars (except preserving internal `\n` if multiline allowed).
    /// - ALWAYS strips trailing newlines so dictation never auto-submits on paste.
    public static func sanitizeForDesktopComposer(_ raw: String, allowMultiline: Bool = true) -> String {
        if !allowMultiline {
            return sanitizeForTerminal(raw)
        }
        var result = String()
        result.reserveCapacity(min(raw.count, maxInsertionCharacters))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x0D { continue }
            if v == 0x0A {
                result.append("\n")
                continue
            }
            if v < 0x20 || v == 0x7F {
                continue
            }
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format {
                continue
            }
            result.unicodeScalars.append(scalar)
            if result.count >= maxInsertionCharacters {
                break
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sanitizes speech for device-mode routing:
    /// - Preserves internal and trailing `\n` so downstream strict input validation can see real multiline boundaries.
    /// - Strips CR (`\r`), ASCII control characters, and Unicode control/format chars, and trims only outer spaces/tabs.
    public static func sanitizeForDeviceVoice(_ raw: String) -> String {
        var result = String()
        result.reserveCapacity(min(raw.count, maxInsertionCharacters))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x0D { continue }
            if v == 0x0A {
                result.append("\n")
                continue
            }
            if v < 0x20 || v == 0x7F {
                continue
            }
            if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format {
                continue
            }
            result.unicodeScalars.append(scalar)
            if result.count >= maxInsertionCharacters {
                break
            }
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    }
}
