import Foundation

public enum ATVVProtocol {
    public static let serviceUUIDString = "AB5E0001-5A21-4F05-BC7D-AF01F617B664"
    public static let transmitUUIDString = "AB5E0002-5A21-4F05-BC7D-AF01F617B664"
    public static let audioUUIDString = "AB5E0003-5A21-4F05-BC7D-AF01F617B664"
    public static let controlUUIDString = "AB5E0004-5A21-4F05-BC7D-AF01F617B664"

    public static let batteryServiceUUIDString = "180F"
    public static let batteryLevelUUIDString = "2A19"
    public static let deviceInfoServiceUUIDString = "180A"
    public static let firmwareRevisionUUIDString = "2A26"
    public static let hardwareRevisionUUIDString = "2A27"
    public static let modelNumberUUIDString = "2A24"
    public static let pnpIDUUIDString = "2A50"

    // Control notification opcodes (Remote -> Host)
    public static let controlAudioStop: UInt8 = 0x00
    public static let controlAudioStart: UInt8 = 0x04
    public static let controlStartSearch: UInt8 = 0x08
    public static let controlAudioSync: UInt8 = 0x0A
    public static let controlCapabilitiesResp: UInt8 = 0x0B
    public static let controlMicOpenError: UInt8 = 0x0C

    // Write commands (Host -> Remote)
    public static let getCapabilitiesV10 = Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03])

    public static func microphoneOpen(version: UInt16 = 0x0100, codec: UInt8 = 0x01) -> Data {
        if version >= 0x0100 {
            return Data([0x0C, 0x00])
        }
        return Data([0x0C, 0x00, codec])
    }

    public static func microphoneClose(version: UInt16 = 0x0100, sessionID: UInt8 = 0x00) -> Data {
        if version >= 0x0100 {
            return Data([0x0D, sessionID])
        }
        return Data([0x0D])
    }

    public static func microphoneExtend(version: UInt16 = 0x0100, sessionID: UInt8 = 0x00) -> Data {
        guard version >= 0x0100 else { return Data() }
        return Data([0x0E, sessionID])
    }

    public static func supportsFrameSize(_ frameSize: Int) -> Bool {
        // ATVV v1.0 commonly negotiates 20 or 128 byte frames; v0.4 uses >=26 byte frames with 6-byte header.
        frameSize >= 20 && frameSize <= 512 && frameSize % 2 == 0
    }
}

public enum ATVVStreamMode: String, Codable, Equatable, Sendable {
    case v1Headerless
    case v04FramedHeader
}

public struct ATVVCapabilities: Equatable, Codable, Sendable {
    public let version: UInt16
    public let codecs: UInt16
    public let interaction: UInt8
    public let frameSize: Int
    public let bytesPerCharacteristic: Int
    public let selectedCodec: UInt8
    public let sampleRate: Int

    public var streamMode: ATVVStreamMode {
        version >= 0x0100 ? .v1Headerless : .v04FramedHeader
    }

    public init(
        version: UInt16,
        codecs: UInt16,
        interaction: UInt8,
        frameSize: Int,
        bytesPerCharacteristic: Int,
        selectedCodec: UInt8,
        sampleRate: Int
    ) {
        self.version = version
        self.codecs = codecs
        self.interaction = interaction
        self.frameSize = frameSize
        self.bytesPerCharacteristic = bytesPerCharacteristic
        self.selectedCodec = selectedCodec
        self.sampleRate = sampleRate
    }

    public var versionString: String {
        let major = (version >> 8) & 0xFF
        let minor = version & 0xFF
        return "\(major).\(minor)"
    }

    public static let defaultV10 = ATVVCapabilities(
        version: 0x0100,
        codecs: 0x0003,
        interaction: 0x03,
        frameSize: 128,
        bytesPerCharacteristic: 20,
        selectedCodec: 0x02,
        sampleRate: 16_000
    )

    public static func sampleRate(forVersion version: UInt16, codec: UInt8) -> Int {
        if codec == 0x02 { return 16_000 }
        if codec == 0x01 { return version >= 0x0100 ? 16_000 : 8_000 }
        return 16_000
    }

