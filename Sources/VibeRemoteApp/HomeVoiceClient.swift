import Darwin
import Foundation

final class HomeVoiceDelivery {
    private let lock = NSLock()
    private var sent = false

    var wasSent: Bool { lock.withLock { sent } }
    fileprivate func markSent() { lock.withLock { sent = true } }
}

final class HomeVoiceWriteGate {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var activeLogGeneration: UInt64?
    private var cancelledLogGenerationFloor: UInt64 = 0

    func snapshot() -> UInt64 {
        lock.withLock {
            activeLogGeneration = nil
            return generation
        }
    }

    func snapshotForLog(_ logGeneration: UInt64?) -> UInt64? {
        lock.withLock {
            if let logGeneration, logGeneration <= cancelledLogGenerationFloor {
                return nil
            }
            activeLogGeneration = logGeneration
            return generation
        }
    }

    func isCurrent(_ token: UInt64, logGeneration: UInt64? = nil) -> Bool {
        lock.withLock {
            generation == token && (logGeneration == nil || logGeneration! > cancelledLogGenerationFloor)
        }
    }

    func cancel() {
        lock.withLock {
            generation &+= 1
            activeLogGeneration = nil
        }
    }

    func cancelLogWork(through maxGeneration: UInt64) {
        lock.withLock {
            cancelledLogGenerationFloor = max(cancelledLogGenerationFloor, maxGeneration)
            if let active = activeLogGeneration, active <= cancelledLogGenerationFloor {
                generation &+= 1
                activeLogGeneration = nil
            }
        }
    }

    func send(
        _ token: UInt64, logGeneration: UInt64? = nil, remaining: Int, delivery: HomeVoiceDelivery?,
        write: () -> Int?
    ) -> Int? {
        lock.withLock {
            guard generation == token,
                  logGeneration == nil || logGeneration! > cancelledLogGenerationFloor else { return nil }
            guard let written = write() else { return nil }
            if written == remaining { delivery?.markSent() }
            return written
        }
    }
}

/// Client for a local Home Voice Assistant daemon (`~/.local/share/home-voice/run/assistant.sock`, overridable via `VIBE_REMOTE_HOME_VOICE_SOCK`).
/// Enforces owner-only directory/socket permissions and peer UID checks; orders control vs. ask lanes off main thread.
public final class HomeVoiceClient {
    public let socketPath: String
    private let controlQueue = DispatchQueue(label: "com.viberemote.homevoice.control", qos: .userInitiated)
    private let askQueue = DispatchQueue(label: "com.viberemote.homevoice.ask", qos: .userInitiated)
    private let stateLock = NSLock()
    private let askGate = HomeVoiceWriteGate()
    private var controlGeneration: UInt64 = 0

    public init(socketPath: String = HomeVoiceClient.defaultSocketPath()) {
        self.socketPath = socketPath
    }

    public static func defaultSocketPath() -> String {
        if let override = ProcessInfo.processInfo.environment["VIBE_REMOTE_HOME_VOICE_SOCK"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.local/share/home-voice/run/assistant.sock"
    }

    public func isSocketPresentAndOwned() -> Bool {
        verifySocketOwnership()
    }

    /// Increments generation immediately so queued or in-flight asks/toggles drop stale HUD mutations.
    public func cancelPendingAsks(voiceOnly: Bool = false) {
        askGate.cancel()
        if !voiceOnly { stateLock.withLock { controlGeneration &+= 1 } }
    }

    /// Cancels only log-originated local waiting/pending asks at or below `maxGeneration`, preserving independent ATVV asks.
    public func cancelLogWork(through maxGeneration: UInt64) {
        askGate.cancelLogWork(through: maxGeneration)
    }

    // Older servers ignore extra fields and still acknowledge stand_down.
    static var standDownRequest: [String: Any] {
        ["command": "stand_down", "suppress_only": true]
    }

    /// Synchronously performs bounded far-field wake suppression (`stand_down` ack <= 0.50s).
    /// Avoids calling `prewarm` on the daemon because leftover warm subprocesses can fail cleanup with PermissionError.
    @discardableResult
    public func handoffAndPrewarm(writeGate: (@Sendable (@escaping () -> Int) -> Int?)? = nil) -> Bool {
        guard let standResp = sendRequest(Self.standDownRequest, timeoutSeconds: 0.50, writeGate: writeGate),
              (standResp["ok"] as? Bool) == true else {
            return false
        }
        return true
    }

    /// Serializes far-field mic handoff (`stand_down` -> verified `ok`) before voice recording starts.
    public func prewarm(completion: ((Bool) -> Void)? = nil) {
        controlQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            guard let standResp = self.sendRequest(Self.standDownRequest, timeoutSeconds: 2.0),
                  (standResp["ok"] as? Bool) == true else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            DispatchQueue.main.async { completion?(true) }
        }
    }

