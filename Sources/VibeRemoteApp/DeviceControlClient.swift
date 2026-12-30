import Foundation
import VibeRemoteCore

public struct DeviceControlResult: Sendable {
    public let ok: Bool
    public let matched: Bool
    public let speech: String
    public let spoken: String
    public let partial: Bool
    public let containsInput: Bool
    public let canUseHomeVoice: Bool
    public let isQuestion: Bool
    public let switchTarget: RemoteControlTarget?
    public let workerFailed: Bool

    public init(
        ok: Bool,
        matched: Bool,
        speech: String,
        switchTarget: RemoteControlTarget? = nil,
        workerFailed: Bool = false,
        spoken: String? = nil,
        partial: Bool = false,
        containsInput: Bool = false,
        canUseHomeVoice: Bool = false,
        isQuestion: Bool = false
    ) {
        self.ok = ok
        self.matched = matched
        self.speech = speech
        self.spoken = spoken ?? ""
        self.partial = partial
        self.containsInput = containsInput
        self.canUseHomeVoice = canUseHomeVoice
        self.isQuestion = isQuestion
        self.switchTarget = switchTarget
        self.workerFailed = workerFailed
    }
}

/// Asynchronous client for bundled `worker/home_devices.py` using fixed argv invocation.
public final class DeviceControlClient {
    private let queue = DispatchQueue(label: "com.viberemote.devicecontrol")
    private let stateLock = NSLock()
    private let timeoutSeconds: TimeInterval = 22.0
    private let maxOutputBytes: Int = 262_144
    private var generation: UInt64 = 1
    private var voiceGeneration: UInt64 = 1
    private var activeProcesses: [(process: Process, isVoice: Bool, logGeneration: UInt64?)] = []
    private var cancelledLogGenerationFloor: UInt64 = 0
    private let scriptPathOverride: String?

    public convenience init() {
        self.init(scriptPathOverride: nil)
    }

    init(scriptPathOverride: String?) {
        self.scriptPathOverride = scriptPathOverride
    }

    /// Cancels queued work and terminates any in-flight subprocess when safety/target context changes.
    public func invalidatePendingWork() {
        stateLock.lock()
        generation &+= 1
        let running = activeProcesses.map(\.process)
        activeProcesses.removeAll()
        stateLock.unlock()
        terminate(running)
    }

    /// Cancels only log-originated device work at or below `maxGeneration` without touching independent BLE ATVV voice requests.
    public func cancelLogWork(through maxGeneration: UInt64) {
        let running = stateLock.withLock { () -> [Process] in
            cancelledLogGenerationFloor = max(cancelledLogGenerationFloor, maxGeneration)
            let floor = cancelledLogGenerationFloor
            let matching = activeProcesses.filter { entry in
                if let g = entry.logGeneration { return g <= floor }
                return false
            }
            activeProcesses.removeAll { entry in
                if let g = entry.logGeneration { return g <= floor }
                return false
            }
            return matching.map(\.process)
        }
        terminate(running)
    }

    public func invalidateVoiceWork() {
        let running = stateLock.withLock {
            voiceGeneration &+= 1
            let voice = activeProcesses.filter(\.isVoice)
            activeProcesses.removeAll(where: \.isVoice)
            return voice.map(\.process)
        }
        terminate(running)
    }

    private func terminate(_ running: [Process]) {
        for proc in running where proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4.5) {
                if proc.isRunning && pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    public func resolveScriptPath() -> String? {
        if let scriptPathOverride {
            return FileManager.default.fileExists(atPath: scriptPathOverride) ? scriptPathOverride : nil
        }
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("worker/home_devices.py").path
            if FileManager.default.isExecutableFile(atPath: bundled) || FileManager.default.fileExists(atPath: bundled) {
                return bundled
            }
        }
        #if DEBUG
        let devFallback = FileManager.default.currentDirectoryPath + "/worker/home_devices.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        #endif
        return nil
    }

