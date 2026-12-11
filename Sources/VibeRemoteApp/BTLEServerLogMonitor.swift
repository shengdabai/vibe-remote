import Darwin
import Foundation
import VibeRemoteCore

public protocol BTLEServerLogMonitorDelegate: AnyObject {
    func logMonitorDidDecodeButtons(_ buttons: Set<RemoteButton>, peripheralUUID: String)
    func logMonitorDidPauseRedacted()
    func logMonitorDidStopUnexpectedly()
}

/// Opt-in BTLEServer unified log reader for G9N9N short-packet firmware batches.
/// Fails closed if the exact scoped logging profile is not installed, on EOF, or if `<private>` is observed.
public final class BTLEServerLogMonitor {
    public static let expectedProfileIdentifier = "com.viberemote.g9n9n-bluetooth-logging"
    public weak var delegate: BTLEServerLogMonitorDelegate?

    private var process: Process?
    private var parser: BTLEServerLogParser?
    private let queue = DispatchQueue(label: "com.viberemote.btle-log")
    private var buffer = Data()
    private var generation: UInt64 = 0
    private var _lastStoppedGeneration: UInt64 = 0
    private var _isRunning = false
    private var _redactedPaused = false
    private var needsExplicitRestart = false

    public var isRunning: Bool { queue.sync { _isRunning && !hasProcessEndedLocked() } }
    var activeGeneration: UInt64? { queue.sync { (_isRunning && !hasProcessEndedLocked()) ? generation : nil } }
    var lastStoppedGeneration: UInt64 { queue.sync { _lastStoppedGeneration } }

    private let profileInstalled: () -> Bool
    private let makeLogProcess: () -> Process
    private let beforeReadabilityQueue: (() -> Void)?

    public convenience init() {
        self.init(profileInstalled: { Self.isLoggingProfileInstalled() }, makeLogProcess: Self.makeSystemLogProcess)
    }

    init(
        profileInstalled: @escaping () -> Bool,
        makeLogProcess: @escaping () -> Process,
        beforeReadabilityQueue: (() -> Void)? = nil
    ) {
        self.profileInstalled = profileInstalled
        self.makeLogProcess = makeLogProcess
        self.beforeReadabilityQueue = beforeReadabilityQueue
    }

    deinit {
        stop()
    }

