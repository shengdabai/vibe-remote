import Darwin
import Foundation
import VibeRemoteCore

public protocol ApprovalIPCServerDelegate: AnyObject {
    func ipcStatusSnapshot() -> [String: Any]
    func ipcDidReceiveReopenPing()
    func ipcShouldAcceptApprovalRequest(_ request: ApprovalRequest, hookMode: String, source: String) -> Bool
    func ipcDidReceiveApprovalRequest(_ request: ApprovalRequest)
    func ipcDidExpireOrDisconnect(requestID: String)
}

/// Owner-only Unix domain socket server (`~/.cache/vibe-remote/ipc.sock`, exclusive flock, dir 0700, sock 0600, peer UID check).
/// All socket descriptors, reads, EOF watching, deadlines, writes, and cleanup run strictly on `ioQueue`.
public final class ApprovalIPCServer {
    public weak var delegate: ApprovalIPCServerDelegate?
    public let socketPath: String

    private let ioQueue = DispatchQueue(label: "com.viberemote.ipc")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var lockFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var ownsSocket: Bool = false
    private var boundSocketDev: dev_t = 0
    private var boundSocketIno: ino_t = 0

    private final class ClientConn {
        let id: UInt64
        let fd: Int32
        var readSource: DispatchSourceRead?
        var timeoutTimer: DispatchSourceTimer?
        var buffer = Data()
        var requestID: String?
        var isStatusPending: Bool = false
        var fdOwnedByCancelHandler: Bool = false
        init(id: UInt64, fd: Int32) {
            self.id = id
            self.fd = fd
        }
    }

    private var nextConnID: UInt64 = 1
    private var pendingUnregistered: [UInt64: ClientConn] = [:]
    private var pendingStatusClients: [UInt64: ClientConn] = [:]
    private var activeClients: [String: ClientConn] = [:]

    private struct WireRequest: Decodable {
        let op: String?
        let request_id: String?
        let session_id: String?
        let tool_name: String?
        let summary: String?
        let risk: String?
        let timeout_seconds: Double?
        let hook_mode: String?
        let source: String?
        let workspace: String?
    }

    public init(socketPath: String = ApprovalIPCServer.defaultSocketPath()) {
        self.socketPath = socketPath
        self.ioQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    public static func defaultSocketPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.cache/vibe-remote/ipc.sock"
    }

    @discardableResult
    public func start() -> Bool {
        if DispatchQueue.getSpecific(key: queueKey) == 1 {
            return startLocked()
        }
        return ioQueue.sync { startLocked() }
    }