    /// Executes an explicit colon-separated command such as `"tv:on"`, `"ac_aux:cool:26"`, `"android_primary:open_app:WeChat"`, or `"remote_mac:brightness:50"`.
    public func executeCommand(
        _ command: String,
        logGeneration: UInt64? = nil,
        launchGate: (@Sendable (@escaping () -> Bool) -> Bool)? = nil,
        completion: @escaping @Sendable (DeviceControlResult) -> Void
    ) {
        let parts = command.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            DispatchQueue.main.async {
                completion(DeviceControlResult(ok: false, matched: true, speech: "无效的设备指令：\(command)"))
            }
            return
        }
        let target = parts[0]
        let op = parts[1]
        var args = ["action", target, op]
        var stdinData: Data?
        if parts.count >= 3 {
            let extra = parts[2]
            if op == "brightness" || op == "set_volume" {
                args.append(contentsOf: ["--value", extra])
            } else if op == "open_app" || op == "shortcut" || op == "run_shortcut" {
                args.append(contentsOf: ["--app", extra])
            } else if op == "input_text" || target == "__local_betterdisplay__" {
                args.append("--text-stdin")
                stdinData = extra.data(using: .utf8)
            } else if target == "control_target" {
                args.append(contentsOf: ["--text", extra])
            } else {
                args.append(contentsOf: ["--temp", extra])
            }
        }
        runWorker(args: args, stdinData: stdinData, logGeneration: logGeneration, launchGate: launchGate) { data, errorReason in
            guard let data else {
                completion(DeviceControlResult(
                    ok: false,
                    matched: true,
                    speech: errorReason ?? "设备控制器未响应",
                    workerFailed: true
                ))
                return
            }
            let ok = (data["ok"] as? Bool) ?? false
            let speech = (data["speech"] as? String) ?? (ok ? "已执行" : "执行失败")
            let switchTarget = Self.parseSwitchTarget(from: data)
            completion(DeviceControlResult(ok: ok, matched: true, speech: speech, switchTarget: switchTarget))
        }
    }

    public func tryVoiceCommand(
        _ text: String,
        activeTarget: String? = nil,
        logGeneration: UInt64? = nil,
        launchGate: (@Sendable (@escaping () -> Bool) -> Bool)? = nil,
        completion: @escaping @Sendable (DeviceControlResult) -> Void
    ) {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DispatchQueue.main.async {
                completion(DeviceControlResult(ok: false, matched: false, speech: ""))
            }
            return
        }
        var args = ["voice", "--text-stdin", "--require-complete"]
        if let activeTarget, !activeTarget.isEmpty, activeTarget != "local" {
            args.append(contentsOf: ["--active-target", activeTarget])
        }
        runWorker(args: args, stdinData: trimmed.data(using: .utf8), isVoice: true, logGeneration: logGeneration, launchGate: launchGate) { data, errorReason in
            guard let data else {
                completion(DeviceControlResult(
                    ok: false,
                    matched: false,
                    speech: errorReason ?? "设备控制器异常",
                    workerFailed: true
                ))
                return
            }
            let matched = (data["matched"] as? Bool) ?? false
            let ok = (data["ok"] as? Bool) ?? false
            let speech = (data["speech"] as? String) ?? ""
            let switchTarget = Self.parseSwitchTarget(from: data)
            completion(DeviceControlResult(
                ok: matched && ok, matched: matched, speech: speech, switchTarget: switchTarget,
                spoken: data["spoken"] as? String, partial: data["partial"] as? Bool ?? false,
                containsInput: data["contains_input"] as? Bool ?? false,
                canUseHomeVoice: data["can_use_home_voice"] as? Bool ?? false,
                isQuestion: data["question"] as? Bool ?? false
            ))
        }
    }

    public func fetchStatus(completion: @escaping @Sendable (String) -> Void) {
        runWorker(args: ["status"]) { data, _ in
            guard let data, (data["ok"] as? Bool) == true else {
                completion("⚠️ 设备状态检查失败")
                return
            }
            let phones = data["phones"] as? [String: Any]
            let a1Online = ((phones?["android_primary"] as? [String: Any])?["online"] as? Bool) ?? false
            let a2Online = ((phones?["android_secondary"] as? [String: Any])?["online"] as? Bool) ?? false
            let iphoneOnline = ((phones?["iphone"] as? [String: Any])?["online"] as? Bool) ?? false
            let computers = data["computers"] as? [String: Any]
            let remoteOK = ((computers?["remote_mac"] as? [String: Any])?["online"] as? Bool)
                ?? ((data["displays"] as? [String: Any])?["remote_ssh_reachable"] as? Bool)
                ?? false
            let ir = data["android_ir"] as? [String: Any]
            let irSuffix = ((ir?["has_ir"] as? Bool) == true) ? "/IR✓" : ""
            completion("📱 安卓1\(a1Online ? "✓" : "离线")\(irSuffix) · 安卓2\(a2Online ? "✓" : "离线") · iPhone\(iphoneOnline ? "✓" : "未连") · 💻 本机✓ · 远程Mac\(remoteOK ? "✓" : "离线")")
        }
    }

    private static func parseSwitchTarget(from data: [String: Any]) -> RemoteControlTarget? {
        guard let st = data["switch_target"] as? [String: Any],
              let id = st["id"] as? String else {
            return nil
        }
        let kind = (st["kind"] as? String) ?? "local"
        if id == "local" || kind == "local" {
            return .localMac
        }
        let name = (st["name"] as? String) ?? id
        return .device(id: id, name: name, kind: kind)
    }

    private struct Generation: Equatable {
        let general: UInt64
        let voice: UInt64?
    }

    // The caller holds stateLock.
    private func generationForWork(isVoice: Bool) -> Generation {
        Generation(general: generation, voice: isVoice ? voiceGeneration : nil)
    }

    private func runWorker(
        args: [String],
        stdinData: Data? = nil,
        isVoice: Bool = false,
        logGeneration: UInt64? = nil,
        launchGate: (@Sendable (@escaping () -> Bool) -> Bool)? = nil,
        completion: @escaping @Sendable ([String: Any]?, String?) -> Void
    ) {
        let capturedGen = stateLock.withLock { generationForWork(isVoice: isVoice) }
        queue.async { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({
                self.generationForWork(isVoice: isVoice) == capturedGen
                    && (logGeneration == nil || logGeneration! > self.cancelledLogGenerationFloor)
            }) else {
                DispatchQueue.main.async { completion(nil, "设备操作已取消") }
                return
            }
            guard let scriptPath = self.resolveScriptPath() else {
                DispatchQueue.main.async { completion(nil, "未找到设备桥接脚本") }
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [scriptPath] + args
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = "/opt/homebrew/bin:" + existingPath
            env["PYTHONUNBUFFERED"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            process.environment = env

            let inPipe = stdinData != nil ? Pipe() : nil
            if let inPipe {
                process.standardInput = inPipe
            }
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let doneSema = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in doneSema.signal() }

            self.stateLock.lock()
            if self.generationForWork(isVoice: isVoice) != capturedGen
                || (logGeneration != nil && logGeneration! <= self.cancelledLogGenerationFloor) {
                self.stateLock.unlock()
                try? inPipe?.fileHandleForWriting.close()
                DispatchQueue.main.async { completion(nil, "设备操作已取消") }
                return
            }
            var launchError: Error?
            let launched: Bool
            if let launchGate {
                launched = launchGate {
                    do {
                        try process.run()
                        return true
                    } catch {
                        launchError = error
                        return false
                    }
                }
            } else {
                do {
                    try process.run()
                    launched = true
                } catch {
                    launchError = error
                    launched = false
                }
            }
            guard launched else {
                self.stateLock.unlock()
                try? inPipe?.fileHandleForWriting.close()
                let msg = (launchError != nil) ? "设备控制器启动失败" : "设备操作已取消"
                DispatchQueue.main.async { completion(nil, msg) }
                return
            }
            self.activeProcesses.append((process, isVoice, logGeneration))
            self.stateLock.unlock()

            defer {
                self.stateLock.lock()
                self.activeProcesses.removeAll { $0.process === process }
                self.stateLock.unlock()
            }

            let maxBytes = self.maxOutputBytes
            let readGroup = DispatchGroup()
            let outBox = LockedDataBox()
            let errBox = LockedDataBox()
            let writeFailedBox = LockedBoolBox()

            if let inPipe, let stdinData {
                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let fh = inPipe.fileHandleForWriting
                    _ = fcntl(fh.fileDescriptor, F_SETNOSIGPIPE, 1)
                    do {
                        try fh.write(contentsOf: stdinData)
                    } catch {
                        writeFailedBox.set(true)
                    }
                    try? fh.close()
                    readGroup.leave()
                }
            }

            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outBox.set(Self.readBoundedData(from: outPipe.fileHandleForReading, maxBytes: maxBytes))
                readGroup.leave()
            }

            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                errBox.set(Self.readBoundedData(from: errPipe.fileHandleForReading, maxBytes: 16_384))
                readGroup.leave()
            }

            if doneSema.wait(timeout: .now() + self.timeoutSeconds) == .timedOut {
                process.terminate()
                if doneSema.wait(timeout: .now() + 4.5) == .timedOut, process.isRunning, process.processIdentifier > 0 {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                    _ = doneSema.wait(timeout: .now() + 0.5)
                }
                if readGroup.wait(timeout: .now() + 1.0) == .timedOut {
                    try? inPipe?.fileHandleForWriting.close()
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                    _ = readGroup.wait(timeout: .now() + 0.5)
                }
                let clipRestoreFailed = String(decoding: errBox.get(), as: UTF8.self).contains("VR_CLIPBOARD_RESTORE_FAILED")
                let msg = clipRestoreFailed ? "设备控制超时，且剪贴板恢复失败" : "设备控制超时"
                DispatchQueue.main.async { completion(nil, msg) }
                return
            }

            if readGroup.wait(timeout: .now() + 2.0) == .timedOut {
                try? inPipe?.fileHandleForWriting.close()
                try? outPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForReading.close()
                _ = readGroup.wait(timeout: .now() + 0.5)
                let clipRestoreFailed = String(decoding: errBox.get(), as: UTF8.self).contains("VR_CLIPBOARD_RESTORE_FAILED")
                let msg = clipRestoreFailed ? "设备读取超时，且剪贴板恢复失败" : "设备读取超时"
                DispatchQueue.main.async { completion(nil, msg) }
                return
            }

            let outData = outBox.get()
            let errData = errBox.get()
            let clipboardRestoreFailed = String(decoding: errData, as: UTF8.self).contains("VR_CLIPBOARD_RESTORE_FAILED")

            guard self.stateLock.withLock({ self.generationForWork(isVoice: isVoice) == capturedGen }) else {
                let msg = clipboardRestoreFailed ? "设备操作已取消，且剪贴板恢复失败" : "设备操作已取消"
                DispatchQueue.main.async { completion(nil, msg) }
                return
            }

            if clipboardRestoreFailed {
                DispatchQueue.main.async { completion(nil, "设备操作已中断，且剪贴板恢复失败") }
                return
            }

            if writeFailedBox.get() {
                DispatchQueue.main.async { completion(nil, "设备控制输入写入失败") }
                return
            }

            if let obj = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any] {
                DispatchQueue.main.async {
                    completion(obj, nil)
                }
                return
            }

            DispatchQueue.main.async {
                completion(nil, "设备控制器返回无效响应")
            }
        }
    }

    private static func readBoundedData(from handle: FileHandle, maxBytes: Int) -> Data {
        var collected = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            let remaining = maxBytes - collected.count
            if remaining > 0 {
                collected.append(chunk.prefix(remaining))
            }
        }
        return collected
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        return copy
    }
}

private final class LockedBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set(_ value: Bool) {
        lock.lock()
        flag = value
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        let copy = flag
        lock.unlock()
        return copy
    }
}