    public static func parse(_ data: Data) -> ATVVCapabilities? {
        let bytes = [UInt8](data)
        guard bytes.count >= 7, bytes[0] == ATVVProtocol.controlCapabilitiesResp else {
            return nil
        }
        let version = (UInt16(bytes[1]) << 8) | UInt16(bytes[2])
        let codecs: UInt16
        let interaction: UInt8
        if version >= 0x0100 {
            codecs = UInt16(bytes[3])
            interaction = bytes[4]
        } else {
            codecs = (UInt16(bytes[3]) << 8) | UInt16(bytes[4])
            interaction = 0
        }

        let rawFrameSize = Int((UInt16(bytes[5]) << 8) | UInt16(bytes[6]))
        let defaultFrameSize = version >= 0x0100 ? 20 : 128
        let frameSize = ATVVProtocol.supportsFrameSize(rawFrameSize) ? rawFrameSize : defaultFrameSize

        let bytesPerChar: Int
        if bytes.count >= 9 {
            let parsed = Int((UInt16(bytes[7]) << 8) | UInt16(bytes[8]))
            bytesPerChar = parsed > 0 ? parsed : 20
        } else {
            bytesPerChar = 20
        }

        let selectedCodec: UInt8
        if (codecs & 0x0002) != 0 {
            selectedCodec = 0x02
        } else if (codecs & 0x0001) != 0 {
            selectedCodec = 0x01
        } else {
            return nil
        }

        return ATVVCapabilities(
            version: version,
            codecs: codecs,
            interaction: interaction,
            frameSize: frameSize,
            bytesPerCharacteristic: bytesPerChar,
            selectedCodec: selectedCodec,
            sampleRate: sampleRate(forVersion: version, codec: selectedCodec)
        )
    }
}

public enum ATVVControlEvent: Equatable, Sendable {
    case audioStop(reason: UInt8)
    case audioStart(reason: UInt8, codec: UInt8, sessionID: UInt8)
    case startSearch
    case audioSync(codec: UInt8, sequenceNumber: UInt16, prevSample: Int16, stepIndex: UInt8)
    case capabilities(ATVVCapabilities)
    case micOpenError(code: UInt16)
    case unknown(opcode: UInt8, raw: Data)

    public static func parse(_ data: Data) -> ATVVControlEvent? {
        let bytes = [UInt8](data)
        guard let opcode = bytes.first else { return nil }
        switch opcode {
        case ATVVProtocol.controlAudioStop:
            let reason = bytes.count > 1 ? bytes[1] : 0
            return .audioStop(reason: reason)
        case ATVVProtocol.controlAudioStart:
            let reason = bytes.count > 1 ? bytes[1] : 0
            let codec = bytes.count > 2 ? bytes[2] : 0x02
            let sessionID = bytes.count > 3 ? bytes[3] : 0x00
            return .audioStart(reason: reason, codec: codec, sessionID: sessionID)
        case ATVVProtocol.controlStartSearch:
            return .startSearch
        case ATVVProtocol.controlAudioSync:
            guard bytes.count >= 7 else { return .unknown(opcode: opcode, raw: data) }
            let codec = bytes[1]
            let seq = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
            let prev = Int16(bitPattern: (UInt16(bytes[4]) << 8) | UInt16(bytes[5]))
            let stepIdx = bytes[6]
            return .audioSync(codec: codec, sequenceNumber: seq, prevSample: prev, stepIndex: stepIdx)
        case ATVVProtocol.controlCapabilitiesResp:
            if let caps = ATVVCapabilities.parse(data) {
                return .capabilities(caps)
            }
            return .unknown(opcode: opcode, raw: data)
        case ATVVProtocol.controlMicOpenError:
            let code: UInt16 = bytes.count >= 3 ? ((UInt16(bytes[1]) << 8) | UInt16(bytes[2])) : UInt16(bytes.count > 1 ? bytes[1] : 0)
            return .micOpenError(code: code)
        default:
            return .unknown(opcode: opcode, raw: data)
        }
    }
}

