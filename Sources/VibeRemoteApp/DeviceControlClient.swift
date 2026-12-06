import Foundation

public struct DeviceControlResult: Sendable {
    public let ok: Bool
    public let matched: Bool
    public let speech: String
}

/// Asynchronous client for bundled `worker/home_devices.py` using fixed argv invocation.
public final class DeviceControlClient {
    private let queue = DispatchQueue(label: "com.viberemote.devicecontrol")
    private let timeoutSeconds: TimeInterval = 18.0

    public init() {}

    public func resolveScriptPath() -> String? {
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("worker/home_devices.py").path
            if FileManager.default.isExecutableFile(atPath: bundled) || FileManager.default.fileExists(atPath: bundled) {
                return bundled
            }
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/worker/home_devices.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        return nil
    }

    /// Executes an explicit colon-separated command such as `"tv:on"`, `"ac_aux:cool:26"`, or `"remote_mac:brightness:50"`.
    public func executeCommand(_ command: String, completion: @escaping @Sendable (DeviceControlResult) -> Void) {
        let parts = command.split(separator: ":").map(String.init)
        guard parts.count >= 2 else {
            DispatchQueue.main.async {
                completion(DeviceControlResult(ok: false, matched: true, speech: "无效的设备指令：\(command)"))
            }
            return
        }
        let target = parts[0]
        let op = parts[1]
        var args = ["action", target, op]
        if parts.count >= 3 {
            let extra = parts[2]
            if op == "brightness" {
                args.append(contentsOf: ["--value", extra])
            } else {
                args.append(contentsOf: ["--temp", extra])
            }
        }
        runWorker(args: args) { data in
            guard let data else {
                completion(DeviceControlResult(ok: false, matched: true, speech: "设备控制器未响应"))
                return
            }
            let ok = (data["ok"] as? Bool) ?? false
            let speech = (data["speech"] as? String) ?? (ok ? "已执行" : "执行失败")
            completion(DeviceControlResult(ok: ok, matched: true, speech: speech))
        }
    }

    public func tryVoiceCommand(_ text: String, completion: @escaping @Sendable (DeviceControlResult) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async {
                completion(DeviceControlResult(ok: false, matched: false, speech: ""))
            }
            return
        }
        runWorker(args: ["voice", trimmed]) { data in
            guard let data else {
                completion(DeviceControlResult(ok: false, matched: false, speech: ""))
                return
            }
            let matched = (data["matched"] as? Bool) ?? false
            let ok = (data["ok"] as? Bool) ?? false
            let speech = (data["speech"] as? String) ?? ""
            completion(DeviceControlResult(ok: matched && ok, matched: matched, speech: speech))
        }
    }

    public func fetchStatus(completion: @escaping @Sendable (String) -> Void) {
        runWorker(args: ["status"]) { data in
            guard let data, (data["ok"] as? Bool) == true else {
                completion("⚠️ 设备状态检查失败")
                return
            }
            let ir = data["android_ir"] as? [String: Any]
            let irDesc: String
            if (ir?["has_ir"] as? Bool) == true {
                irDesc = "IR桥✓"
            } else if (ir?["connected"] as? Bool) == true {
                irDesc = "IR桥待激活"
            } else {
                irDesc = "IR桥未连"
            }
            let displays = data["displays"] as? [String: Any]
            let primaryLum = displays?["primary_luminance"] as? Int
            let secondaryLum = displays?["secondary_luminance"] as? Int
            let remoteOK = (displays?["remote_ssh_reachable"] as? Bool) ?? false
            let dispDesc = "主屏\(primaryLum.map { "\($0)%" } ?? "?") · 副屏\(secondaryLum.map { "\($0)%" } ?? "?") · 远程Mac\(remoteOK ? "✓" : "离线")"
            completion("🏠 \(irDesc) · \(dispDesc)")
        }
    }

    private func runWorker(args: [String], completion: @escaping @Sendable ([String: Any]?) -> Void) {
        queue.async { [weak self] in
            guard let self, let scriptPath = self.resolveScriptPath() else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [scriptPath] + args
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = "/opt/homebrew/bin:" + existingPath
            env["PYTHONUNBUFFERED"] = "1"
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let doneSema = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in doneSema.signal() }

            do {
                try process.run()
            } catch {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            if doneSema.wait(timeout: .now() + self.timeoutSeconds) == .timedOut {
                process.terminate()
                _ = doneSema.wait(timeout: .now() + 1.0)
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            DispatchQueue.main.async {
                completion(obj)
            }
        }
    }
}