    public static func isLoggingProfileInstalled(timeoutSeconds: TimeInterval = 3.0) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/system_profiler")
        proc.arguments = ["SPConfigurationProfileDataType", "-xml"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        let doneSema = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSema.signal() }
        do {
            try proc.run()
        } catch {
            return false
        }
        let readGroup = DispatchGroup()
        let dataLock = NSLock()
        var output = Data()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let chunk = pipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.withLock { output = chunk }
            readGroup.leave()
        }
        if doneSema.wait(timeout: .now() + max(0.5, timeoutSeconds)) == .timedOut {
            proc.terminate()
            _ = doneSema.wait(timeout: .now() + 0.5)
            return false
        }
        _ = readGroup.wait(timeout: .now() + 1.0)
        guard proc.terminationStatus == 0 else { return false }
        let data = dataLock.withLock { output }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as Any? else {
            return false
        }
        return plistContainsExactPayloadIdentifier(plist, target: expectedProfileIdentifier)
    }

    private static func plistContainsExactPayloadIdentifier(_ node: Any, target: String) -> Bool {
        if let dict = node as? [String: Any] {
            if let pid = dict["PayloadIdentifier"] as? String, pid == target {
                return true
            }
            for value in dict.values {
                if plistContainsExactPayloadIdentifier(value, target: target) {
                    return true
                }
            }
        } else if let arr = node as? [Any] {
            for item in arr {
                if plistContainsExactPayloadIdentifier(item, target: target) {
                    return true
                }
            }
        }
        return false
    }

    private static func makeSystemLogProcess() -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = [
            "stream",
            "--style", "ndjson",
            "--level", "debug",
            "--predicate", "subsystem == \"com.apple.bluetooth\""
        ]
        return proc
    }

    @discardableResult
    public func start(enrolledPeripheralUUID: String, preverifiedProfileInstalled: Bool = false) -> Bool {
        guard preverifiedProfileInstalled || profileInstalled() else { return false }
        var started = false
        queue.sync {
            if _isRunning && hasProcessEndedLocked() {
                teardownLocked(notifyStop: true)
            }
            guard !_isRunning, !_redactedPaused, !needsExplicitRestart else { return }
            generation &+= 1
            let activeGen = generation
            buffer.removeAll()
            parser = BTLEServerLogParser(enrolledPeripheralUUID: enrolledPeripheralUUID)

            let proc = makeLogProcess()
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice

            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                self?.beforeReadabilityQueue?()
                self?.queue.async {
                    guard let self, self.generation == activeGen, self._isRunning else { return }
                    if chunk.isEmpty {
                        // EOF: stop and fence generation cleanly
                        self.teardownLocked(notifyStop: true)
                        return
                    }
                    self.consumeLocked(chunk, expectedGen: activeGen)
                }
            }

            do {
                try proc.run()
                process = proc
                _isRunning = true
                started = true
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                parser = nil
                started = false
            }
        }
        return started
    }

    @discardableResult
    public func stop() -> UInt64 {
        queue.sync {
            teardownLocked(notifyStop: false)
            needsExplicitRestart = false
            _redactedPaused = false
            return _lastStoppedGeneration
        }
    }

    /// Automatic Bluetooth disconnect must not invalidate a queued failure notification or clear its latch.
    @discardableResult
    func stopForDisconnect() -> UInt64? {
        queue.sync {
            guard _isRunning else { return nil }
            let unexpectedEnd = hasProcessEndedLocked()
            teardownLocked(notifyStop: unexpectedEnd)
            return _lastStoppedGeneration
        }
    }

    /// Disabling the Layer B log opt-in immediately revokes the active generation without clearing `<private>` / EOF latches.
    @discardableResult
    func stopForOptOut() -> UInt64 {
        queue.sync {
            if _isRunning {
                let unexpectedEnd = hasProcessEndedLocked()
                teardownLocked(notifyStop: unexpectedEnd)
            } else {
                let prev = generation
                generation &+= 1
                _lastStoppedGeneration = max(_lastStoppedGeneration, prev)
            }
            return _lastStoppedGeneration
        }
    }

    func isActive(generation expectedGeneration: UInt64) -> Bool {
        queue.sync {
            guard _isRunning, generation == expectedGeneration else { return false }
            if hasProcessEndedLocked() {
                teardownLocked(notifyStop: true)
                return false
            }
            return true
        }
    }

    /// Serializes a log-compatibility state transition or non-RunLoop commit against EOF / `<private>` teardown.
    @discardableResult
    func performIfActive<T>(expectedGeneration: UInt64, _ body: () -> T) -> T? {
        queue.sync {
            guard _isRunning, generation == expectedGeneration else { return nil }
            if hasProcessEndedLocked() {
                teardownLocked(notifyStop: true)
                return nil
            }
            return body()
        }
    }

    private func hasProcessEndedLocked() -> Bool {
        guard let proc = process else { return true }
        if !proc.isRunning {
            return true
        }
        if let pipe = proc.standardOutput as? Pipe {
            var pfd = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: 0, revents: 0)
            if poll(&pfd, 1, 0) > 0, (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                return true
            }
        }
        return false
    }

    private func teardownLocked(notifyStop: Bool) {
        let stoppedGen = generation
        generation &+= 1
        _lastStoppedGeneration = max(_lastStoppedGeneration, stoppedGen)
        if let pipe = process?.standardOutput as? Pipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        parser = nil
        _isRunning = false
        buffer.removeAll()
        if notifyStop {
            // An automatic Bluetooth refresh cannot supersede this failure or keep old key-down state.
            needsExplicitRestart = true
            notifyStoppedLocked(redacted: false)
        }
    }

    private func notifyStoppedLocked(redacted: Bool) {
        let stoppedGeneration = generation
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let stillStopped = self.queue.sync { self.generation == stoppedGeneration && !self._isRunning }
            guard stillStopped else { return }
            if redacted {
                self.delegate?.logMonitorDidPauseRedacted()
            } else {
                self.delegate?.logMonitorDidStopUnexpectedly()
            }
        }
    }

    private func consumeLocked(_ chunk: Data, expectedGen: UInt64) {
        buffer.append(chunk)
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: 0..<newlineIndex)
            buffer.removeSubrange(0...newlineIndex)
            guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty else { continue }
            guard let event = parser?.ingestNDJSONLine(line) else { continue }
            switch event {
            case .buttons(let uuid, _, let pressed, _):
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let stillValid = self.queue.sync {
                        self.generation == expectedGen && self._isRunning && !self.hasProcessEndedLocked()
                    }
                    guard stillValid else { return }
                    self.delegate?.logMonitorDidDecodeButtons(pressed, peripheralUUID: uuid)
                }
            case .redactedDetected:
                _redactedPaused = true
                teardownLocked(notifyStop: false)
                notifyStoppedLocked(redacted: true)
                return
            case .ambiguousDropped, .unattributedDropped:
                break
            }
        }
    }
}

/// Serializes log-compatibility gesture evaluation against `BTLEServerLogMonitor` invalidation
/// without holding the monitor queue across RunLoop-pumping side effects, and clears log-originated
/// hold state whenever the monitor stops.
struct LogGestureGate {
    let monitor: BTLEServerLogMonitor
    let clearLogHoldState: () -> Void

    @discardableResult
    func dispatch<Result>(
        _ event: GestureEvent,
        isLogTier: Bool,
        expectedGeneration: UInt64?,
        commit: (GestureEvent) -> Result
    ) -> Result? {
        guard event.source == .btleServerLog else {
            return commit(event)
        }
        guard isLogTier, let expectedGeneration else {
            clearLogHoldState()
            return nil
        }
        guard let result = monitor.performIfActive(expectedGeneration: expectedGeneration, {
            commit(event)
        }) else {
            clearLogHoldState()
            return nil
        }
        return result
    }
}
