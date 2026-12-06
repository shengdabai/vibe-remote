import Foundation

/// Direct asynchronous client for bundled `worker/codex_voice.py`,
/// routing natural voice queries/actions straight into the local configured Codex CLI.
public final class CodexVoiceClient {
    private let queue = DispatchQueue(label: "com.viberemote.codexvoice", qos: .userInitiated)
    private let stateLock = NSLock()
    private let timeoutSeconds: TimeInterval = 120.0
    private var askGeneration: UInt64 = 0
    private var activeProcess: Process?
    private var activeSayProcess: Process?

    public init() {}

    public func resolveScriptPath() -> String? {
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

    public func resolveCodexBinaryPath() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["VIBE_REMOTE_CODEX_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           FileManager.default.isExecutableFile(atPath: explicit) {
            return explicit
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "/usr/bin/codex",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public var isAvailable: Bool {
        resolveCodexBinaryPath() != nil && resolveScriptPath() != nil
    }

    public func cancelPendingAsks() {
        let (proc, sayProc) = stateLock.withLock { () -> (Process?, Process?) in
            askGeneration &+= 1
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

    public func ask(text: String, audible: Bool, completion: @escaping @Sendable (Bool, String) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count < 3000 else {
            DispatchQueue.main.async { completion(false, "指令为空或过长") }
            return
        }
        let capturedGen = stateLock.withLock { () -> UInt64 in
            askGeneration &+= 1
            if let oldSay = activeSayProcess, oldSay.isRunning {
                oldSay.terminate()
                activeSayProcess = nil
            }
            return askGeneration
        }
        runWorker(args: ["ask", trimmed], capturedGen: capturedGen) { [weak self] data in
            guard let self else { return }
            guard self.stateLock.withLock({ self.askGeneration == capturedGen }) else { return }
            guard let data else {
                completion(false, "Codex 服务未响应或执行超时")
                return
            }
            let ok = (data["ok"] as? Bool) ?? false
            let speech = (data["speech"] as? String) ?? ""
            if ok && audible && !speech.isEmpty {
                self.speakSummaryIfEnabled(speech, capturedGen: capturedGen)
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

    private func speakSummaryIfEnabled(_ speech: String, capturedGen: UInt64) {
        let env = ProcessInfo.processInfo.environment
        guard env["VIBE_REMOTE_CODEX_TTS"] != "0" else { return }
        let sayBin = "/usr/bin/say"
        guard FileManager.default.isExecutableFile(atPath: sayBin) else { return }
        let singleLine = String(speech.replacingOccurrences(of: "\n", with: " ").prefix(160))
        guard !singleLine.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({ self.askGeneration == capturedGen }) else { return }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: sayBin)
            proc.arguments = [singleLine]
            self.stateLock.withLock {
                if let prev = self.activeSayProcess, prev.isRunning {
                    prev.terminate()
                }
                self.activeSayProcess = proc
            }
            proc.terminationHandler = { [weak self] doneProc in
                self?.stateLock.withLock {
                    if self?.activeSayProcess === doneProc {
                        self?.activeSayProcess = nil
                    }
                }
            }
            try? proc.run()
        }
    }

    private func runWorker(
        args: [String],
        capturedGen: UInt64,
        completion: @escaping @Sendable ([String: Any]?) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({ self.askGeneration == capturedGen }) else { return }
            guard let scriptPath = self.resolveScriptPath() else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [scriptPath] + args
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + existingPath
            env["PYTHONUNBUFFERED"] = "1"
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let doneSema = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in doneSema.signal() }

            self.stateLock.withLock {
                if let old = self.activeProcess, old.isRunning {
                    old.terminate()
                }
                self.activeProcess = process
            }

            do {
                try process.run()
            } catch {
                self.stateLock.withLock {
                    if self.activeProcess === process {
                        self.activeProcess = nil
                    }
                }
                DispatchQueue.main.async { completion(nil) }
                return
            }

            if doneSema.wait(timeout: .now() + self.timeoutSeconds) == .timedOut {
                process.terminate()
                _ = doneSema.wait(timeout: .now() + 1.0)
                self.stateLock.withLock {
                    if self.activeProcess === process {
                        self.activeProcess = nil
                    }
                }
                DispatchQueue.main.async { completion(nil) }
                return
            }

            self.stateLock.withLock {
                if self.activeProcess === process {
                    self.activeProcess = nil
                }
            }
            guard self.stateLock.withLock({ self.askGeneration == capturedGen }) else { return }

            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            DispatchQueue.main.async {
                completion(obj)
            }
        }
    }
}
