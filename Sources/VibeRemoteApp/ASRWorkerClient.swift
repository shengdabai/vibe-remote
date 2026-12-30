import Darwin
import Foundation
import VibeRemoteCore

/// Non-blocking, generation-fenced persistent MLX ASR worker client.
/// Uses O_NONBLOCK stdin writes, fails prior requests before restarting,
/// and terminates + resets stalled workers on request timeout.
public final class ASRWorkerClient {
    public let pythonPath: String
    public let workerScriptPath: String
    public let modelDirPath: String
    public let idleUnloadSeconds: Double
    public let requestTimeoutSeconds: Double

    private let stateLock = NSLock()
    private let writeQueue = DispatchQueue(label: "com.viberemote.asr.write")
    private let readQueue = DispatchQueue(label: "com.viberemote.asr.read")
    private let callbackQueue: DispatchQueue

    private struct PendingRequest {
        let timer: DispatchSourceTimer
        let isWarmup: Bool
        let completion: (ASRWorkerResponse) -> Void
    }

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var workerGeneration: UInt64 = 0
    private var idleTicket: UInt64 = 0
    private var pendingCallbacks: [String: PendingRequest] = [:]
    private var readBuffer = Data()

    public init(
        pythonPath: String = ASRWorkerClient.defaultPythonPath(),
        workerScriptPath: String = ASRWorkerClient.defaultWorkerScriptPath(),
        modelDirPath: String = ASRWorkerClient.defaultModelDirPath(),
        idleUnloadSeconds: Double = 90.0,
        requestTimeoutSeconds: Double = 25.0,
        callbackQueue: DispatchQueue = .main
    ) {
        self.pythonPath = pythonPath
        self.workerScriptPath = workerScriptPath
        self.modelDirPath = modelDirPath
        self.idleUnloadSeconds = idleUnloadSeconds
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.callbackQueue = callbackQueue
    }

    deinit {
        stop()
    }