/// Standard IMA/DVI ADPCM decoder matching Android TV Voice (ATVV) nibble packing (high nibble first).
public struct IMAADPCMDecoder: Sendable {
    public static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]

    public static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    public private(set) var predictor: Int = 0
    public private(set) var stepIndex: Int = 0

    public init() {}

    public mutating func reset(predictor: Int16 = 0, stepIndex: UInt8 = 0) {
        self.predictor = Int(predictor)
        self.stepIndex = min(max(Int(stepIndex), 0), Self.stepTable.count - 1)
    }

    public mutating func decodeNibble(_ nibble: UInt8) -> Int16 {
        let code = Int(nibble & 0x0F)
        let step = Self.stepTable[stepIndex]

        var diff = step >> 3
        if (code & 4) != 0 { diff += step }
        if (code & 2) != 0 { diff += step >> 1 }
        if (code & 1) != 0 { diff += step >> 2 }

        if (code & 8) != 0 {
            predictor -= diff
        } else {
            predictor += diff
        }

        if predictor > 32767 { predictor = 32767 }
        if predictor < -32768 { predictor = -32768 }

        stepIndex += Self.indexTable[code]
        if stepIndex < 0 { stepIndex = 0 }
        if stepIndex >= Self.stepTable.count { stepIndex = Self.stepTable.count - 1 }

        return Int16(predictor)
    }

    /// Encodes PCM16 samples into packed ADPCM nibbles (high nibble first, matching ATVV).
    public static func encodeATVV(samples: [Int16], initialPredictor: Int16 = 0, initialStepIndex: UInt8 = 0) -> Data {
        var predictor = Int(initialPredictor)
        var stepIndex = min(max(Int(initialStepIndex), 0), stepTable.count - 1)
        var nibbles = [UInt8]()
        nibbles.reserveCapacity(samples.count)

        for sample in samples {
            let step = stepTable[stepIndex]
            var diff = Int(sample) - predictor
            var code: Int = 0
            if diff < 0 {
                code = 8
                diff = -diff
            }
            var mask = 4
            var tempStep = step
            var delta = step >> 3
            for _ in 0..<3 {
                if diff >= tempStep {
                    code |= mask
                    diff -= tempStep
                    delta += tempStep
                }
                tempStep >>= 1
                mask >>= 1
            }
            if (code & 8) != 0 {
                predictor -= delta
            } else {
                predictor += delta
            }
            predictor = min(32767, max(-32768, predictor))
            stepIndex = min(stepTable.count - 1, max(0, stepIndex + indexTable[code]))
            nibbles.append(UInt8(code & 0x0F))
        }

        var out = Data()
        out.reserveCapacity((nibbles.count + 1) / 2)
        var i = 0
        while i < nibbles.count {
            let hi = nibbles[i]
            let lo = (i + 1 < nibbles.count) ? nibbles[i + 1] : 0
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }
}

public struct ATVVFrameResult: Sendable {
    public let samples: [Int16]
    public let sequenceNumber: UInt16
    public let droppedFrames: Int
    public let rms: Double
}

/// Reassembles fragmented BLE GATT audio notifications into ATVV frames and decodes to PCM16.
/// - `.v1Headerless`: Google ATVV v1.0 stream (headerless continuous ADPCM frames; `AUDIO_SYNC` carries predictor/stepIndex/sequence).
/// - `.v04FramedHeader`: Legacy ATVV v0.4 stream (6-byte header per frame: seq BE + id + prevSample BE + stepIndex).
public struct ATVVFrameAssembler: Sendable {
    public let frameSize: Int
    public let mode: ATVVStreamMode
    private var buffer = Data()
    private var decoder = IMAADPCMDecoder()
    private var expectedSequence: UInt16?
    private var v1FrameIndex: UInt16 = 0
    public private(set) var decodedFrameCount: Int = 0
    public private(set) var totalDroppedFrames: Int = 0

    public init(frameSize: Int = 20, mode: ATVVStreamMode = .v1Headerless) {
        self.mode = mode
        if mode == .v04FramedHeader {
            self.frameSize = (frameSize >= 26 && ATVVProtocol.supportsFrameSize(frameSize)) ? frameSize : 128
        } else {
            self.frameSize = ATVVProtocol.supportsFrameSize(frameSize) ? frameSize : 20
        }
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        decoder.reset()
        expectedSequence = nil
        v1FrameIndex = 0
        decodedFrameCount = 0
        totalDroppedFrames = 0
    }

