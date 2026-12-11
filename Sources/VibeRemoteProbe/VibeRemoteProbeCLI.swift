import Carbon.HIToolbox
import CoreBluetooth
import CoreGraphics
import Darwin
import Foundation
import IOKit.hid
import VibeRemoteCore

/// Standalone diagnostic and Phase 2 hardware qualification CLI.
/// Intentionally has NO text/keystroke injection dependency.
final class ProbeRunner: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let source: InputSourceKind
    let buttonTrials: Int
    let voiceSeconds: Double
    let jsonOutPath: String?
    let inspectMode: Bool
    let inspectSeconds: Double
    let saveWavPath: String?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var txChar: CBCharacteristic?
    private var hidManager: IOHIDManager?
    private var deviceLayouts: [UInt: (layout: G9N9NReportLayout, locationID: Int?, hidVersion: Int?)] = [:]
    private var enrolledDeviceKey: UInt?
    private var enrolledLocationID: Int?
    private var targetedSeizeStarted = false
    private var activeManagerSeizes = false
    private var iohidSeizeConfirmed = false
    private var iohidSeizeFailed = false

    private var logProcess: Process?
    private var logParser: BTLEServerLogParser?
    private var logGeneration: UInt64 = 0
    private var logRedacted = false

    private var fingerprint = DeviceFingerprint()
    private var buttonStats: [String: ButtonTrialStats] = [:]
    private var lastPressed: Set<RemoteButton> = []
    private var lastPressAt: [RemoteButton: TimeInterval] = [:]
    private var voiceStats = VoiceProbeStats()
    private var currentVoiceSessionStats = VoiceProbeStats()
    private var isVoiceSessionActive = false
    private var currentSampleRate: Int = 16_000
    private var assembler = ATVVFrameAssembler(frameSize: 20, mode: .v1Headerless)
    private var capabilities: ATVVCapabilities = .defaultV10
    private var capabilitiesReceived = false
    private var pendingDeferredCapabilities: ATVVCapabilities?
    private var currentVoiceSessionUsedNegotiatedCaps = false
    private var getCapsSent = false
    private var atvvControlSubscribed = false
    private var atvvAudioSubscribed = false
    private var atvvReadyObserved = false
    private var tapMaskVerificationFailed = false
    private var bleStateDescription: String = "unknown"
    private var capturedPCM: [Int16] = []
    private var bestVoicePCM: [Int16] = []
    private var bestVoiceSampleRate: Int = 16_000
    private var hidReportsSeen: Int = 0
    private var buttonsSeen: Set<String> = []
    private var voiceSessionsSeen: Int = 0
    private var savedWavResolvedPath: String?
    private var voiceStartedAt: CFAbsoluteTime = 0
    private var isStopped = false
    private let logStateQueue = DispatchQueue(label: "vibe-remote-probe.log-state")
    private var logReadSource: DispatchSourceRead?
    private var logReadFD: Int32 = -1
    private var logLineBuffer = LogNDJSONLineBuffer()
    private var logReaderInvalidated = false
    private var logAcceptingButtons = true
    private var expectedLeakTapMask: CGEventMask = 0
    private var shouldParticipateInATVV: Bool {
        !(inspectMode && source == .btleServerLog && saveWavPath == nil)
    }
    private var leakTap: CFMachPort?
    private var leakObservationActive = false
    private var leakObservationInterrupted = false
    private var logPassthroughObservation = LogPassthroughObservation()
    private var activeButtonsForLeakCheck: Set<RemoteButton> = []
    private var lastButtonEventAt: TimeInterval = 0

    init(
        source: InputSourceKind,
        buttonTrials: Int,
        voiceSeconds: Double,
        jsonOutPath: String?,
        inspectMode: Bool = false,
        inspectSeconds: Double = 15.0,
        saveWavPath: String? = nil
    ) {
        self.source = source
        self.buttonTrials = max(3, buttonTrials)
        self.voiceSeconds = max(5.0, voiceSeconds)
        self.jsonOutPath = jsonOutPath
        self.inspectMode = inspectMode
        self.inspectSeconds = max(1.0, inspectSeconds)
        self.saveWavPath = saveWavPath
        for btn in RemoteButton.ordinaryButtons {
            buttonStats[btn.rawValue] = ButtonTrialStats()
        }
        super.init()
    }

    func runQualify() -> Int32 {
        guard let lock = HIDObservationLock.acquire(),
              let atvvLock = HIDObservationLock.acquireATVVSession() else {
            print("[probe] 其他 VibeRemote 进程正在使用按键或语音会话，或无法取得独占锁。")
            return 2
        }
        defer { withExtendedLifetime((lock, atvvLock)) {} }
        print("[probe] 开始 G9N9N 硬件能力验收 (source=\(source.rawValue), trials=\(buttonTrials)/键, voice>=\(Int(voiceSeconds))s, --no-output)")
        print("[probe] 请确保遥控器已在系统蓝牙配对，然后依次按全部 14 颗普通键各 \(buttonTrials) 次，并录制 ≥\(Int(voiceSeconds))s 语音...")

        if source == .btleServerLog {
            print("[probe] 日志模式验机前退出 VibeRemote，期间不要使用其他键盘或遥控器。")
            guard !Self.isSecureInputEnabled() else {
                print("[probe] 检测到系统安全输入（Secure Input）已激活，会遮蔽系统按键观测，日志验机不放行。")
                return 2
            }
            guard Self.legacyHIDProcessesAbsent() else {
                print("[probe] 检测到正在运行的 VibeRemote 或旧版探针，或无法确认进程状态，日志验机不放行。")
                return 2
            }
        }
        startOSLeakObserver()
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        if source == .iohid {
            startIOHID()
        }

        let deadline = Date().addingTimeInterval(max(180.0, voiceSeconds + 120.0))
        var nextAppCheck = ProcessInfo.processInfo.systemUptime
        while !isStopped && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
            if source == .btleServerLog {
                if Self.isSecureInputEnabled() {
                    print("[probe] 验机期间检测到系统安全输入（Secure Input）已激活，系统按键观测受遮蔽，已作废本轮。")
                    leakObservationInterrupted = true
                    stopAll()
                    break
                }
                if ProcessInfo.processInfo.systemUptime >= nextAppCheck {
                    guard Self.legacyHIDProcessesAbsent() else {
                        print("[probe] 验机期间检测到 VibeRemote 或旧版探针运行，或无法核验进程，已停止。")
                        stopAll()
                        break
                    }
                    nextAppCheck = ProcessInfo.processInfo.systemUptime + 1
                }
            }
            if allButtonsCounted() && voiceMet() {
                break
            }
        }

        if source == .btleServerLog && !isStopped && allButtonsCounted() && voiceMet() {
            // Freeze log button counting BEFORE the 1-second cooldown begins so every counted button
            // has the full post-press OS passthrough observation window, while the log reader stays active
            // during cooldown to catch EOF, <private>, or trailing unparsed bytes.
            logAcceptingButtons = false
            // Continue servicing the active tap after the last trial. This is not an attribution window.
            let tail = ProcessInfo.processInfo.systemUptime + 1
            while !isStopped && ProcessInfo.processInfo.systemUptime < tail {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
                if Self.isSecureInputEnabled() {
                    print("[probe] 验机收尾阶段检测到系统安全输入（Secure Input）已激活，已作废本轮。")
                    leakObservationInterrupted = true
                    stopAll()
                    break
                }
            }
            // Run final ps check off the main RunLoop so CGEventTap continues draining callbacks.
            var finalProcessesAbsent: Bool?
            if !isStopped {
                DispatchQueue.global(qos: .userInitiated).async {
                    let absent = Self.legacyHIDProcessesAbsent()
                    DispatchQueue.main.async { finalProcessesAbsent = absent }
                }
                let psDeadline = ProcessInfo.processInfo.systemUptime + 5
                while !isStopped && finalProcessesAbsent == nil && ProcessInfo.processInfo.systemUptime < psDeadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                    if Self.isSecureInputEnabled() {
                        print("[probe] 验机最终核验期间检测到系统安全输入（Secure Input）已激活，已作废本轮。")
                        leakObservationInterrupted = true
                        stopAll()
                        break
                    }
                }
                // Drain any pending main-RunLoop tap events before finalizing the observation.
                while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
            }
            if !isStopped, !logRedacted, leakObservationActive, !leakObservationInterrupted,
               !Self.isSecureInputEnabled(),
               let tap = leakTap, CGEvent.tapIsEnabled(tap: tap),
               logProcess?.isRunning == true,
               finalProcessesAbsent == true {
                let preFinalMaskOK = Self.verifyTapMaskActive(expectedMask: expectedLeakTapMask)
                if !preFinalMaskOK {
                    tapMaskVerificationFailed = true
                    leakObservationInterrupted = true
                    leakObservationActive = false
                }
                let activeGen = logGeneration
                let readerStillValid = logStateQueue.sync { () -> Bool in
                    self.drainLogPipeLocked(activeGen: activeGen)
                    self.logReadSource?.cancel()
                    self.logReadSource = nil
                    let processRunning = self.logProcess?.isRunning == true
                    var pipeQuiet = false
                    if self.logReadFD >= 0 {
                        var pfd = pollfd(fd: self.logReadFD, events: Int16(POLLIN), revents: 0)
                        let pollRC = poll(&pfd, 1, 0)
                        pipeQuiet = (pollRC == 0) && ((pfd.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) == 0)
                    }
                    return self.logLineBuffer.canFinalize(
                        readerInvalidated: self.logReaderInvalidated,
                        processRunning: processRunning,
                        pipeQuiet: pipeQuiet
                    )
                }
                while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
                let tapMaskStillValid = preFinalMaskOK && CGEvent.tapIsEnabled(tap: tap) && Self.verifyTapMaskActive(expectedMask: expectedLeakTapMask)
                if !tapMaskStillValid {
                    tapMaskVerificationFailed = true
                    leakObservationInterrupted = true
                    leakObservationActive = false
                }
                CGEvent.tapEnable(tap: tap, enable: false)
                while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
                if readerStillValid, tapMaskStillValid, !isStopped, !logRedacted, !leakObservationInterrupted,
                   !Self.isSecureInputEnabled(), logProcess?.isRunning == true {
                    logPassthroughObservation.finish()
                }
            }
        }

        if isVoiceSessionActive, let rem = assembler.drainRemainder() {
            capturedPCM.append(contentsOf: rem.samples)
            currentVoiceSessionStats.measuredDurationSeconds += Double(rem.samples.count) / Double(max(1, currentSampleRate))
            isVoiceSessionActive = false
            if (inspectMode || currentVoiceSessionUsedNegotiatedCaps),
               currentVoiceSessionStats.measuredDurationSeconds >= voiceStats.measuredDurationSeconds {
                voiceStats = currentVoiceSessionStats
                bestVoicePCM = capturedPCM
                bestVoiceSampleRate = currentSampleRate
            }
        }
        var writeFailed = !saveCapturedWavIfNeeded()
        stopAll()

        let iso = ISO8601DateFormatter().string(from: Date())
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        var notes = ["Generated by vibe-remote-probe (--no-output)"]
        if tapMaskVerificationFailed {
            notes.append("OS leak CGEventTap event mask verification failed (grant complete Input Monitoring / Accessibility)")
        } else if !leakObservationActive || leakObservationInterrupted {
            notes.append("OS leak CGEventTap unavailable or interrupted (grant Input Monitoring / Accessibility to observe OS passthrough)")
        }
        var report = QualificationReport(
            timestampISO8601: iso,
            osVersion: osVer,
            source: source,
            requiredButtonTrials: buttonTrials,
            requiredVoiceSeconds: voiceSeconds,
            maxDroppedFramesAllowed: 5,
            leakObservationVerified: leakObservationActive && !leakObservationInterrupted,
            seizeVerified: (source == .iohid) ? (iohidSeizeConfirmed && !iohidSeizeFailed) : false,
            logPassthroughObservation: source == .btleServerLog ? logPassthroughObservation : nil,
            fingerprint: fingerprint,
            buttonTrials: buttonStats,
            voiceStats: voiceStats,
            tier: .notQualified,
            notes: notes
        )
        let validation = QualificationReport.validate(report)
        report.tier = validation.tier
        if !validation.failures.isEmpty {
            report.notes.append("Failures: \(validation.failures.joined(separator: ", "))")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(report)
            if let out = jsonOutPath {
                let url = URL(fileURLWithPath: out)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                print("[probe] 验收报告已保存至: \(out)")
            }
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } catch {
            print("[probe] ERROR: 写入验收报告失败: \(error.localizedDescription)")
            writeFailed = true
        }
        let seizeOK = (source != .iohid) || (iohidSeizeConfirmed && !iohidSeizeFailed)
        return (validation.passedFullQualification && seizeOK && !writeFailed) ? 0 : 2
    }

    func runInspect() -> Int32 {
        var lock: HIDObservationLock?
        var atvvLock: HIDObservationLock?
        if source == .iohid || shouldParticipateInATVV {
            guard let acquired = HIDObservationLock.acquire(),
                  let acquiredATVV = HIDObservationLock.acquireATVVSession(),
                  Self.legacyHIDProcessesAbsent() else {
                print("[probe] 其他 VibeRemote 进程正在使用按键或语音会话，或无法取得独占锁。")
                return 2
            }
            lock = acquired
            atvvLock = acquiredATVV
        }
        defer { withExtendedLifetime((lock, atvvLock)) {} }
        print("[probe] 开始 G9N9N 硬件实时诊断 (seconds=\(Int(inspectSeconds)), source=\(source.rawValue), saveWav=\(saveWavPath ?? "nil"), --no-output)")
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        if source == .iohid {
            startIOHID()
        }
        startOSLeakObserver()

        let deadline = Date().addingTimeInterval(inspectSeconds)
        while !isStopped && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        if isVoiceSessionActive, let rem = assembler.drainRemainder() {
            capturedPCM.append(contentsOf: rem.samples)
            currentVoiceSessionStats.measuredDurationSeconds += Double(rem.samples.count) / Double(max(1, currentSampleRate))
            isVoiceSessionActive = false
            if (inspectMode || currentVoiceSessionUsedNegotiatedCaps),
               currentVoiceSessionStats.measuredDurationSeconds >= voiceStats.measuredDurationSeconds {
                voiceStats = currentVoiceSessionStats
                bestVoicePCM = capturedPCM
                bestVoiceSampleRate = currentSampleRate
            }
        }
        let wavSavedOK = saveCapturedWavIfNeeded()
        stopAll()

        let capsObj: Any = capabilitiesReceived ? [
            "version": capabilities.versionString,
            "frame_size": capabilities.frameSize,
            "bytes_per_characteristic": capabilities.bytesPerCharacteristic,
            "selected_codec": String(format: "0x%02X", capabilities.selectedCodec),
            "sample_rate": capabilities.sampleRate,
            "stream_mode": capabilities.streamMode.rawValue
        ] : NSNull()

        let atvvObserved = shouldParticipateInATVV && (atvvReadyObserved || voiceSessionsSeen > 0)
        let summary: [String: Any] = [
            "inspect": true,
            "atvv_mode": shouldParticipateInATVV ? "active" : "passive_log_only",
            "atvv_ready": atvvReadyObserved,
            "atvv_observed": atvvObserved,
            "iohid_matched": enrolledDeviceKey != nil,
            "iohid_seize_confirmed": iohidSeizeConfirmed,
            "location_id": fingerprint.hidLocationID ?? NSNull(),
            "hid_version": fingerprint.hidVersion ?? NSNull(),
            "ble_state": bleStateDescription,
            "peripheral_uuid": fingerprint.peripheralUUID ?? NSNull(),
            "peripheral_name": fingerprint.name ?? NSNull(),
            "firmware_revision": fingerprint.firmwareRevision ?? NSNull(),
            "hardware_revision": fingerprint.hardwareRevision ?? NSNull(),
            "capabilities": capsObj,
            "leak_observer_active": leakObservationActive && !leakObservationInterrupted,
            "hid_reports_seen": hidReportsSeen,
            "buttons_seen": buttonsSeen.sorted(),
            "voice_sessions_seen": atvvObserved ? voiceSessionsSeen : NSNull(),
            "captured_pcm_samples": atvvObserved ? capturedPCM.count : NSNull(),
            "saved_wav": savedWavResolvedPath ?? NSNull()
        ]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        return wavSavedOK ? 0 : 2
    }

    @discardableResult
    private func saveCapturedWavIfNeeded() -> Bool {
        guard let outPath = saveWavPath else { return true }
        let samplesToWrite: [Int16]
        let srToWrite: Int
        if !bestVoicePCM.isEmpty {
            samplesToWrite = bestVoicePCM
            srToWrite = bestVoiceSampleRate
        } else if inspectMode && !capturedPCM.isEmpty {
            samplesToWrite = capturedPCM
            srToWrite = currentSampleRate
        } else {
            print("[probe] ERROR: 未采集到有效语音样本，无法写入 WAV: \(outPath)")
            return false
        }
        let wavData = Self.encodeWAV16Mono(samples: samplesToWrite, sampleRate: srToWrite)
        let url = URL(fileURLWithPath: outPath)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try wavData.write(to: url, options: .atomic)
            savedWavResolvedPath = url.path
            print("[probe] 已写入语音 WAV: \(url.path) (samples=\(samplesToWrite.count), sampleRate=\(srToWrite)Hz)")
            return true
        } catch {
            print("[probe] ERROR: 写入 WAV 失败: \(error.localizedDescription)")
            return false
        }
    }

    private static func encodeWAV16Mono(samples: [Int16], sampleRate: Int) -> Data {
        let dataByteCount = UInt32(samples.count * 2)
        let riffChunkSize = UInt32(36) &+ dataByteCount
        let sr = UInt32(max(8000, sampleRate))
        let byteRate = sr &* 2

        var data = Data(capacity: 44 + Int(dataByteCount))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffChunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(sr)
        appendLE(byteRate)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(dataByteCount)
        for s in samples {
            appendLE(s)
        }
        return data
    }

    private func allButtonsMet() -> Bool {
        RemoteButton.ordinaryButtons.allSatisfy { btn in
            buttonStats[btn.rawValue]?.meetsRequirement(minTrials: buttonTrials) == true
        }
    }

    private func allButtonsCounted() -> Bool {
        RemoteButton.ordinaryButtons.allSatisfy { btn in
            let s = buttonStats[btn.rawValue]
            return (s?.presses ?? 0) >= buttonTrials && (s?.releases ?? 0) >= buttonTrials
        }
    }

    private func voiceMet() -> Bool {
        voiceStats.frameCount > 0 && voiceStats.measuredDurationSeconds >= voiceSeconds
    }

    private static func isSecureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    private static func legacyHIDProcessesAbsent() -> Bool {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/ps")
        probe.arguments = ["-A", "-o", "pid=", "-o", "comm="]
        let pipe = Pipe()
        probe.standardOutput = pipe
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        probe.waitUntilExit()
        guard probe.terminationStatus == 0, let listing = String(data: data, encoding: .utf8) else { return false }
        return !HIDObservationLock.hasLegacyHIDProcess(in: listing, excluding: getpid())
    }

    private func startOSLeakObserver() {
        let observedTypes = source == .btleServerLog
            ? [CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue, 14]
            : [CGEventType.keyDown.rawValue, 14]
        let mask = observedTypes.reduce(CGEventMask(0)) { $0 | (1 << $1) }
        expectedLeakTapMask = mask
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<ProbeRunner>.fromOpaque(refcon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    me.leakObservationInterrupted = true
                    me.leakObservationActive = false
                    return Unmanaged.passUnretained(event)
                }
                if me.source == .btleServerLog && (type == .keyDown || type == .keyUp || type == .flagsChanged || type.rawValue == 14) {
                    me.logPassthroughObservation.recordSystemKey()
                }
                let now = ProcessInfo.processInfo.systemUptime
                if (now - me.lastButtonEventAt) < 0.08, !me.activeButtonsForLeakCheck.isEmpty {
                    let leakedNames = me.activeButtonsForLeakCheck.map(\.rawValue).sorted().joined(separator: ",")
                    print("[probe] 警告: 检测到 OS 透传事件 (type=\(type.rawValue), buttons=[\(leakedNames)])")
                    for btn in me.activeButtonsForLeakCheck {
                        me.buttonStats[btn.rawValue, default: ButtonTrialStats()].osLeaksObserved += 1
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: ctx
        ) {
            leakTap = tap
            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            if CGEvent.tapIsEnabled(tap: tap), Self.verifyTapMaskActive(expectedMask: mask) {
                leakObservationActive = true
                print("[probe] OS 透传监听已启动 (CGEventTap)")
            } else {
                CGEvent.tapEnable(tap: tap, enable: false)
                leakTap = nil
                tapMaskVerificationFailed = true
                leakObservationActive = false
                print("[probe] OS 透传监听事件掩码不完整（请确认已授予完整输入监控/辅助功能权限）")
            }
        } else {
            leakObservationActive = false
            print("[probe] OS 透传监听不可用（需授予定向辅助功能/输入监控权限）")
        }
    }

    private static func verifyTapMaskActive(expectedMask: CGEventMask) -> Bool {
        guard expectedMask != 0 else { return false }
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return false }
        var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        var actualCount: UInt32 = 0
        guard CGGetEventTapList(count, &list, &actualCount) == .success else { return false }
        let ownPID = getpid()
        return list.prefix(Int(actualCount)).contains { info in
            info.tappingProcess == ownPID && info.enabled && (info.eventsOfInterest & expectedMask) == expectedMask
        }
    }

    private func startIOHID() {
        openIOHID(targetLocationID: nil, seize: false)
    }

    private func teardownHIDManager(_ mgr: IOHIDManager) {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, nil, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, nil, ctx)
        IOHIDManagerRegisterInputReportCallback(mgr, nil, ctx)
        IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    private func promoteToTargetedSeize(locationID: Int) {
        guard !isStopped else { return }
        if let mgr = hidManager {
            teardownHIDManager(mgr)
            hidManager = nil
        }
        iohidSeizeConfirmed = false
        iohidSeizeFailed = false
        deviceLayouts.removeAll()
        enrolledDeviceKey = nil
        openIOHID(targetLocationID: locationID, seize: true)
    }

    private func openIOHID(targetLocationID: Int?, seize: Bool) {
        activeManagerSeizes = seize
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        var match: [String: Any] = [
            kIOHIDVendorIDKey: G9N9NProtocol.vendorID,
            kIOHIDProductIDKey: G9N9NProtocol.productID
        ]
        if let targetLocationID {
            match[kIOHIDLocationIDKey] = targetLocationID
        }
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { context, result, _, device in
            guard let context else { return }
            let me = Unmanaged<ProbeRunner>.fromOpaque(context).takeUnretainedValue()
            let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
            let locationID = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int
            let hidVersion = IOHIDDeviceGetProperty(device, kIOHIDVersionNumberKey as CFString) as? Int
            if me.activeManagerSeizes && result != kIOReturnSuccess {
                me.iohidSeizeConfirmed = false
                me.iohidSeizeFailed = true
                print("[probe] ERROR: 设备匹配阶段独占接管失败 (locationID=\(String(describing: locationID)), result=\(result))")
                if !me.inspectMode {
                    DispatchQueue.main.async { [weak me] in
                        me?.stopAll()
                    }
                }
                return
            }
            let desc = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data
            let layout = G9N9NProtocol.detectLayout(descriptor: desc)
            me.deviceLayouts[key] = (layout, locationID, hidVersion)
            if me.enrolledLocationID == nil {
                if let loc = locationID {
                    me.enrolledLocationID = loc
                    me.fingerprint.hidVersion = hidVersion
                    me.fingerprint.hidLocationID = loc
                    if !me.targetedSeizeStarted {
                        me.targetedSeizeStarted = true
                        DispatchQueue.main.async { [weak me] in
                            me?.promoteToTargetedSeize(locationID: loc)
                        }
                    }
                } else if me.enrolledDeviceKey == nil {
                    if !me.inspectMode && me.source == .iohid {
                        print("[probe] ERROR: 发现无 locationID 的设备，原生 IOHID 验收需要唯一 locationID")
                        me.iohidSeizeFailed = true
                        DispatchQueue.main.async { [weak me] in
                            me?.stopAll()
                        }
                        return
                    }
                    me.enrolledDeviceKey = key
                    me.fingerprint.hidVersion = hidVersion
                    print("[probe] 已绑定单一 IOHID 设备 (locationID=nil, hidVersion=\(String(describing: hidVersion)), layout=\(layout.rawValue))")
                }
            } else if locationID == me.enrolledLocationID && me.enrolledDeviceKey == nil {
                me.enrolledDeviceKey = key
                me.fingerprint.hidVersion = hidVersion
                me.fingerprint.hidLocationID = locationID
                if me.activeManagerSeizes {
                    me.iohidSeizeConfirmed = true
                    print("[probe] 已绑定并独占接管 IOHID 设备 (locationID=\(String(describing: locationID)), hidVersion=\(String(describing: hidVersion)), layout=\(layout.rawValue))")
                } else {
                    print("[probe] 已绑定单一 IOHID 设备 (locationID=\(String(describing: locationID)), hidVersion=\(String(describing: hidVersion)), layout=\(layout.rawValue))")
                }
            } else {
                print("[probe] 忽略额外 IOHID 设备 (locationID=\(String(describing: locationID)), hidVersion=\(String(describing: hidVersion)))")
            }
        }, ctx)
        IOHIDManagerRegisterInputReportCallback(mgr, { context, _, sender, _, reportID, report, len in
            guard let context, let sender, len > 0 else { return }
            let me = Unmanaged<ProbeRunner>.fromOpaque(context).takeUnretainedValue()
            if me.activeManagerSeizes {
                guard me.iohidSeizeConfirmed && !me.iohidSeizeFailed else { return }
            }
            let key = UInt(bitPattern: sender)
            guard key == me.enrolledDeviceKey, let entry = me.deviceLayouts[key] else { return }
            me.hidReportsSeen += 1
            let data = Data(bytes: report, count: len)
            let decoded = G9N9NProtocol.decodeReport(reportID: reportID, data: data, layout: entry.layout, payloadOnly: false)
            if me.inspectMode || decoded == nil {
                let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
                let decodedStr = decoded.map { $0.map(\.rawValue).sorted().joined(separator: ",") } ?? "nil"
                print("[probe] HID raw reportID=\(reportID) len=\(len) hex=\(hex) decoded=[\(decodedStr)]")
            }
            if let pressed = decoded {
                me.recordButtonSnapshot(pressed)
            }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        if seize, let targetLocationID {
            let seizeStatus = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            print("[probe] IOHIDManagerOpen(targeted-seize locationID=\(targetLocationID)) status=\(seizeStatus) (0=kIOReturnSuccess)")
            guard seizeStatus == kIOReturnSuccess else {
                teardownHIDManager(mgr)
                iohidSeizeConfirmed = false
                iohidSeizeFailed = true
                print("[probe] ERROR: 无法独占接管 IOHID (locationID=\(targetLocationID), status=\(seizeStatus))")
                if !inspectMode {
                    stopAll()
                }
                return
            }
        } else {
            let openStatus = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            print("[probe] IOHIDManagerOpen(discovery) status=\(openStatus) (0=kIOReturnSuccess)")
            guard openStatus == kIOReturnSuccess else {
                teardownHIDManager(mgr)
                iohidSeizeConfirmed = false
                iohidSeizeFailed = true
                print("[probe] ERROR: 无法打开 IOHID 发现管理器 (status=\(openStatus))")
                if !inspectMode {
                    stopAll()
                }
                return
            }
        }
        hidManager = mgr
    }

    private func startLogStreamIfNeeded(uuid: String) {
        guard source == .btleServerLog, logProcess == nil, !logRedacted else { return }
        logGeneration &+= 1
        let activeGen = logGeneration
        let p = BTLEServerLogParser(enrolledPeripheralUUID: uuid)
        logParser = p
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = ["stream", "--style", "ndjson", "--level", "debug", "--predicate", "subsystem == \"com.apple.bluetooth\""]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        let fd = pipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            logStateQueue.sync {
                logReaderInvalidated = true
                logReadFD = -1
            }
            print("[probe] ERROR: 无法将 log stream 管道设为非阻塞，拒绝启动日志验机")
            stopAll()
            return
        }
        logStateQueue.sync {
            logReaderInvalidated = false
            logLineBuffer.reset()
            logReadFD = fd
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: logStateQueue)
            src.setEventHandler { [weak self] in
                self?.drainLogPipeLocked(activeGen: activeGen)
            }
            logReadSource = src
            src.resume()
        }
        do {
            try proc.run()
            logProcess = proc
        } catch {
            logStateQueue.sync {
                logReaderInvalidated = true
                logReadSource?.cancel()
                logReadSource = nil
                logReadFD = -1
            }
            print("[probe] ERROR: 启动 log stream 失败: \(error.localizedDescription)")
        }
    }

    private func drainLogPipeLocked(activeGen: UInt64) {
        guard logReadFD >= 0, !logReaderInvalidated, let p = logParser else { return }
        var temp = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(logReadFD, &temp, temp.count)
            if n > 0 {
                for ev in logLineBuffer.append(temp[0..<n], parser: p) {
                    if case .redactedDetected = ev {
                        logReaderInvalidated = true
                        DispatchQueue.main.async {
                            guard self.logGeneration == activeGen else { return }
                            self.logRedacted = true
                            print("[probe] ERROR: 检测到 <private>，请先安装并确认 .mobileconfig 描述文件生效")
                            self.stopAll()
                        }
                        return
                    }
                    if case .buttons(_, _, let pressed, _) = ev {
                        DispatchQueue.main.async {
                            guard self.logGeneration == activeGen, self.logAcceptingButtons, !self.logRedacted, !self.isStopped else { return }
                            self.recordButtonSnapshot(pressed)
                        }
                    }
                }
            } else if n == 0 {
                logReaderInvalidated = true
                DispatchQueue.main.async {
                    if self.logGeneration == activeGen {
                        self.stopAll()
                    }
                }
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else if errno == EINTR {
                continue
            } else {
                logReaderInvalidated = true
                DispatchQueue.main.async {
                    if self.logGeneration == activeGen {
                        self.stopAll()
                    }
                }
                return
            }
        }
    }

    private func recordButtonSnapshot(_ pressed: Set<RemoteButton>) {
        let now = ProcessInfo.processInfo.systemUptime
        lastButtonEventAt = now
        activeButtonsForLeakCheck = pressed
        for btn in pressed where !lastPressed.contains(btn) {
            if let prev = lastPressAt[btn], (now - prev) < 0.025 {
                buttonStats[btn.rawValue, default: ButtonTrialStats()].duplicatesSuspected += 1
            }
            lastPressAt[btn] = now
            buttonsSeen.insert(btn.rawValue)
            buttonStats[btn.rawValue, default: ButtonTrialStats()].presses += 1
            if inspectMode {
                print("[probe] 按下: \(btn.rawValue) (\(btn.displayName))")
            } else {
                print("[probe] 按下: \(btn.rawValue) (\(btn.displayName) \(buttonStats[btn.rawValue]?.presses ?? 0)/\(buttonTrials))")
            }
        }
        var hadRelease = false
        for btn in lastPressed where !pressed.contains(btn) {
            buttonStats[btn.rawValue, default: ButtonTrialStats()].releases += 1
            hadRelease = true
        }
        lastPressed = pressed
        if !inspectMode && hadRelease {
            printQualifyProgress()
        }
    }

    private func printQualifyProgress() {
        let missing = RemoteButton.ordinaryButtons.compactMap { btn -> String? in
            let s = buttonStats[btn.rawValue] ?? ButtonTrialStats()
            let done = min(s.presses, s.releases)
            return done >= buttonTrials ? nil : "\(btn.displayName)(\(done)/\(buttonTrials))"
        }
        let flagged = RemoteButton.ordinaryButtons.compactMap { btn -> String? in
            let s = buttonStats[btn.rawValue] ?? ButtonTrialStats()
            guard s.osLeaksObserved > 0 || s.duplicatesSuspected > 0 else { return nil }
            return "\(btn.displayName)[leak=\(s.osLeaksObserved),dup=\(s.duplicatesSuspected)]"
        }
        let warnSuffix = flagged.isEmpty ? "" : " | 告警: \(flagged.joined(separator: " "))"
        let voiceStr = String(format: "%.1fs/%.1fs", voiceStats.measuredDurationSeconds, voiceSeconds)
        if missing.isEmpty {
            print("[probe] 进度: 14 键已计满 | 语音: \(voiceStr)\(warnSuffix)")
        } else {
            print("[probe] 待按(\(missing.count)键): \(missing.joined(separator: " ")) | 语音: \(voiceStr)\(warnSuffix)")
        }
    }

    private func stopAll() {
        isStopped = true
        logGeneration &+= 1
        if let tap = leakTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            leakTap = nil
        }
        if let mgr = hidManager {
            teardownHIDManager(mgr)
            hidManager = nil
        }
        logStateQueue.sync {
            logReadSource?.cancel()
            logReadSource = nil
            logReadFD = -1
        }
        logProcess?.terminate()
        logProcess = nil
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
    }

    // MARK: - CoreBluetooth

    private static func cbStateName(_ state: CBManagerState) -> String {
        switch state {
        case .unknown: return "unknown"
        case .resetting: return "resetting"
        case .unsupported: return "unsupported"
        case .unauthorized: return "unauthorized"
        case .poweredOff: return "poweredOff"
        case .poweredOn: return "poweredOn"
        @unknown default: return "raw(\(state.rawValue))"
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bleStateDescription = Self.cbStateName(central.state)
        print("[probe] BLE 状态: \(bleStateDescription)")
        guard central.state == .poweredOn else { return }
        let hidSvc = CBUUID(string: "1812")
        let atvvSvc = CBUUID(string: ATVVProtocol.serviceUUIDString)
        let connected = central.retrieveConnectedPeripherals(withServices: [hidSvc, atvvSvc])
        print("[probe] 已连接 HID/ATVV 外设数量: \(connected.count) (\(connected.map { $0.name ?? $0.identifier.uuidString }.joined(separator: ", ")))")
        if let candidate = connected.first(where: { G9N9NProtocol.isCandidateName($0.name) }) {
            connect(candidate)
        } else {
            print("[probe] 未在已连接列表中直接命中 G9N9N，启动 BLE 扫描…")
            central.scanForPeripherals(withServices: [atvvSvc, hidSvc], options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        guard G9N9NProtocol.isCandidateName(name) else { return }
        print("[probe] 扫描发现候选外设: \(name ?? "(nil)") UUID=\(peripheral.identifier.uuidString) RSSI=\(RSSI)")
        central.stopScan()
        connect(peripheral)
    }

    private func connect(_ p: CBPeripheral) {
        guard peripheral == nil || peripheral?.identifier == p.identifier else { return }
        peripheral = p
        p.delegate = self
        fingerprint.peripheralUUID = p.identifier.uuidString
        fingerprint.name = p.name
        print("[probe] 正在连接外设: \(p.name ?? "G9N9N") UUID=\(p.identifier.uuidString)")
        startLogStreamIfNeeded(uuid: p.identifier.uuidString)
        central?.connect(p, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        print("[probe] BLE 已连接: \(peripheral.name ?? "G9N9N") UUID=\(peripheral.identifier.uuidString)")
        txChar = nil
        capabilitiesReceived = false
        pendingDeferredCapabilities = nil
        getCapsSent = false
        atvvControlSubscribed = false
        atvvAudioSubscribed = false
        atvvReadyObserved = false
        peripheral.discoverServices([
            CBUUID(string: ATVVProtocol.serviceUUIDString),
            CBUUID(string: ATVVProtocol.deviceInfoServiceUUIDString)
        ])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        print("[probe] BLE 连接失败: \(error?.localizedDescription ?? "unknown")")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            print("[probe] discoverServices error: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        print("[probe] 发现服务: \(services.map(\.uuid.uuidString).joined(separator: ", "))")
        for svc in services {
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            print("[probe] discoverCharacteristics error: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }
        for c in chars {
            switch c.uuid.uuidString.uppercased() {
            case ATVVProtocol.transmitUUIDString:
                if shouldParticipateInATVV {
                    txChar = c
                }
            case ATVVProtocol.audioUUIDString, ATVVProtocol.controlUUIDString:
                if shouldParticipateInATVV {
                    peripheral.setNotifyValue(true, for: c)
                }
            case ATVVProtocol.firmwareRevisionUUIDString, ATVVProtocol.hardwareRevisionUUIDString, ATVVProtocol.modelNumberUUIDString:
                peripheral.readValue(for: c)
            default:
                break
            }
        }
        if service.uuid.uuidString.uppercased() == ATVVProtocol.serviceUUIDString {
            sendGetCapsOnceIfReady(on: peripheral)
        }
    }

    private func sendGetCapsOnceIfReady(on peripheral: CBPeripheral) {
        guard shouldParticipateInATVV, atvvControlSubscribed, !getCapsSent, !capabilitiesReceived, let tx = txChar else { return }
        getCapsSent = true
        print("[probe] 控制通知已就绪，发送 ATVV GET_CAPS…")
        peripheral.writeValue(ATVVProtocol.getCapabilitiesV10, for: tx, type: .withoutResponse)
    }

    private func refreshATVVReadyObserved() {
        if shouldParticipateInATVV && capabilitiesReceived && atvvControlSubscribed && atvvAudioSubscribed {
            atvvReadyObserved = true
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return }
        switch characteristic.uuid.uuidString.uppercased() {
        case ATVVProtocol.controlUUIDString:
            atvvControlSubscribed = true
            sendGetCapsOnceIfReady(on: peripheral)
        case ATVVProtocol.audioUUIDString:
            atvvAudioSubscribed = true
        default:
            break
        }
        refreshATVVReadyObserved()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let uuid = characteristic.uuid.uuidString.uppercased()
        if uuid == ATVVProtocol.firmwareRevisionUUIDString {
            let fw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            fingerprint.firmwareRevision = fw
            print("[probe] 固件版本: \(fw ?? "nil")")
        } else if uuid == ATVVProtocol.hardwareRevisionUUIDString {
            let hw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            fingerprint.hardwareRevision = hw
            print("[probe] 硬件版本: \(hw ?? "nil")")
        } else if uuid == ATVVProtocol.modelNumberUUIDString {
            let model = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            fingerprint.modelNumber = model
            print("[probe] 型号: \(model ?? "nil")")
        } else if uuid == ATVVProtocol.controlUUIDString, let ev = ATVVControlEvent.parse(data) {
            switch ev {
            case .capabilities(let caps):
                guard !capabilitiesReceived else {
                    print("[probe] 忽略重复 ATVV 能力应答，保留当前解码状态")
                    return
                }
                capabilities = caps
                capabilitiesReceived = true
                refreshATVVReadyObserved()
                if isVoiceSessionActive {
                    pendingDeferredCapabilities = caps
                    print("[probe] 录音中途收到首个 ATVV 能力应答，已暂存供下一段录音使用")
                } else {
                    currentSampleRate = caps.sampleRate
                    assembler = ATVVFrameAssembler(frameSize: caps.frameSize, mode: caps.streamMode)
                    print("[probe] ATVV 能力协商完成: version=\(caps.versionString) mode=\(caps.streamMode.rawValue) frameSize=\(caps.frameSize) bytesPerChar=\(caps.bytesPerCharacteristic) sampleRate=\(caps.sampleRate)Hz codec=0x\(String(format: "%02X", caps.selectedCodec))")
                }
            case .startSearch:
                if isVoiceSessionActive {
                    print("[probe] 忽略随附 START_SEARCH（HTT 语音流已激活）")
                } else if let tx = txChar {
                    print("[probe] 收到 START_SEARCH，发送 MIC_OPEN…")
                    peripheral.writeValue(ATVVProtocol.microphoneOpen(version: capabilities.version, codec: capabilities.selectedCodec), for: tx, type: .withoutResponse)
                }
            case .audioStart(let reason, let codec, let sessionID):
                if isVoiceSessionActive {
                    print("[probe] 忽略重复 AUDIO_START（当前语音流保持活跃）")
                    return
                }
                if let deferred = pendingDeferredCapabilities {
                    pendingDeferredCapabilities = nil
                    assembler = ATVVFrameAssembler(frameSize: deferred.frameSize, mode: deferred.streamMode)
                }
                currentVoiceSessionUsedNegotiatedCaps = capabilitiesReceived
                voiceStartedAt = CFAbsoluteTimeGetCurrent()
                isVoiceSessionActive = true
                voiceSessionsSeen += 1
                currentVoiceSessionStats = VoiceProbeStats()
                currentSampleRate = ATVVCapabilities.sampleRate(forVersion: capabilities.version, codec: codec)
                assembler.reset()
                capturedPCM.removeAll(keepingCapacity: true)
                print("[probe] 语音流已开启 (sessionID=\(sessionID), reason=\(reason), codec=0x\(String(format: "%02X", codec)), sampleRate=\(currentSampleRate)Hz, negotiated=\(currentVoiceSessionUsedNegotiatedCaps))")
            case .audioSync(_, let seq, let prev, let stepIdx):
                guard isVoiceSessionActive else { return }
                assembler.applySync(sequenceNumber: seq, prevSample: prev, stepIndex: stepIdx)
            case .audioStop(let r):
                guard isVoiceSessionActive else { return }
                isVoiceSessionActive = false
                if let rem = assembler.drainRemainder() {
                    capturedPCM.append(contentsOf: rem.samples)
                    currentVoiceSessionStats.measuredDurationSeconds += Double(rem.samples.count) / Double(max(1, currentSampleRate))
                }
                currentVoiceSessionStats.frameCount = assembler.decodedFrameCount
                currentVoiceSessionStats.droppedFrames = assembler.totalDroppedFrames
                currentVoiceSessionStats.stopReason = "remote_stop_\(r)"
                if let deferred = pendingDeferredCapabilities {
                    pendingDeferredCapabilities = nil
                    currentSampleRate = deferred.sampleRate
                    assembler = ATVVFrameAssembler(frameSize: deferred.frameSize, mode: deferred.streamMode)
                }
                var becameBest = false
                if (inspectMode || currentVoiceSessionUsedNegotiatedCaps),
                   currentVoiceSessionStats.measuredDurationSeconds >= voiceStats.measuredDurationSeconds {
                    voiceStats = currentVoiceSessionStats
                    bestVoicePCM = capturedPCM
                    bestVoiceSampleRate = currentSampleRate
                    becameBest = true
                }
                if inspectMode || becameBest {
                    _ = saveCapturedWavIfNeeded()
                }
                print("[probe] 语音流结束 (session=\(String(format: "%.1fs", currentVoiceSessionStats.measuredDurationSeconds)), best=\(String(format: "%.1fs", voiceStats.measuredDurationSeconds)), frames=\(currentVoiceSessionStats.frameCount), dropped=\(currentVoiceSessionStats.droppedFrames), pcmSamples=\(capturedPCM.count))")
                if !inspectMode {
                    printQualifyProgress()
                }
            case .micOpenError(let code):
                print("[probe] ERROR: 收到 MIC_OPEN_ERROR code=\(code)")
            case .unknown(let opcode, _):
                if inspectMode {
                    print("[probe] ATVV 未知控制包 opcode=0x\(String(format: "%02X", opcode)) len=\(data.count)")
                }
            }
        } else if uuid == ATVVProtocol.audioUUIDString {
            guard isVoiceSessionActive else { return }
            currentVoiceSessionStats.packetCount += 1
            if currentVoiceSessionStats.firstPacketLatencyMs == nil {
                currentVoiceSessionStats.firstPacketLatencyMs = (CFAbsoluteTimeGetCurrent() - voiceStartedAt) * 1000.0
            }
            let frames = assembler.appendChunk(data)
            for frame in frames {
                capturedPCM.append(contentsOf: frame.samples)
            }
            currentVoiceSessionStats.frameCount = assembler.decodedFrameCount
            currentVoiceSessionStats.droppedFrames = assembler.totalDroppedFrames
            currentVoiceSessionStats.measuredDurationSeconds += Double(frames.reduce(0) { $0 + $1.samples.count }) / Double(max(1, currentSampleRate))
            if (inspectMode || currentVoiceSessionUsedNegotiatedCaps),
               currentVoiceSessionStats.measuredDurationSeconds >= voiceStats.measuredDurationSeconds {
                voiceStats = currentVoiceSessionStats
                bestVoicePCM = capturedPCM
                bestVoiceSampleRate = currentSampleRate
            }
        }
    }
}

@main
enum VibeRemoteProbeCLI {
    static func main() {
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            printUsage()
            exit(1)
        }
        switch args[1] {
        case "inspect":
            var source: InputSourceKind = .iohid
            var seconds = 15.0
            var saveWav: String?
            var i = 2
            while i < args.count {
                switch args[i] {
                case "--source":
                    if i + 1 < args.count, let s = InputSourceKind(rawValue: args[i + 1]) { source = s }
                    i += 2
                case "--seconds":
                    if i + 1 < args.count, let s = Double(args[i + 1]) { seconds = s }
                    i += 2
                case "--save-wav":
                    if i + 1 < args.count { saveWav = args[i + 1] }
                    i += 2
                default:
                    i += 1
                }
            }
            let runner = ProbeRunner(
                source: source,
                buttonTrials: 20,
                voiceSeconds: 5.0,
                jsonOutPath: nil,
                inspectMode: true,
                inspectSeconds: seconds,
                saveWavPath: saveWav
            )
            exit(runner.runInspect())

        case "qualify":
            var source: InputSourceKind = .iohid
            var trials = 3
            var voiceSeconds = 5.0
            var jsonOut: String?
            var saveWav: String?
            var i = 2
            while i < args.count {
                switch args[i] {
                case "--source":
                    if i + 1 < args.count, let s = InputSourceKind(rawValue: args[i + 1]) { source = s }
                    i += 2
                case "--button-trials":
                    if i + 1 < args.count, let n = Int(args[i + 1]) { trials = n }
                    i += 2
                case "--voice-seconds":
                    if i + 1 < args.count, let s = Double(args[i + 1]) { voiceSeconds = s }
                    i += 2
                case "--json":
                    if i + 1 < args.count { jsonOut = args[i + 1] }
                    i += 2
                case "--save-wav":
                    if i + 1 < args.count { saveWav = args[i + 1] }
                    i += 2
                case "--no-output":
                    i += 1
                default:
                    i += 1
                }
            }
            let runner = ProbeRunner(source: source, buttonTrials: trials, voiceSeconds: voiceSeconds, jsonOutPath: jsonOut, saveWavPath: saveWav)
            exit(runner.runQualify())

        case "validate":
            guard args.count >= 3 else {
                printUsage()
                exit(1)
            }
            let path = args[2]
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let report = try? JSONDecoder().decode(QualificationReport.self, from: data) else {
                print("{\"valid\":false,\"error\":\"invalid_json\"}")
                exit(2)
            }
            let result = QualificationReport.validate(report)
            let out: [String: Any] = [
                "valid": result.passedFullQualification,
                "tier": result.tier.rawValue,
                "failures": result.failures
            ]
            if let d = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted]),
               let s = String(data: d, encoding: .utf8) {
                print(s)
            }
            exit(result.passedFullQualification ? 0 : 2)

        case "replay-log":
            guard args.count >= 4 else {
                printUsage()
                exit(1)
            }
            let uuid = args[2]
            let path = args[3]
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                print("Cannot read file: \(path)")
                exit(1)
            }
            let parser = BTLEServerLogParser(enrolledPeripheralUUID: uuid)
            var count = 0
            for line in text.split(separator: "\n") {
                if let ev = parser.ingestNDJSONLine(String(line)) {
                    print(ev)
                    count += 1
                }
            }
            print("Replayed events: \(count)")

        default:
            printUsage()
            exit(1)
        }
    }

    private static func printUsage() {
        print("""
        Usage:
          vibe-remote-probe inspect --seconds 15 [--source <iohid|btle-log>] [--save-wav <path>]
            (Note: `inspect --source btle-log` without `--save-wav` is passive log-only and does not observe ATVV voice.)
          vibe-remote-probe qualify --no-output --source <iohid|btle-log> [--button-trials 3] [--voice-seconds 5] [--save-wav <path>] --json <path>
          vibe-remote-probe validate <qualification-json-path>
          vibe-remote-probe replay-log <peripheral-uuid> <ndjson-file>
        """)
    }
}
