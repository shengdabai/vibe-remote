import Foundation

public struct ASRWorkerRequest: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String
    public let cmd: String
    public let sampleRate: Int?
    public let pcmBase64: String?
    public let wavPath: String?
    public let hotwords: [String]?

    enum CodingKeys: String, CodingKey {
        case v, id, cmd, hotwords
        case sampleRate = "sample_rate"
        case pcmBase64 = "pcm_base64"
        case wavPath = "wav_path"
    }

    public init(
        v: Int = 1,
        id: String,
        cmd: String,
        sampleRate: Int? = nil,
        pcmBase64: String? = nil,
        wavPath: String? = nil,
        hotwords: [String]? = nil
    ) {
        self.v = v
        self.id = id
        self.cmd = cmd
        self.sampleRate = sampleRate
        self.pcmBase64 = pcmBase64
        self.wavPath = wavPath
        self.hotwords = hotwords
    }
}

public struct ASRWorkerResponse: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String?
    public let ok: Bool
    public let text: String?
    public let error: String?
    public let message: String?
    public let latencyMs: Double?
    public let modelLoaded: Bool?

    enum CodingKeys: String, CodingKey {
        case v, id, ok, text, error, message
        case latencyMs = "latency_ms"
        case modelLoaded = "model_loaded"
    }

    public init(
        v: Int = 1,
        id: String? = nil,
        ok: Bool,
        text: String? = nil,
        error: String? = nil,
        message: String? = nil,
        latencyMs: Double? = nil,
        modelLoaded: Bool? = nil
    ) {
        self.v = v
        self.id = id
        self.ok = ok
        self.text = text
        self.error = error
        self.message = message
        self.latencyMs = latencyMs
        self.modelLoaded = modelLoaded
    }
}
