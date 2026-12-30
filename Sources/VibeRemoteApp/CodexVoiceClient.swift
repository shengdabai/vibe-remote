import Darwin
import Foundation

/// Direct asynchronous client for bundled `worker/codex_voice.py`,
/// routing natural voice queries/actions straight into the local configured Codex CLI.
public final class CodexVoiceClient {
    private let queue = DispatchQueue(label: "com.viberemote.codexvoice", qos: .userInitiated)
    private let polishQueue = DispatchQueue(label: "com.viberemote.codexpolish", qos: .userInitiated)
    private let stateLock = NSLock()
    private let timeoutSeconds: TimeInterval = 120.0
    private let maxOutputBytes: Int = 512 * 1024
    private var askGeneration: UInt64 = 0
    private var hasPendingAsk = false
    private var activeProcess: Process?
    private var activeSayProcess: Process?
    private var polishGeneration: UInt64 = 0
    private var hasPendingPolish = false
    private var activePolishProcess: Process?
    private var activeLogGeneration: UInt64?
    private var speechLogGeneration: UInt64?
    private var cancelledLogGenerationFloor: UInt64 = 0
    private let scriptPathOverride: String?

    public convenience init() {
        self.init(scriptPathOverride: nil)
    }

    init(scriptPathOverride: String?) {
        self.scriptPathOverride = scriptPathOverride
    }

    public func resolveScriptPath() -> String? {
        if let scriptPathOverride {
            return FileManager.default.fileExists(atPath: scriptPathOverride) ? scriptPathOverride : nil
        }
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("worker/codex_voice.py").path
            if FileManager.default.isExecutableFile(atPath: bundled) || FileManager.default.fileExists(atPath: bundled) {
                return bundled
            }
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/worker/codex_voice.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        return nil
    }

    private static func workerPATH(environment: [String: String], home: String) -> String {
        let inherited = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + inherited
    }

    static func resolveCodexBinaryPath(
        environment: [String: String], home: String, isExecutable: ((String) -> Bool)? = nil
    ) -> String? {
        let executable = isExecutable ?? { path in
            let fm = FileManager.default
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
                && fm.isExecutableFile(atPath: path)
        }
        if let explicit = environment["VIBE_REMOTE_CODEX_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            let expanded = explicit == "~" ? home : (explicit.hasPrefix("~/") ? home + String(explicit.dropFirst()) : explicit)
            if executable(expanded) { return expanded }
        }
        let fixed = ["\(home)/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex", "/usr/bin/codex"]
        let inherited = workerPATH(environment: environment, home: home).components(separatedBy: ":").map {
            ($0.isEmpty ? "." : $0) + "/codex"
        }
        return (fixed + inherited).first(where: executable)
    }

    public func resolveCodexBinaryPath() -> String? {
        Self.resolveCodexBinaryPath(environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory())
    }

    public var isAvailable: Bool {
        resolveCodexBinaryPath() != nil && resolveScriptPath() != nil
    }

    public var hasActiveWork: Bool {
        stateLock.withLock { hasPendingAsk || hasPendingPolish || activeSayProcess?.isRunning == true }
    }