    private func startLocked() -> Bool {
        if acceptSource != nil {
            return true
        }
        let dir = (socketPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            return false
        }
        var dirStat = stat()
        guard lstat(dir, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == getuid(),
              chmod(dir, 0o700) == 0 else {
            return false
        }

        // Exclusive non-blocking flock prevents TOCTOU race between multiple launching instances.
        let lockPath = "\(dir)/ipc.lock"
        let lfd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lfd >= 0 else { return false }
        var lockStat = stat()
        guard fstat(lfd, &lockStat) == 0,
              (lockStat.st_mode & S_IFMT) == S_IFREG,
              lockStat.st_uid == getuid(),
              flock(lfd, LOCK_EX | LOCK_NB) == 0 else {
            close(lfd)
            return false
        }

        var existingStat = stat()
        if lstat(socketPath, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFSOCK,
                  existingStat.st_uid == getuid() else {
                close(lfd)
                return false
            }
            if isSocketAlive(socketPath) {
                close(lfd)
                return false
            }
            guard unlink(socketPath) == 0 else {
                close(lfd)
                return false
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            close(lfd)
            return false
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < maxLen else {
            close(fd)
            close(lfd)
            return false
        }
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            socketPath.withCString { cstr in
                strncpy(ptr, cstr, maxLen - 1)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            close(lfd)
            return false
        }
        guard chmod(socketPath, 0o600) == 0 else {
            close(fd)
            unlink(socketPath)
            close(lfd)
            return false
        }
        guard listen(fd, 8) == 0 else {
            close(fd)
            unlink(socketPath)
            close(lfd)
            return false
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)

        var st = stat()
        guard lstat(socketPath, &st) == 0 else {
            close(fd)
            unlink(socketPath)
            close(lfd)
            return false
        }
        boundSocketDev = st.st_dev
        boundSocketIno = st.st_ino
        lockFD = lfd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        src.setEventHandler { [weak self] in
            self?.acceptConnectionsLocked(listenFD: fd)
        }
        src.setCancelHandler {
            close(fd)
        }
        src.resume()
        acceptSource = src
        ownsSocket = true
        return true
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: queueKey) == 1 {
            stopLocked()
        } else {
            ioQueue.sync { stopLocked() }
        }
    }

    private func stopLocked() {
        acceptSource?.cancel()
        acceptSource = nil
        for conn in pendingUnregistered.values {
            closeClientLocked(conn, notifyDisconnect: false)
        }
        pendingUnregistered.removeAll()
        for conn in pendingStatusClients.values {
            closeClientLocked(conn, notifyDisconnect: false)
        }
        pendingStatusClients.removeAll()
        for conn in activeClients.values {
            closeClientLocked(conn, notifyDisconnect: false)
        }
        activeClients.removeAll()
        if ownsSocket {
            var st = stat()
            if lstat(socketPath, &st) == 0 && st.st_dev == boundSocketDev && st.st_ino == boundSocketIno {
                unlink(socketPath)
            }
            ownsSocket = false
        }
        if lockFD >= 0 {
            close(lockFD)
            lockFD = -1
        }
    }

    public func resolve(
        requestID: String,
        decision: ApprovalDecision,
        message: String? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        resolveRaw(requestID: requestID, decision: decision.rawValue, message: message, completion: completion)
    }

    public func resolveRaw(
        requestID: String,
        decision: String,
        message: String? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        ioQueue.async { [weak self] in
            guard let self, let conn = self.activeClients.removeValue(forKey: requestID) else {
                completion?(false)
                return
            }
            var sentOK = false
            if let data = try? ApprovalIPCFraming.encodeResponse(requestID: requestID, decision: decision, message: message) {
                sentOK = ApprovalIPCFraming.sendAll(fd: conn.fd, data: data)
            }
            self.closeClientLocked(conn, notifyDisconnect: false)
            completion?(sentOK)
        }
    }

    @discardableResult
    public static func sendControlPing(op: String, socketPath: String = ApprovalIPCServer.defaultSocketPath()) -> Bool {
        guard verifyOwnedSocketPath(socketPath) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketPath.utf8.count < maxLen else { return false }
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            socketPath.withCString { cstr in strncpy(ptr, cstr, maxLen - 1) }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return false }

        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0, euid == getuid() else {
            return false
        }

        let msg = Data("{\"v\":1,\"op\":\"\(op)\"}\n".utf8)
        let sent = msg.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress, msg.count, 0)
        }
        guard sent == msg.count else { return false }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while respData.count < 8192 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            respData.append(buf, count: n)
            if buf[0..<n].contains(0x0A) { break }
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: respData, options: [])) as? [String: Any],
              (obj["ok"] as? Bool) == true else {
            return false
        }
        return true
    }

    private static func verifyOwnedSocketPath(_ socketPath: String) -> Bool {
        let dir = (socketPath as NSString).deletingLastPathComponent
        var dirStat = stat()
        var sockStat = stat()
        guard lstat(dir, &dirStat) == 0,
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

    private func isSocketAlive(_ path: String) -> Bool {
        let probeFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else { return false }
        defer { close(probeFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else { return false }
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            path.withCString { cstr in strncpy(ptr, cstr, maxLen - 1) }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(probeFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return res == 0
    }

    private func acceptConnectionsLocked(listenFD: Int32) {
        while acceptSource != nil {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &len)
                }
            }
            if cfd < 0 { break }

            var noSigPipe: Int32 = 1
            _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(cfd, F_SETFL, O_NONBLOCK)

            var euid: uid_t = 0
            var egid: gid_t = 0
            guard getpeereid(cfd, &euid, &egid) == 0, euid == getuid() else {
                close(cfd)
                continue
            }

            let connID = nextConnID
            nextConnID &+= 1
            let conn = ClientConn(id: connID, fd: cfd)
            pendingUnregistered[connID] = conn

            let src = DispatchSource.makeReadSource(fileDescriptor: cfd, queue: ioQueue)
            src.setEventHandler { [weak self] in
                self?.handleReadableLocked(conn)
            }
            src.setCancelHandler {
                close(cfd)
            }
            conn.fdOwnedByCancelHandler = true
            conn.readSource = src

            // Initial handshake read timeout (2s) before request registration
            let handshakeTimer = DispatchSource.makeTimerSource(queue: ioQueue)
            handshakeTimer.schedule(deadline: .now() + 2.0)
            handshakeTimer.setEventHandler { [weak self] in
                guard let self, self.pendingUnregistered[connID] != nil else { return }
                self.pendingUnregistered.removeValue(forKey: connID)
                self.closeClientLocked(conn, notifyDisconnect: false)
            }
            conn.timeoutTimer = handshakeTimer
            src.resume()
            handshakeTimer.resume()
        }
    }

    private func handleReadableLocked(_ conn: ClientConn) {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(conn.fd, &buf, buf.count, 0)
        if n == 0 {
            if let reqID = conn.requestID {
                activeClients.removeValue(forKey: reqID)
                closeClientLocked(conn, notifyDisconnect: true)
            } else if conn.isStatusPending {
                pendingStatusClients.removeValue(forKey: conn.id)
                closeClientLocked(conn, notifyDisconnect: false)
            } else {
                pendingUnregistered.removeValue(forKey: conn.id)
                closeClientLocked(conn, notifyDisconnect: false)
            }
            return
        }
        if n < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if let reqID = conn.requestID {
                activeClients.removeValue(forKey: reqID)
                closeClientLocked(conn, notifyDisconnect: true)
            } else if conn.isStatusPending {
                pendingStatusClients.removeValue(forKey: conn.id)
                closeClientLocked(conn, notifyDisconnect: false)
            } else {
                pendingUnregistered.removeValue(forKey: conn.id)
                closeClientLocked(conn, notifyDisconnect: false)
            }
            return
        }

        // After registration, ignore unexpected extra bytes unless exceeding framing limit
        if conn.requestID != nil || conn.isStatusPending { return }

        conn.buffer.append(contentsOf: buf[0..<n])
        if conn.buffer.count > 16_384 {
            pendingUnregistered.removeValue(forKey: conn.id)
            closeClientLocked(conn, notifyDisconnect: false)
            return
        }

        guard let nl = conn.buffer.firstIndex(of: 0x0A) else { return }
        let lineData = conn.buffer.subdata(in: 0..<nl)
        pendingUnregistered.removeValue(forKey: conn.id)

        guard let wire = try? JSONDecoder().decode(WireRequest.self, from: lineData) else {
            closeClientLocked(conn, notifyDisconnect: false)
            return
        }

        if wire.op == "status" {
            conn.isStatusPending = true
            conn.timeoutTimer?.cancel()
            conn.timeoutTimer = nil
            pendingStatusClients[conn.id] = conn
            let q = self.ioQueue
            let connID = conn.id
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let snap = self.delegate?.ipcStatusSnapshot() ?? ["v": 1, "ok": false]
                q.async { [weak self] in
                    guard let self, let liveConn = self.pendingStatusClients.removeValue(forKey: connID) else { return }
                    if var data = try? JSONSerialization.data(withJSONObject: snap, options: [.sortedKeys]) {
                        data.append(0x0A)
                        _ = data.withUnsafeBytes { raw in
                            Darwin.send(liveConn.fd, raw.baseAddress, data.count, 0)
                        }
                    }
                    self.closeClientLocked(liveConn, notifyDisconnect: false)
                }
            }
            return
        }

        if wire.op == "reopen" {
            let ack = Data("{\"v\":1,\"ok\":true}\n".utf8)
            _ = ack.withUnsafeBytes { raw in
                Darwin.send(conn.fd, raw.baseAddress, ack.count, 0)
            }
            closeClientLocked(conn, notifyDisconnect: false)
            DispatchQueue.main.async { [weak self] in
                self?.delegate?.ipcDidReceiveReopenPing()
            }
            return
        }

        guard let requestID = wire.request_id, !requestID.isEmpty,
              let sessionID = wire.session_id,
              let toolName = wire.tool_name,
              let summary = wire.summary,
              let riskStr = wire.risk,
              activeClients[requestID] == nil else {
            closeClientLocked(conn, notifyDisconnect: false)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let ttl = min(max(wire.timeout_seconds ?? 45.0, 2.0), 90.0)
        let risk = ApprovalRiskLevel(rawValue: riskStr) ?? .unknown
        let hookMode = wire.hook_mode ?? "permission_request"
        let source = wire.source ?? "claude"
        let req = ApprovalRequest(
            requestID: requestID,
            sessionID: sessionID,
            toolName: toolName,
            summary: summary,
            risk: risk,
            createdAt: now,
            expiresAt: now + ttl,
            source: source,
            hookMode: hookMode,
            workspace: wire.workspace
        )

        conn.requestID = req.requestID
        conn.timeoutTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now() + ttl)
        timer.setEventHandler { [weak self] in
            guard let self, let expired = self.activeClients.removeValue(forKey: req.requestID) else { return }
            self.closeClientLocked(expired, notifyDisconnect: true)
        }
        conn.timeoutTimer = timer
        activeClients[req.requestID] = conn
        timer.resume()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let accepted = self.delegate?.ipcShouldAcceptApprovalRequest(req, hookMode: hookMode, source: source) ?? true
            if accepted {
                self.delegate?.ipcDidReceiveApprovalRequest(req)
            } else {
                self.resolveRaw(requestID: req.requestID, decision: "passthrough")
            }
        }
    }

    private func closeClientLocked(_ conn: ClientConn, notifyDisconnect: Bool) {
        conn.timeoutTimer?.cancel()
        conn.timeoutTimer = nil
        if let rs = conn.readSource {
            conn.readSource = nil
            rs.cancel()
        } else if !conn.fdOwnedByCancelHandler {
            close(conn.fd)
        }
        if notifyDisconnect, let reqID = conn.requestID {
            DispatchQueue.main.async { [weak self] in
                self?.delegate?.ipcDidExpireOrDisconnect(requestID: reqID)
            }
        }
    }
}