    public mutating func applySync(sequenceNumber: UInt16, prevSample: Int16, stepIndex: UInt8) {
        switch mode {
        case .v1Headerless:
            // In v1.0, AUDIO_SYNC aligns decoder state and reports sequence for drop accounting.
            decoder.reset(predictor: prevSample, stepIndex: stepIndex)
            if let expected = expectedSequence, sequenceNumber > expected {
                totalDroppedFrames += Int(sequenceNumber - expected)
            }
            expectedSequence = sequenceNumber
            v1FrameIndex = sequenceNumber
            buffer.removeAll(keepingCapacity: true)
        case .v04FramedHeader:
            buffer.removeAll(keepingCapacity: true)
            decoder.reset(predictor: prevSample, stepIndex: stepIndex)
            expectedSequence = sequenceNumber
        }
    }

    public mutating func appendChunk(_ chunk: Data) -> [ATVVFrameResult] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var results: [ATVVFrameResult] = []
        while buffer.count >= frameSize {
            let frame = Data(buffer.prefix(frameSize))
            buffer.removeFirst(frameSize)
            if let decoded = decodeCompleteFrame(frame) {
                results.append(decoded)
            }
        }
        return results
    }

    public mutating func drainRemainder() -> ATVVFrameResult? {
        guard mode == .v1Headerless, !buffer.isEmpty else {
            buffer.removeAll(keepingCapacity: false)
            return nil
        }
        let remainder = buffer
        buffer.removeAll(keepingCapacity: false)
        return decodeV1Payload(remainder)
    }

    private mutating func decodeCompleteFrame(_ frame: Data) -> ATVVFrameResult? {
        switch mode {
        case .v1Headerless:
            return decodeV1Payload(frame)
        case .v04FramedHeader:
            return decodeV04Frame(frame)
        }
    }

    private mutating func decodeV1Payload(_ payload: Data) -> ATVVFrameResult? {
        guard !payload.isEmpty else { return nil }
        var samples = [Int16]()
        samples.reserveCapacity(payload.count * 2)
        var sumSquares: Double = 0
        for byte in payload {
            let hi = (byte >> 4) & 0x0F
            let lo = byte & 0x0F
            let s1 = decoder.decodeNibble(hi)
            let s2 = decoder.decodeNibble(lo)
            samples.append(s1)
            samples.append(s2)
            let f1 = Double(s1) / 32768.0
            let f2 = Double(s2) / 32768.0
            sumSquares += f1 * f1 + f2 * f2
        }
        let seq = v1FrameIndex
        v1FrameIndex &+= 1
        expectedSequence = v1FrameIndex
        decodedFrameCount += 1
        let rms = samples.isEmpty ? 0.0 : sqrt(sumSquares / Double(samples.count))
        return ATVVFrameResult(samples: samples, sequenceNumber: seq, droppedFrames: 0, rms: rms)
    }

    private mutating func decodeV04Frame(_ frame: Data) -> ATVVFrameResult? {
        guard frame.count >= 7 else { return nil }
        let bytes = [UInt8](frame)
        let seq = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let prevSample = Int16(bitPattern: (UInt16(bytes[3]) << 8) | UInt16(bytes[4]))
        let rawStepIndex = bytes[5]

        var dropped = 0
        if let expected = expectedSequence {
            if seq > expected {
                dropped = Int(seq - expected)
            } else if seq < expected && (expected &- seq) > 0x8000 {
                dropped = Int(seq &+ (0xFFFF - expected) &+ 1)
            }
        }
        totalDroppedFrames += dropped
        expectedSequence = seq &+ 1

        decoder.reset(predictor: prevSample, stepIndex: rawStepIndex)

        var samples = [Int16]()
        samples.reserveCapacity((bytes.count - 6) * 2)
        var sumSquares: Double = 0

        for idx in 6..<bytes.count {
            let byte = bytes[idx]
            let hi = (byte >> 4) & 0x0F
            let lo = byte & 0x0F
            let s1 = decoder.decodeNibble(hi)
            let s2 = decoder.decodeNibble(lo)
            samples.append(s1)
            samples.append(s2)
            let f1 = Double(s1) / 32768.0
            let f2 = Double(s2) / 32768.0
            sumSquares += f1 * f1 + f2 * f2
        }

        decodedFrameCount += 1
        let rms = samples.isEmpty ? 0.0 : sqrt(sumSquares / Double(samples.count))
        return ATVVFrameResult(samples: samples, sequenceNumber: seq, droppedFrames: dropped, rms: rms)
    }
}
