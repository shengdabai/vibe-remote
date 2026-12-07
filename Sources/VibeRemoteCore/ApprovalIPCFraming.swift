import Darwin
import Foundation

/// Wire framing and full-frame non-blocking socket write helper for local approval IPC responses.
public enum ApprovalIPCFraming {
    private struct WireResponse: Encodable {
        let v: Int = 1
        let request_id: String
        let decision: String
        let message: String?
    }

    public static func encodeResponse(requestID: String, decision: String, message: String? = nil) throws -> Data {
        let trimmedMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalMsg = (trimmedMsg?.isEmpty == false) ? trimmedMsg : nil
        let resp = WireResponse(request_id: requestID, decision: decision, message: finalMsg)
        var data = try JSONEncoder().encode(resp)
        data.append(0x0A)
        return data
    }

    public static func sendAll(fd: Int32, data: Data, timeoutMs: Int32 = 2000) -> Bool {
        var curNoSig: Int32 = 0
        var optLen = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &curNoSig, &optLen) != 0 {
            return false
        }
        if curNoSig == 0 {
            var noSigPipe: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                return false
            }
        }

        let total = data.count
        var offset = 0
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return total == 0 }
            while offset < total {
                let remaining = total - offset
                let n = Darwin.send(fd, base.advanced(by: offset), remaining, 0)
                if n > 0 {
                    offset += n
                    continue
                }
                if n == 0 {
                    return false
                }
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    let remainingSec = deadline.timeIntervalSinceNow
                    if remainingSec <= 0 {
                        return false
                    }
                    let remMs = Int32(max(1.0, ceil(remainingSec * 1000.0)))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = Darwin.poll(&pfd, 1, remMs)
                    if ready == 0 {
                        return false
                    }
                    if ready < 0 {
                        if errno == EINTR {
                            continue
                        }
                        return false
                    }
                    continue
                }
                return false
            }
            return true
        }
    }
}
