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

    func snapshot() -> UInt64 { lock.withLock { generation } }
    func isCurrent(_ token: UInt64) -> Bool { lock.withLock { generation == token } }
    func cancel() { lock.withLock { generation &+= 1 } }

    func send(
        _ token: UInt64, remaining: Int, delivery: HomeVoiceDelivery?,
        write: () -> Int
    ) -> Int? {
        lock.withLock {
            guard generation == token else { return nil }
            let written = write()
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
    // Accessed only on controlQueue. A temporary resume does not change the user's intended setting.
    private var temporaryResume = false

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

    /// Synchronously performs bounded far-field wake suppression (`stand_down` ack <= 0.50s).
    /// Avoids calling `prewarm` on the daemon because leftover warm subprocesses can fail cleanup with PermissionError.
    @discardableResult
    public func handoffAndPrewarm() -> Bool {
        guard let standResp = sendRequest(["command": "stand_down"], timeoutSeconds: 0.50),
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
            guard let standResp = self.sendRequest(["command": "stand_down"], timeoutSeconds: 2.0),
                  (standResp["ok"] as? Bool) == true else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            DispatchQueue.main.async { completion?(true) }
        }
    }

    /// Suppresses far-field wake detection, independently of ongoing local requests.
    public func standDown(completion: ((Bool) -> Void)? = nil) {
        controlQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let resp = self.sendRequest(["command": "stand_down"], timeoutSeconds: 2.0)
            let ok = (resp?["ok"] as? Bool) ?? false
            DispatchQueue.main.async { completion?(ok) }
        }
    }

    func ask(text: String, audible: Bool, delivery: HomeVoiceDelivery? = nil, completion: ((Bool, String) -> Void)? = nil) {
        let capturedGen = askGate.snapshot()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count < 3000 else {
            DispatchQueue.main.async { completion?(false, "指令为空或过长") }
            return
        }
        askQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false, "服务不可用") }
                return
            }
            guard self.askGate.isCurrent(capturedGen) else {
                return
            }
            let payload: [String: Any] = [
                "command": "ask",
                "text": trimmed,
                "audible": audible,
                "channel": "local"
            ]
            var resp = self.sendRequest(payload, timeoutSeconds: 60.0, voiceToken: capturedGen, delivery: delivery)
            if let firstResp = resp, (firstResp["ok"] as? Bool) != true {
                // Manual Power and temporary resume/restore share one control lane.
                let attempt: (resumed: Bool, acknowledged: Bool) = self.controlQueue.sync {
                    guard self.askGate.isCurrent(capturedGen),
                          let status = self.sendRequest(["command": "status"], timeoutSeconds: 1.5),
                          (status["ok"] as? Bool) == true,
                          (status["paused"] as? Bool) == true,
                          (status["working"] as? Bool) == false else { return (false, !self.temporaryResume) }
                    let resumeFrame = HomeVoiceDelivery()
                    let reply = self.sendRequest(
                        ["command": "resume"], timeoutSeconds: 2.0,
                        voiceToken: capturedGen, delivery: resumeFrame, finishReadingAfterWrite: true
                    )
                    // A complete write may change the daemon even if the ack is incomplete or lost.
                    if resumeFrame.wasSent { self.temporaryResume = true }
                    let acknowledged = !resumeFrame.wasSent || reply != nil
                    return (self.askGate.isCurrent(capturedGen) && self.confirmedPauseState(reply) == false, acknowledged)
                }
                if attempt.resumed && self.askGate.isCurrent(capturedGen) {
                    resp = self.sendRequest(payload, timeoutSeconds: 60.0, voiceToken: capturedGen, delivery: delivery)
                }
                let restored = self.controlQueue.sync {
                    guard self.temporaryResume else { return true }
                    let pause = self.sendRequest(["command": "pause"], timeoutSeconds: 2.0)
                    guard attempt.acknowledged,
                          self.confirmedPauseState(pause, allowStatusAfterFailure: true) == true else { return false }
                    self.temporaryResume = false
                    return true
                }
                if !restored {
                    resp = ["ok": false, "speech": "未能确认远场监听已恢复到原暂停状态"]
                }
            }
            if let currentResp = resp,
               (currentResp["ok"] as? Bool) != true,
               ((currentResp["error_type"] as? String) == "PermissionError" ||
                ((currentResp["speech"] as? String)?.contains("这次请求没有完成") == true)),
               self.askGate.isCurrent(capturedGen) {
                resp = self.sendRequest(payload, timeoutSeconds: 60.0, voiceToken: capturedGen, delivery: delivery)
            }
            guard self.askGate.isCurrent(capturedGen) else {
                return
            }
            let ok = (resp?["ok"] as? Bool) ?? false
            let speech = (resp?["speech"] as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self, self.askGate.isCurrent(capturedGen) else {
                    return
                }
                if resp == nil {
                    completion?(false, "家庭语音助理未运行或响应超时")
                } else {
                    completion?(ok, speech)
                }
            }
        }
    }

    public func toggleFarFieldPause(completion: @escaping (Bool, Bool) -> Void) {
        let capturedGen = stateLock.withLock { controlGeneration }
        controlQueue.async { [weak self] in
            guard let self,
                  self.stateLock.withLock({ self.controlGeneration == capturedGen }),
                  let status = self.sendRequest(["command": "status"], timeoutSeconds: 2.0),
                  (status["ok"] as? Bool) == true,
                  let statusPaused = status["paused"] as? Bool,
                  self.stateLock.withLock({ self.controlGeneration == capturedGen }) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stateLock.withLock({ self.controlGeneration == capturedGen }) else { return }
                    completion(false, false)
                }
                return
            }
            let currentlyPaused = self.temporaryResume || statusPaused
            let cmd = currentlyPaused ? "resume" : "pause"
            let res = self.sendRequest(["command": cmd], timeoutSeconds: 2.0)
            let nowPaused = self.confirmedPauseState(res) ?? currentlyPaused
            let confirmed = nowPaused != currentlyPaused
            if confirmed { self.temporaryResume = false }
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

    // Called by controlQueue. Older compatible daemons can acknowledge a change without a state field.
    private func confirmedPauseState(_ response: [String: Any]?, allowStatusAfterFailure: Bool = false) -> Bool? {
        if (response?["ok"] as? Bool) == true {
            if let state = response?["paused"] as? Bool { return state }
        } else if !allowStatusAfterFailure {
            return nil
        }
        guard let status = sendRequest(["command": "status"], timeoutSeconds: 1.5),
              (status["ok"] as? Bool) == true else { return nil }
        return status["paused"] as? Bool
    }

    private func waitSocketReady(fd: Int32, events: Int16, deadline: TimeInterval, voiceToken: UInt64?) -> Bool {
        while true {
            if let voiceToken, !askGate.isCurrent(voiceToken) { return false }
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
        voiceToken: UInt64? = nil, delivery: HomeVoiceDelivery? = nil,
        finishReadingAfterWrite: Bool = false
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
            guard waitSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline, voiceToken: voiceToken) else { return nil }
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
                guard waitSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline, voiceToken: voiceToken) else { return -1 }
                let remaining = body.count - total
                let n: Int
                if let voiceToken {
                    // The socket is nonblocking. Never hold the cancellation lock while waiting for readiness.
                    guard let written = askGate.send(voiceToken, remaining: remaining, delivery: delivery, write: {
                        Darwin.send(fd, base.advanced(by: total), remaining, 0)
                    }) else { return -1 }
                    n = written
                } else {
                    n = Darwin.send(fd, base.advanced(by: total), remaining, 0)
                }
                if n > 0 {
                    total += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    continue
                } else {
                    return -1
                }
            }
            return total
        }
        guard sent == body.count else { return nil }

        // A committed resume must settle before we send a compensating pause on another connection.
        let readToken = finishReadingAfterWrite ? nil : voiceToken
        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while respData.count < 131_072 {
            guard waitSocketReady(fd: fd, events: Int16(POLLIN), deadline: deadline, voiceToken: readToken) else { return nil }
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