    /// Suppresses far-field wake detection, independently of ongoing local requests.
    public func standDown(
        writeGate: (@Sendable (@escaping () -> Int) -> Int?)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        controlQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let resp = self.sendRequest(Self.standDownRequest, timeoutSeconds: 2.0, writeGate: writeGate)
            let ok = (resp?["ok"] as? Bool) ?? false
            DispatchQueue.main.async { completion?(ok) }
        }
    }

    static func feedback(for response: [String: Any]) -> (ok: Bool, speech: String, silent: Bool, checkPaused: Bool) {
        let ok = (response["ok"] as? Bool) == true
        var speech = (response["speech"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !ok && speech.isEmpty && (response["error_type"] as? String) == "PermissionError" {
            speech = "权限被拒绝"
        }
        let silenceActions = ["busy", "stand_down", "adjust_done"]
        let silent = ok && ((response["intentional_silence"] as? Bool) == true ||
                           silenceActions.contains(response["action"] as? String ?? "") || speech.isEmpty)
        let explicitError = ["error", "error_type"].contains { key in
            guard let value = response[key] as? String else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return (ok, speech, silent, !ok && speech.isEmpty && !explicitError)
    }

    func ask(
        text: String, audible: Bool, delivery: HomeVoiceDelivery? = nil,
        logGeneration: UInt64? = nil, writeGate: (@Sendable (@escaping () -> Int) -> Int?)? = nil,
        completion: ((Bool, String) -> Void)? = nil
    ) {
        askWithFeedback(text: text, audible: audible, delivery: delivery, logGeneration: logGeneration, writeGate: writeGate) {
            ok, speech, _ in completion?(ok, speech)
        }
    }

    func askWithFeedback(
        text: String,
        audible: Bool,
        delivery: HomeVoiceDelivery? = nil,
        logGeneration: UInt64? = nil,
        writeGate: (@Sendable (@escaping () -> Int) -> Int?)? = nil,
        completion: ((Bool, String, Bool) -> Void)? = nil
    ) {
        guard let capturedGen = askGate.snapshotForLog(logGeneration) else {
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count < 3000 else {
            DispatchQueue.main.async { completion?(false, "指令为空或过长", false) }
            return
        }
        askQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false, "服务不可用", false) }
                return
            }
            guard self.askGate.isCurrent(capturedGen, logGeneration: logGeneration) else {
                return
            }
            let payload: [String: Any] = [
                "command": "ask",
                "text": trimmed,
                "audible": audible,
                // A cancelled voice request closes this connection. Compatible servers
                // can stop pending local steps without affecting another caller.
                "cancel_on_disconnect": !audible,
                "channel": "local"
            ]
            // An ask never changes far-field microphone state and is never automatically retried.
            let resp = self.sendRequest(payload, timeoutSeconds: 60.0, voiceToken: capturedGen, logGeneration: logGeneration, delivery: delivery, writeGate: writeGate)
            guard self.askGate.isCurrent(capturedGen, logGeneration: logGeneration) else { return }

            let feedback = resp.map(Self.feedback(for:))
            let paused = feedback?.checkPaused == true &&
                self.pausedStatus(voiceToken: capturedGen) == true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.askGate.isCurrent(capturedGen, logGeneration: logGeneration) else { return }
                if let feedback {
                    let speech = paused
                        ? "远场麦克风保持暂停。若需使用家庭语音服务，请先手动恢复监听。"
                        : feedback.speech
                    completion?(feedback.ok, speech, feedback.silent)
                } else {
                    let reason = delivery?.wasSent == true
                        ? "指令已发送，执行状态未知，请先检查结果。"
                        : "未连接家庭语音助理，本次没有执行。"
                    completion?(false, reason, false)
                }
            }
        }
    }

    public func toggleFarFieldPause(
        writeGate: (@Sendable (@escaping () -> Int) -> Int?)? = nil,
        completion: @escaping (Bool, Bool) -> Void
    ) {
        let capturedGen = stateLock.withLock { controlGeneration }
        controlQueue.async { [weak self] in
            guard let self,
                  self.stateLock.withLock({ self.controlGeneration == capturedGen }),
                  let status = self.sendRequest(["command": "status"], timeoutSeconds: 2.0, writeGate: writeGate),
                  (status["ok"] as? Bool) == true,
                  let statusPaused = status["paused"] as? Bool,
                  self.stateLock.withLock({ self.controlGeneration == capturedGen }) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stateLock.withLock({ self.controlGeneration == capturedGen }) else { return }
                    completion(false, false)
                }
                return
            }
            let currentlyPaused = statusPaused
            let cmd = currentlyPaused ? "resume" : "pause"
            let res = self.sendRequest(["command": cmd], timeoutSeconds: 2.0, writeGate: writeGate)
            let nowPaused = self.confirmedPauseState(res) ?? currentlyPaused
            let confirmed = nowPaused != currentlyPaused
            guard self.stateLock.withLock({ self.controlGeneration == capturedGen }) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.controlGeneration == capturedGen }) else { return }
                completion(confirmed, nowPaused)
            }
        }
    }

    // MARK: - Private Owner-Only Unix Socket IPC

    private func verifySocketOwnership() -> Bool {
        let dirPath = (socketPath as NSString).deletingLastPathComponent
        var dirStat = stat()
        var sockStat = stat()
        guard lstat(dirPath, &dirStat) == 0,
              lstat(socketPath, &sockStat) == 0 else {
            return false
        }
        let uid = getuid()
        guard (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == uid,
              (dirStat.st_mode & 0o077) == 0 else {
            return false
        }
        guard (sockStat.st_mode & S_IFMT) == S_IFSOCK,
              sockStat.st_uid == uid,
              (sockStat.st_mode & 0o077) == 0 else {
            return false
        }
        return true
    }

    private func pausedStatus(voiceToken: UInt64? = nil) -> Bool? {
        guard let status = sendRequest(["command": "status"], timeoutSeconds: 1.5, voiceToken: voiceToken),
              (status["ok"] as? Bool) == true else { return nil }
        return status["paused"] as? Bool
    }

    // Called only by the manual Power path; older daemons may omit the state in the reply.
    private func confirmedPauseState(_ response: [String: Any]?) -> Bool? {
        guard (response?["ok"] as? Bool) == true else { return nil }
        return (response?["paused"] as? Bool) ?? pausedStatus()
    }

    private func waitSocketReady(fd: Int32, events: Int16, deadline: TimeInterval, voiceToken: UInt64?, logGeneration: UInt64? = nil) -> Bool {
        while true {
            if let voiceToken, !askGate.isCurrent(voiceToken, logGeneration: logGeneration) { return false }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            let pollLimit = voiceToken == nil ? Int(Int32.max) : 100
            let remMs = Int32(max(1, min(pollLimit, Int((remaining * 1000.0).rounded()))))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, remMs)
            if rc > 0 {
                if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                    return false
                }
                if events == Int16(POLLIN) {
                    return (pfd.revents & Int16(POLLIN | POLLHUP)) != 0
                }
                return (pfd.revents & events) != 0 && (pfd.revents & Int16(POLLHUP)) == 0
            }
            if rc == 0 && voiceToken != nil { continue }
            if rc < 0 && errno == EINTR { continue }
            return false
        }
    }

    private func sendRequest(
        _ obj: [String: Any], timeoutSeconds: TimeInterval,
        voiceToken: UInt64? = nil, logGeneration: UInt64? = nil, delivery: HomeVoiceDelivery? = nil,
        writeGate: (@Sendable (@escaping () -> Int) -> Int?)? = nil
    ) -> [String: Any]? {
        guard verifySocketOwnership() else { return nil }
        guard var body = try? JSONSerialization.data(withJSONObject: obj, options: []) else {
            return nil
        }
        body.append(0x0A)
        guard body.count <= 4096 else { return nil }

        let deadline = ProcessInfo.processInfo.systemUptime + max(0.05, timeoutSeconds)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let existingFlags = fcntl(fd, F_GETFL, 0)
        guard existingFlags >= 0, fcntl(fd, F_SETFL, existingFlags | O_NONBLOCK) == 0 else {
            return nil
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < maxLen else { return nil }
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            socketPath.withCString { cstr in strncpy(ptr, cstr, maxLen - 1) }
        }
        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectRC != 0 {
            guard errno == EINPROGRESS || errno == EALREADY else { return nil }
            guard waitSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline, voiceToken: voiceToken, logGeneration: logGeneration) else { return nil }
            var soErr: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen) == 0, soErr == 0 else {
                return nil
            }
        }

        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0, euid == getuid() else {
            return nil
        }

        let sent = body.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            var total = 0
            while total < body.count {
                guard waitSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline, voiceToken: voiceToken, logGeneration: logGeneration) else { return -1 }
                let remaining = body.count - total
                var sendErrno: Int32 = 0
                let performSend: () -> Int = {
                    let rc = Darwin.send(fd, base.advanced(by: total), remaining, 0)
                    sendErrno = rc < 0 ? errno : 0
                    return rc
                }
                let written: Int?
                if let voiceToken {
                    // The socket is nonblocking. Never hold the cancellation lock while waiting for readiness.
                    written = askGate.send(voiceToken, logGeneration: logGeneration, remaining: remaining, delivery: delivery, write: {
                        if let writeGate {
                            return writeGate(performSend)
                        }
                        return performSend()
                    })
                } else if let writeGate {
                    written = writeGate(performSend)
                } else {
                    written = performSend()
                }
                guard let n = written else { return -1 }
                if n > 0 {
                    total += n
                } else if n < 0 && (sendErrno == EAGAIN || sendErrno == EWOULDBLOCK || sendErrno == EINTR) {
                    continue
                } else {
                    return -1
                }
            }
            return total
        }
        guard sent == body.count else { return nil }

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while respData.count < 131_072 {
            guard waitSocketReady(fd: fd, events: Int16(POLLIN), deadline: deadline, voiceToken: voiceToken, logGeneration: logGeneration) else { return nil }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                respData.append(buf, count: n)
                if buf[0..<n].contains(0x0A) { break }
            } else if n == 0 {
                break
            } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        guard !respData.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: respData, options: [])) as? [String: Any]
    }
}