    public static func defaultPythonPath() -> String {
        if let override = ProcessInfo.processInfo.environment["VIBE_REMOTE_ASR_PYTHON"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.local/share/vibe-remote-asr/venv/bin/python"
    }

    public static func defaultModelDirPath() -> String {
        if let override = ProcessInfo.processInfo.environment["VIBE_REMOTE_ASR_MODEL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.local/share/vibe-remote-asr/qwen-0.6b"
    }

    public static func defaultWorkerScriptPath() -> String {
        if let override = ProcessInfo.processInfo.environment["VIBE_REMOTE_ASR_SCRIPT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        if let resourceURL = Bundle.main.resourceURL {
            let bundled = resourceURL.appendingPathComponent("worker/asr_worker.py").path
            if FileManager.default.fileExists(atPath: bundled) {
                return bundled
            }
        }
        let cwd = FileManager.default.currentDirectoryPath
        return "\(cwd)/worker/asr_worker.py"
    }

    private func ensureStartedLocked(failingOrphanedCallbacks orphaned: inout [(String, PendingRequest)]) -> (FileHandle, UInt64)? {
        if let p = process, p.isRunning, let h = stdinHandle {
            return (h, workerGeneration)
        }

        // Fail any pending callbacks from an exited previous worker BEFORE advancing generation!
        for (id, entry) in pendingCallbacks {
            orphaned.append((id, entry))
        }
        pendingCallbacks.removeAll()

        guard FileManager.default.isExecutableFile(atPath: pythonPath),
              FileManager.default.fileExists(atPath: workerScriptPath) else {
            return nil
        }

        workerGeneration &+= 1
        let activeGen = workerGeneration
        readBuffer.removeAll()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.environment = ProcessInfo.processInfo.environment.merging(["PYTHONDONTWRITEBYTECODE": "1"]) { _, new in new }
        proc.arguments = [
            workerScriptPath,
            "--model", modelDirPath,
            "--idle-unload-seconds", String(Int(idleUnloadSeconds)),
            "--serve"
        ]
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let inWriteFD = inPipe.fileHandleForWriting.fileDescriptor
        let existingFlags = fcntl(inWriteFD, F_GETFL, 0)
        if existingFlags >= 0 {
            _ = fcntl(inWriteFD, F_SETFL, existingFlags | O_NONBLOCK)
        }
        _ = fcntl(inWriteFD, F_SETNOSIGPIPE, 1)

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            self?.readQueue.async {
                self?.handleStdoutChunk(data, generation: activeGen)
            }
        }

        proc.terminationHandler = { [weak self] _ in
            self?.readQueue.async {
                self?.failAllPending(generation: activeGen, error: "worker-exited", message: "ASR worker exited")
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinHandle = inPipe.fileHandleForWriting
            return (inPipe.fileHandleForWriting, activeGen)
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            proc.terminationHandler = nil
            return nil
        }
    }

    public func stop() {
        stopIfGeneration(nil)
    }

    // Test ticket and pending work under the same lock that admits a new transcription.
    private func stopIfGeneration(_ expectedGen: UInt64?, ifStillIdle ticket: UInt64? = nil) {
        let toFail: [String: PendingRequest]
        let procToStop: Process?
        let handleToClose: FileHandle?

        stateLock.lock()
        if let ticket, ticket != idleTicket || !pendingCallbacks.isEmpty {
            stateLock.unlock()
            return
        }
        if let expectedGen, workerGeneration != expectedGen {
            stateLock.unlock()
            return
        }
        workerGeneration &+= 1
        toFail = pendingCallbacks
        pendingCallbacks.removeAll()
        procToStop = process
        handleToClose = stdinHandle
        process = nil
        stdinHandle = nil
        readBuffer.removeAll()
        stateLock.unlock()

        for (id, entry) in toFail {
            entry.timer.cancel()
            callbackQueue.async {
                entry.completion(ASRWorkerResponse(v: 1, id: id, ok: false, text: nil, error: "worker-stopped", message: "Worker stopped", latencyMs: nil, modelLoaded: false))
            }
        }

        if let pipe = procToStop?.standardOutput as? Pipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        procToStop?.terminationHandler = nil
        if let proc = procToStop, proc.isRunning {
            if let h = handleToClose,
               let reqData = try? JSONEncoder().encode(ASRWorkerRequest(id: "shutdown", cmd: "shutdown")) {
                var lineData = reqData
                lineData.append(0x0A)
                writeQueue.async {
                    _ = Self.writeNonBlocking(fd: h.fileDescriptor, data: lineData)
                    try? h.close()
                }
            }
            proc.terminate()
        }
    }

    public func ping(completion: @escaping (ASRWorkerResponse) -> Void) {
        send(ASRWorkerRequest(id: UUID().uuidString, cmd: "ping"), completion: completion)
    }

    public func warmup() {
        send(ASRWorkerRequest(id: UUID().uuidString, cmd: "warmup"), skipIfBusy: true) { _ in }
    }

    private static let wavThresholdSamples = 16_000 * 30

    public func transcribe(
        pcm16Samples: [Int16],
        sampleRate: Int = 16_000,
        hotwords: [String]? = nil,
        completion: @escaping (ASRWorkerResponse) -> Void
    ) {
        let safeRate = max(1, sampleRate)
        let audioDuration = Double(pcm16Samples.count) / Double(safeRate)
        let effectiveTimeout = min(600.0, max(requestTimeoutSeconds, audioDuration * 1.5 + 30.0))

        var pcmData = Data(capacity: pcm16Samples.count * 2)
        for s in pcm16Samples {
            var le = s.littleEndian
            withUnsafeBytes(of: &le) { pcmData.append(contentsOf: $0) }
        }

        if pcm16Samples.count > Self.wavThresholdSamples,
           let wavURL = Self.writePrivateTempWAV(pcm16Data: pcmData, sampleRate: safeRate) {
            let req = ASRWorkerRequest(
                id: UUID().uuidString,
                cmd: "transcribe_wav",
                sampleRate: safeRate,
                wavPath: wavURL.path,
                hotwords: hotwords
            )
            send(req, timeoutSeconds: effectiveTimeout) { resp in
                try? FileManager.default.removeItem(at: wavURL)
                completion(resp)
            }
            return
        }

        let req = ASRWorkerRequest(
            id: UUID().uuidString,
            cmd: "transcribe_pcm",
            sampleRate: safeRate,
            pcmBase64: pcmData.base64EncodedString(),
            hotwords: hotwords
        )
        send(req, timeoutSeconds: effectiveTimeout, completion: completion)
    }

    private static func writePrivateTempWAV(pcm16Data: Data, sampleRate: Int) -> URL? {
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("vibe-remote-asr-\(UUID().uuidString).wav")
        let dataSize = UInt32(truncatingIfNeeded: pcm16Data.count)
        let riffSize = UInt32(truncatingIfNeeded: 36 + pcm16Data.count)
        let sr = UInt32(truncatingIfNeeded: sampleRate)
        let byteRate = sr * 2

        var wav = Data(capacity: 44 + pcm16Data.count)
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        var riffLE = riffSize.littleEndian
        withUnsafeBytes(of: &riffLE) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        var fmtSize = UInt32(16).littleEndian
        withUnsafeBytes(of: &fmtSize) { wav.append(contentsOf: $0) }
        var audioFormat = UInt16(1).littleEndian
        withUnsafeBytes(of: &audioFormat) { wav.append(contentsOf: $0) }
        var channels = UInt16(1).littleEndian
        withUnsafeBytes(of: &channels) { wav.append(contentsOf: $0) }
        var srLE = sr.littleEndian
        withUnsafeBytes(of: &srLE) { wav.append(contentsOf: $0) }
        var brLE = byteRate.littleEndian
        withUnsafeBytes(of: &brLE) { wav.append(contentsOf: $0) }
        var blockAlign = UInt16(2).littleEndian
        withUnsafeBytes(of: &blockAlign) { wav.append(contentsOf: $0) }
        var bitsPerSample = UInt16(16).littleEndian
        withUnsafeBytes(of: &bitsPerSample) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        var dataLE = dataSize.littleEndian
        withUnsafeBytes(of: &dataLE) { wav.append(contentsOf: $0) }
        wav.append(pcm16Data)

        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let written = wav.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < wav.count {
                let n = Darwin.write(fd, base.advanced(by: offset), wav.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        if !written {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }

    public func send(
        _ request: ASRWorkerRequest,
        timeoutSeconds: Double? = nil,
        skipIfBusy: Bool = false,
        completion: @escaping (ASRWorkerResponse) -> Void
    ) {
        var orphaned: [(String, PendingRequest)] = []
        stateLock.lock()
        if skipIfBusy && !pendingCallbacks.isEmpty {
            stateLock.unlock()
            return
        }
        let startResult = ensureStartedLocked(failingOrphanedCallbacks: &orphaned)
        guard let (handle, activeGen) = startResult else {
            stateLock.unlock()
            for (oid, entry) in orphaned {
                entry.timer.cancel()
                callbackQueue.async {
                    entry.completion(ASRWorkerResponse(v: 1, id: oid, ok: false, text: nil, error: "worker-restarted", message: "ASR worker restarted", latencyMs: nil, modelLoaded: false))
                }
            }
            callbackQueue.async {
                completion(ASRWorkerResponse(v: 1, id: request.id, ok: false, text: nil, error: "worker-unavailable", message: "ASR worker runtime not found", latencyMs: nil, modelLoaded: false))
            }
            return
        }

        let effectiveTimeout = timeoutSeconds ?? requestTimeoutSeconds
        let timer = DispatchSource.makeTimerSource(queue: readQueue)
        timer.schedule(deadline: .now() + effectiveTimeout)
        timer.setEventHandler { [weak self] in
            self?.handleTimeout(requestID: request.id, generation: activeGen)
        }

        idleTicket &+= 1
        pendingCallbacks[request.id] = PendingRequest(
            timer: timer,
            isWarmup: request.cmd == "warmup",
            completion: completion
        )
        stateLock.unlock()

        for (oid, entry) in orphaned {
            entry.timer.cancel()
            callbackQueue.async {
                entry.completion(ASRWorkerResponse(v: 1, id: oid, ok: false, text: nil, error: "worker-restarted", message: "ASR worker restarted", latencyMs: nil, modelLoaded: false))
            }
        }
        timer.resume()

        writeQueue.async { [weak self] in
            guard let self else { return }
            guard let encoded = try? JSONEncoder().encode(request) else { return }
            var data = encoded
            data.append(0x0A)
            let ok = Self.writeNonBlocking(fd: handle.fileDescriptor, data: data)
            if !ok {
                self.stateLock.lock()
                let failed = (self.workerGeneration == activeGen) ? self.pendingCallbacks.removeValue(forKey: request.id) : nil
                self.stateLock.unlock()
                if let failed {
                    failed.timer.cancel()
                    self.callbackQueue.async {
                        failed.completion(ASRWorkerResponse(v: 1, id: request.id, ok: false, text: nil, error: "write-failed", message: "ASR pipe stalled or closed", latencyMs: nil, modelLoaded: false))
                    }
                }
                // Reset only the stalled/partially written worker generation
                self.stopIfGeneration(activeGen)
            }
        }
    }

    private func handleTimeout(requestID: String, generation: UInt64) {
        stateLock.lock()
        guard workerGeneration == generation, let expired = pendingCallbacks.removeValue(forKey: requestID) else {
            stateLock.unlock()
            return
        }
        if expired.isWarmup { scheduleIdleExitLocked(generation: generation) }
        stateLock.unlock()
        expired.timer.cancel()
        callbackQueue.async {
            expired.completion(ASRWorkerResponse(v: 1, id: requestID, ok: false, text: nil, error: "timeout", message: "ASR request timed out", latencyMs: nil, modelLoaded: nil))
        }
        // Advisory warmup timeouts must never stop the worker generation (avoids racing with concurrently admitted transcriptions).
        if expired.isWarmup {
            return
        }
        // Recover only if still on the timed-out worker generation
        stopIfGeneration(generation)
    }

    private static func writeNonBlocking(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            var retries = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n > 0 {
                    sent += n
                    retries = 0
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    retries += 1
                    if retries > 50 { return false }
                    usleep(10_000)
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func handleStdoutChunk(_ data: Data, generation: UInt64) {
        stateLock.lock()
        guard workerGeneration == generation else {
            stateLock.unlock()
            return
        }
        if data.isEmpty {
            stateLock.unlock()
            failAllPending(generation: generation, error: "worker-eof", message: "ASR worker closed stdout")
            return
        }
        readBuffer.append(data)
        var completed: [(ASRWorkerResponse, PendingRequest)] = []
        while let nl = readBuffer.firstIndex(of: 0x0A) {
            let lineData = readBuffer.subdata(in: 0..<nl)
            readBuffer.removeSubrange(0...nl)
            guard !lineData.isEmpty,
                  let resp = try? JSONDecoder().decode(ASRWorkerResponse.self, from: lineData),
                  let id = resp.id,
                  let entry = pendingCallbacks.removeValue(forKey: id) else {
                continue
            }
            completed.append((resp, entry))
        }
        if !completed.isEmpty { scheduleIdleExitLocked(generation: generation) }
        stateLock.unlock()

        for (resp, entry) in completed {
            entry.timer.cancel()
            callbackQueue.async {
                entry.completion(resp)
            }
        }
    }

    private func scheduleIdleExitLocked(generation: UInt64) {
        guard idleUnloadSeconds > 0, pendingCallbacks.isEmpty else { return }
        let ticket = idleTicket
        readQueue.asyncAfter(deadline: .now() + idleUnloadSeconds) { [weak self] in
            self?.stopIfGeneration(generation, ifStillIdle: ticket)
        }
    }

    private func failAllPending(generation: UInt64, error: String, message: String) {
        stateLock.lock()
        guard workerGeneration == generation else {
            stateLock.unlock()
            return
        }
        let items = pendingCallbacks
        pendingCallbacks.removeAll()
        if let pipe = process?.standardOutput as? Pipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        process = nil
        stdinHandle = nil
        stateLock.unlock()

        for (id, entry) in items {
            entry.timer.cancel()
            callbackQueue.async {
                entry.completion(ASRWorkerResponse(v: 1, id: id, ok: false, text: nil, error: error, message: message, latencyMs: nil, modelLoaded: false))
            }
        }
    }
}
