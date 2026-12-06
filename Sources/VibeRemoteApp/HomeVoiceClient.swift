import Darwin
import Foundation

/// Client for a local Home Voice Assistant daemon (`~/.local/share/home-voice/run/assistant.sock`, overridable via `VIBE_REMOTE_HOME_VOICE_SOCK`).
/// Enforces owner-only directory/socket permissions and peer UID checks; orders control vs. ask lanes off main thread.
public final class HomeVoiceClient {
    public let socketPath: String
    private let controlQueue = DispatchQueue(label: "com.viberemote.homevoice.control", qos: .userInitiated)
    private let askQueue = DispatchQueue(label: "com.viberemote.homevoice.ask", qos: .userInitiated)
    private let stateLock = NSLock()
    private var musicPausedToggle = false
    private var askGeneration: UInt64 = 0
    private var farFieldToggleSeq: UInt64 = 0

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
    public func cancelPendingAsks() {
        stateLock.withLock {
            askGeneration &+= 1
        }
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

    /// Runs immediately on the control lane without waiting behind long-running `ask` calls, cancelling queued asks.
    public func standDown(completion: ((Bool) -> Void)? = nil) {
        stateLock.withLock {
            askGeneration &+= 1
        }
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

    public func ask(text: String, audible: Bool, completion: ((Bool, String) -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count < 3000 else {
            DispatchQueue.main.async { completion?(false, "指令为空或过长") }
            return
        }
        let capturedGen = stateLock.withLock { askGeneration }
        askQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false, "服务不可用") }
                return
            }
            guard self.stateLock.withLock({ self.askGeneration }) == capturedGen else {
                return
            }
            let payload: [String: Any] = [
                "command": "ask",
                "text": trimmed,
                "audible": audible,
                "channel": "local"
            ]
            var resp = self.sendRequest(payload, timeoutSeconds: 60.0)
            if let firstResp = resp,
               (firstResp["ok"] as? Bool) != true,
               self.stateLock.withLock({ self.askGeneration }) == capturedGen,
               let status = self.sendRequest(["command": "status"], timeoutSeconds: 1.5),
               (status["ok"] as? Bool) == true,
               (status["paused"] as? Bool) == true,
               (status["working"] as? Bool) == false {
                let toggleSeqBefore = self.stateLock.withLock { self.farFieldToggleSeq }
                if self.stateLock.withLock({ self.askGeneration }) == capturedGen,
                   let resumeResp = self.sendRequest(["command": "resume"], timeoutSeconds: 2.0),
                   (resumeResp["ok"] as? Bool) == true {
                    defer {
                        if self.stateLock.withLock({ self.farFieldToggleSeq == toggleSeqBefore }) {
                            _ = self.sendRequest(["command": "pause"], timeoutSeconds: 2.0)
                        }
                    }
                    if self.stateLock.withLock({ self.askGeneration }) == capturedGen {
                        resp = self.sendRequest(payload, timeoutSeconds: 60.0)
                    }
                }
            }
            if let currentResp = resp,
               (currentResp["ok"] as? Bool) != true,
               ((currentResp["error_type"] as? String) == "PermissionError" ||
                ((currentResp["speech"] as? String)?.contains("这次请求没有完成") == true)),
               self.stateLock.withLock({ self.askGeneration }) == capturedGen {
                resp = self.sendRequest(payload, timeoutSeconds: 60.0)
            }
            guard self.stateLock.withLock({ self.askGeneration }) == capturedGen else {
                return
            }
            let ok = (resp?["ok"] as? Bool) ?? false
            let speech = (resp?["speech"] as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.askGeneration }) == capturedGen else {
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
        let capturedGen = stateLock.withLock { askGeneration }
        controlQueue.async { [weak self] in
            guard let self,
                  self.stateLock.withLock({ self.askGeneration }) == capturedGen,
                  let status = self.sendRequest(["command": "status"], timeoutSeconds: 2.0),
                  (status["ok"] as? Bool) == true,
                  self.stateLock.withLock({ self.askGeneration }) == capturedGen else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stateLock.withLock({ self.askGeneration }) == capturedGen else { return }
                    completion(false, false)
                }
                return
            }
            let currentlyPaused = (status["paused"] as? Bool) ?? false
            let cmd = currentlyPaused ? "resume" : "pause"
            self.stateLock.withLock {
                self.farFieldToggleSeq &+= 1
            }
            let res = self.sendRequest(["command": cmd], timeoutSeconds: 2.0)
            guard self.stateLock.withLock({ self.askGeneration }) == capturedGen else { return }
            let ok = (res?["ok"] as? Bool) ?? false
            let nowPaused = (res?["paused"] as? Bool) ?? !currentlyPaused
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.askGeneration }) == capturedGen else { return }
                completion(ok, nowPaused)
            }
        }
    }

    public func smartMuteOrPause(completion: @escaping (String) -> Void) {
        let capturedGen = stateLock.withLock { askGeneration }
        controlQueue.async { [weak self] in
            guard let self, self.stateLock.withLock({ self.askGeneration }) == capturedGen else { return }
            if let status = self.sendRequest(["command": "status"], timeoutSeconds: 2.0) {
                guard self.stateLock.withLock({ self.askGeneration }) == capturedGen else { return }
                let working = (status["working"] as? Bool) ?? false
                let state = (status["state"] as? String) ?? "idle"
                if working || (state != "idle" && state != "paused") {
                    let postGen: UInt64? = self.stateLock.withLock {
                        guard self.askGeneration == capturedGen else { return nil }
                        self.askGeneration &+= 1
                        return self.askGeneration
                    }
                    guard let postGen else { return }
                    let sd = self.sendRequest(["command": "stand_down"], timeoutSeconds: 2.0)
                    guard self.stateLock.withLock({ self.askGeneration }) == postGen else { return }
                    let ok = (sd?["ok"] as? Bool) ?? false
                    let msg: String
                    if working {
                        msg = ok ? "🤫 家庭助理处理中（已抑制新唤醒）" : "⚠️ 家庭助理无响应"
                    } else {
                        msg = ok ? "🤫 已发送远场抑制" : "⚠️ 远场抑制失败"
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.stateLock.withLock({ self.askGeneration }) == postGen else { return }
                        completion(msg)
                    }
                    return
                }
            }
            guard self.stateLock.withLock({ self.askGeneration }) == capturedGen else { return }
            let nextPaused: Bool = self.stateLock.withLock {
                self.musicPausedToggle.toggle()
                return self.musicPausedToggle
            }
            let cmd = nextPaused ? "暂停播放" : "继续播放"
            let label = nextPaused ? "⏸ 已暂停播放" : "▶ 已继续播放"
            self.ask(text: cmd, audible: false) { ok, speech in
                if ok {
                    completion(label)
                } else {
                    completion(speech.isEmpty ? "⚠️ 播放控制失败" : "⚠️ \(speech)")
                }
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

    private func waitSocketReady(fd: Int32, events: Int16, deadline: TimeInterval) -> Bool {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            let remMs = Int32(max(1, min(Int(Int32.max), Int((remaining * 1000.0).rounded()))))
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
            if rc < 0 && errno == EINTR {
                continue
            }
            return false
        }
    }

    private func sendRequest(_ obj: [String: Any], timeoutSeconds: TimeInterval) -> [String: Any]? {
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
            guard waitSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline) else { return nil }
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
                guard waitSocketReady(fd: fd, events: Int16(POLLOUT), deadline: deadline) else { return -1 }
                let n = Darwin.send(fd, base.advanced(by: total), body.count - total, 0)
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

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while respData.count < 131_072 {
            guard waitSocketReady(fd: fd, events: Int16(POLLIN), deadline: deadline) else { return nil }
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