    public func cancelPendingPolish() {
        let proc: Process? = stateLock.withLock {
            polishGeneration &+= 1
            hasPendingPolish = false
            let p = activePolishProcess
            activePolishProcess = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    public func cancelPendingAsks() {
        cancelPendingPolish()
        let (proc, sayProc) = stateLock.withLock { () -> (Process?, Process?) in
            askGeneration &+= 1
            hasPendingAsk = false
            activeLogGeneration = nil
            speechLogGeneration = nil
            let p = activeProcess
            let s = activeSayProcess
            activeProcess = nil
            activeSayProcess = nil
            return (p, s)
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let sayProc, sayProc.isRunning {
            sayProc.terminate()
        }
    }

    /// Cancels only log-originated Codex asks and TTS playback at or below `maxGeneration`, preserving independent ATVV asks.
    public func cancelLogWork(through maxGeneration: UInt64) {
        let (proc, sayProc) = stateLock.withLock { () -> (Process?, Process?) in
            cancelledLogGenerationFloor = max(cancelledLogGenerationFloor, maxGeneration)
            var p: Process?
            var s: Process?
            if let origin = activeLogGeneration, origin <= cancelledLogGenerationFloor {
                askGeneration &+= 1
                hasPendingAsk = false
                activeLogGeneration = nil
                p = activeProcess
                activeProcess = nil
            }
            if let origin = speechLogGeneration, origin <= cancelledLogGenerationFloor {
                s = activeSayProcess
                activeSayProcess = nil
                speechLogGeneration = nil
            }
            return (p, s)
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let sayProc, sayProc.isRunning {
            sayProc.terminate()
        }
    }

    public func ask(
        text: String,
        audible: Bool,
        logGeneration: UInt64? = nil,
        launchGate: (@Sendable (@escaping () -> Bool) -> Bool)? = nil,
        completion: @escaping @Sendable (Bool, String) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count < 3000 else {
            DispatchQueue.main.async { completion(false, "指令为空或过长") }
            return
        }
        let capturedGen: UInt64? = stateLock.withLock {
            if let logGeneration, logGeneration <= cancelledLogGenerationFloor {
                return nil
            }
            askGeneration &+= 1
            hasPendingAsk = true
            activeLogGeneration = logGeneration
            if let oldSay = activeSayProcess, oldSay.isRunning {
                oldSay.terminate()
                activeSayProcess = nil
            }
            return askGeneration
        }
        guard let capturedGen else {
            DispatchQueue.main.async { completion(false, "语音请求已取消") }
            return
        }
        runWorker(args: ["ask", trimmed], capturedGen: capturedGen, logGeneration: logGeneration, launchGate: launchGate) { [weak self] data in
            guard let self else { return }
            guard self.stateLock.withLock({
                self.askGeneration == capturedGen
                    && (logGeneration == nil || logGeneration! > self.cancelledLogGenerationFloor)
            }) else { return }
            defer {
                self.stateLock.withLock {
                    if self.askGeneration == capturedGen {
                        self.hasPendingAsk = false
                        self.activeLogGeneration = nil
                    }
                }
            }
            guard let data else {
                completion(false, "Codex 服务未响应或执行超时")
                return
            }
            let ok = (data["ok"] as? Bool) ?? false
            let speech = (data["speech"] as? String) ?? ""
            if ok && audible && !speech.isEmpty {
                self.speakSummaryIfEnabled(speech, capturedGen: capturedGen, logGeneration: logGeneration, launchGate: launchGate)
            }
            completion(ok, speech)
        }
    }

    public func resetConversation(completion: @escaping @Sendable (Bool, String) -> Void) {
        let capturedGen = stateLock.withLock { askGeneration }
        runWorker(args: ["reset"], capturedGen: capturedGen) { data in
            let ok = (data?["ok"] as? Bool) ?? false
            let speech = (data?["speech"] as? String) ?? (ok ? "已清空 Codex 语音对话上下文" : "清空失败")
            completion(ok, speech)
        }
    }

    public func polishDictation(
        text: String,
        timeoutSeconds: TimeInterval = 20.0,
        completion: @escaping @Sendable (Bool, String) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count < 65536 else {
            DispatchQueue.main.async { completion(false, trimmed) }
            return
        }
        let capturedGen: UInt64 = stateLock.withLock {
            polishGeneration &+= 1
            hasPendingPolish = true
            if let old = activePolishProcess, old.isRunning {
                old.terminate()
                activePolishProcess = nil
            }
            return polishGeneration
        }
        let effectiveTimeout = max(5.0, min(60.0, timeoutSeconds))
        polishQueue.async { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({ self.polishGeneration == capturedGen }) else { return }
            guard let scriptPath = self.resolveScriptPath() else {
                self.stateLock.withLock {
                    if self.polishGeneration == capturedGen { self.hasPendingPolish = false }
                }
                DispatchQueue.main.async { completion(false, trimmed) }
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [scriptPath, "polish", "--text-stdin", "--timeout", String(format: "%.1f", effectiveTimeout)]
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PATH"] = Self.workerPATH(environment: env, home: home)
            env["PYTHONUNBUFFERED"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            process.environment = env

            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.standardInput = inPipe
            process.standardOutput = outPipe
            process.standardError = errPipe

            let doneSema = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in doneSema.signal() }

            do {
                let started = try self.stateLock.withLock { () throws -> Bool in
                    guard self.polishGeneration == capturedGen else { return false }
                    try process.run()
                    self.activePolishProcess = process
                    return true
                }
                guard started else {
                    try? inPipe.fileHandleForWriting.close()
                    self.stateLock.withLock {
                        if self.polishGeneration == capturedGen { self.hasPendingPolish = false }
                    }
                    return
                }
            } catch {
                try? inPipe.fileHandleForWriting.close()
                self.stateLock.withLock {
                    if self.polishGeneration == capturedGen { self.hasPendingPolish = false }
                }
                DispatchQueue.main.async { completion(false, trimmed) }
                return
            }

            if let inputData = trimmed.data(using: .utf8) {
                try? inPipe.fileHandleForWriting.write(contentsOf: inputData)
            }
            try? inPipe.fileHandleForWriting.close()

            let pipeGroup = DispatchGroup()
            let outputLock = NSLock()
            var stdoutData = Data()
            let cap = self.maxOutputBytes
            pipeGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let handle = outPipe.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    outputLock.withLock {
                        if stdoutData.count < cap {
                            stdoutData.append(chunk.prefix(cap - stdoutData.count))
                        }
                    }
                }
                pipeGroup.leave()
            }
            pipeGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let handle = errPipe.fileHandleForReading
                while !handle.availableData.isEmpty {}
                pipeGroup.leave()
            }

            if doneSema.wait(timeout: .now() + effectiveTimeout + 2.0) == .timedOut {
                process.terminate()
                _ = doneSema.wait(timeout: .now() + 1.0)
                _ = pipeGroup.wait(timeout: .now() + 1.0)
                let stillCurrent = self.stateLock.withLock { () -> Bool in
                    if self.activePolishProcess === process {
                        self.activePolishProcess = nil
                    }
                    guard self.polishGeneration == capturedGen else { return false }
                    self.hasPendingPolish = false
                    return true
                }
                if stillCurrent {
                    DispatchQueue.main.async { completion(false, trimmed) }
                }
                return
            }

            _ = pipeGroup.wait(timeout: .now() + 2.0)
            let stillCurrent = self.stateLock.withLock { () -> Bool in
                if self.activePolishProcess === process {
                    self.activePolishProcess = nil
                }
                guard self.polishGeneration == capturedGen else { return false }
                self.hasPendingPolish = false
                return true
            }
            guard stillCurrent else { return }

            let data = outputLock.withLock { stdoutData }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let ok = (obj?["ok"] as? Bool) ?? false
            let polishedText = (obj?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DispatchQueue.main.async {
                completion(ok && !polishedText.isEmpty, (ok && !polishedText.isEmpty) ? polishedText : trimmed)
            }
        }
    }

    static let speechArguments = ["-v", "Tingting", "-r", "190"]

    static func spokenLine(_ text: String) -> String {
        let clean = text.replacingOccurrences(of: "[", with: " ").replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "\0", with: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(clean.prefix(160).unicodeScalars.prefix(480))
    }

    /// Called only after checking the originating voice session, never for dictation or approval prompts.
    func speakFeedback(_ speech: String, logGeneration: UInt64? = nil,
                       launchGate: (@Sendable (@escaping () -> Bool) -> Bool)? = nil) {
        let gen = stateLock.withLock { askGeneration }
        speakSummaryIfEnabled(speech, capturedGen: gen, logGeneration: logGeneration, launchGate: launchGate)
    }

    private func speakSummaryIfEnabled(
        _ speech: String, capturedGen: UInt64, logGeneration: UInt64?,
        launchGate: (@Sendable (@escaping () -> Bool) -> Bool)?, fallback: Bool = false
    ) {
        guard ProcessInfo.processInfo.environment["VIBE_REMOTE_CODEX_TTS"] != "0" else { return }
        let line = Self.spokenLine(speech)
        guard !line.isEmpty else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        proc.arguments = fallback ? ["-v", "Meijia", "-r", "190"] : Self.speechArguments
        let pipe = Pipe()
        proc.standardInput = pipe
        proc.standardError = FileHandle.nullDevice
        // Fill the small pipe before launch so a late cancellation cannot race a write to a dead reader.
        do {
            try pipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
            try pipe.fileHandleForWriting.close()
        } catch {
            NSLog("voice feedback: input unavailable")
            return
        }
        proc.terminationHandler = { [weak self] finished in
            guard let self else { return }
            let current = self.stateLock.withLock { () -> Bool in
                guard self.activeSayProcess === finished else { return false }
                self.activeSayProcess = nil
                self.speechLogGeneration = nil
                return self.askGeneration == capturedGen
            }
            guard current else { return }
            NSLog("voice feedback exit=%d fallback=%d", finished.terminationStatus, fallback ? 1 : 0)
            if !fallback && finished.terminationReason == .exit && finished.terminationStatus != 0 {
                self.speakSummaryIfEnabled(line, capturedGen: capturedGen, logGeneration: logGeneration,
                                           launchGate: launchGate, fallback: true)
            }
        }
        stateLock.withLock {
            guard askGeneration == capturedGen,
                  logGeneration == nil || logGeneration! > cancelledLogGenerationFloor else { return }
            if fallback && activeSayProcess != nil { return }
            if let prev = activeSayProcess, prev.isRunning { prev.terminate() }
            speechLogGeneration = logGeneration
            let launch = { () -> Bool in
                do {
                    try proc.run()
                    return true
                } catch {
                    NSLog("voice feedback: cannot start say")
                    return false
                }
            }
            let launched = launchGate?(launch) ?? launch()
            activeSayProcess = launched ? proc : nil
        }
    }

    private func runWorker(
        args: [String],
        capturedGen: UInt64,
        logGeneration: UInt64? = nil,
        launchGate: (@Sendable (@escaping () -> Bool) -> Bool)? = nil,
        completion: @escaping @Sendable ([String: Any]?) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({
                self.askGeneration == capturedGen
                    && (logGeneration == nil || logGeneration! > self.cancelledLogGenerationFloor)
            }) else { return }
            guard let scriptPath = self.resolveScriptPath() else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [scriptPath] + args
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PATH"] = Self.workerPATH(environment: env, home: home)
            env["PYTHONUNBUFFERED"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let doneSema = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in doneSema.signal() }

            do {
                let started = try self.stateLock.withLock { () throws -> Bool in
                    guard self.askGeneration == capturedGen,
                          logGeneration == nil || logGeneration! > self.cancelledLogGenerationFloor else { return false }
                    if let launchGate {
                        var launchErr: Error?
                        let ok = launchGate {
                            do {
                                try process.run()
                                return true
                            } catch {
                                launchErr = error
                                return false
                            }
                        }
                        if let launchErr { throw launchErr }
                        guard ok else { return false }
                    } else {
                        try process.run()
                    }
                    self.activeProcess = process
                    return true
                }
                guard started else {
                    self.stateLock.withLock {
                        if self.askGeneration == capturedGen { self.hasPendingAsk = false }
                    }
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
            } catch {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let pipeGroup = DispatchGroup()
            let outputLock = NSLock()
            var stdoutData = Data()
            let cap = self.maxOutputBytes
            pipeGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let handle = outPipe.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    outputLock.withLock {
                        if stdoutData.count < cap {
                            let remaining = cap - stdoutData.count
                            stdoutData.append(chunk.prefix(remaining))
                        }
                    }
                }
                pipeGroup.leave()
            }
            pipeGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let handle = errPipe.fileHandleForReading
                while !handle.availableData.isEmpty {}
                pipeGroup.leave()
            }

            if doneSema.wait(timeout: .now() + self.timeoutSeconds) == .timedOut {
                process.terminate()
                _ = doneSema.wait(timeout: .now() + 1.0)
                _ = pipeGroup.wait(timeout: .now() + 1.0)
                self.stateLock.withLock {
                    if self.activeProcess === process {
                        self.activeProcess = nil
                    }
                }
                DispatchQueue.main.async { completion(nil) }
                return
            }

            _ = pipeGroup.wait(timeout: .now() + 2.0)
            self.stateLock.withLock {
                if self.activeProcess === process {
                    self.activeProcess = nil
                }
            }
            guard self.stateLock.withLock({
                self.askGeneration == capturedGen
                    && (logGeneration == nil || logGeneration! > self.cancelledLogGenerationFloor)
            }) else { return }

            let data = outputLock.withLock { stdoutData }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            DispatchQueue.main.async {
                completion(obj)
            }
        }
    }
}
