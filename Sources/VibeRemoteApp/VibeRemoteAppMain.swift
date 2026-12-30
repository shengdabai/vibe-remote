import AppKit
import Foundation
import VibeRemoteCore

public final class VibeRemoteAppDelegate: NSObject,
    NSApplicationDelegate,
    BluetoothATVVDelegate,
    HIDInputMonitorDelegate,
    BTLEServerLogMonitorDelegate,
    ApprovalIPCServerDelegate
{
    private var statusItem: NSStatusItem?
    private let bleManager = BluetoothATVVManager()
    private let hidMonitor = HIDInputMonitor()
    private let logMonitor = BTLEServerLogMonitor()
    private let asrClient = ASRWorkerClient()
    private let injector = TextInjector()
    private let ipcServer = ApprovalIPCServer()
    // Delivery records a complete command frame sent to the separate home daemon.
    private var remoteVoiceRequests: [UUID: HomeVoiceDelivery] = [:]
    private var remoteVoiceLogGenerations: [UUID: UInt64] = [:]
    private let homeVoice = HomeVoiceClient()
    private let codexVoice = CodexVoiceClient()
    private let deviceControl = DeviceControlClient()
    private let hud = HUDPanelController()

    private let policy = ActionPolicyEngine()
    private lazy var gestureFSM = GestureStateMachine()

    private var activeSource: InputSourceKind = .iohid
    private var enrolledPeripheralUUID: String?
    private var statusText: String = "等待蓝牙连接"
    private var batteryLevel: Int?
    private var lastQualificationPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.cache/vibe-remote/qualification.json"
    }
    private static let preToolUsePrefKey = "VibeRemotePreToolUseApprovalEnabled"
    private static let allowAllApprovalsPrefKey = "VibeRemoteAllowAllApprovals"
    private static let strictSafetyPrefKey = "VibeRemoteStrictSafetyMode"
    private static let workModePrefKey = "VibeRemoteWorkMode"
    private static let dictationPolishPrefKey = "VibeRemoteDictationPolishEnabled"
    private static let powerButtonControlsDevicePrefKey = "VibeRemotePowerButtonControlsDevice"
    private var dictationPolishEnabled: Bool = true
    private var activePolishSessionID: String?
    private var approvalHookModes: [String: String] = [:]
    // Option mode holds the real AX element focused when it began. A fingerprint can match two controls.
    private static let optionPinKey = "tui-option"
    private var optionModePinned = false
    private var tickTimer: Timer?
    private var focusObserver: NSObjectProtocol?
    private var lastPersistedWorkMode: RemoteWorkMode = .auto
    private var lastVoiceEvent: String = "none"
    private var tickCount: Int = 0
    private var activeVoiceSessionIDForInsert: String?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let isBackgroundLaunch = CommandLine.arguments.contains("--background")
        ipcServer.delegate = self
        guard ipcServer.start() else {
            if !isBackgroundLaunch {
                _ = ApprovalIPCServer.sendControlPing(op: "reopen")
            }
            NSApp.terminate(nil)
            return
        }

        let initialPreToolUse = UserDefaults.standard.object(forKey: Self.preToolUsePrefKey) as? Bool ?? true
        _ = policy.setPreToolUseApprovalEnabled(initialPreToolUse)
        let initialAllowAll = UserDefaults.standard.object(forKey: Self.allowAllApprovalsPrefKey) as? Bool ?? true
        policy.allowAllRemoteApprovals = initialAllowAll
        let envStrictSafety = ProcessInfo.processInfo.environment["VIBE_REMOTE_STRICT_SAFETY"] == "1"
        let envLockGesture = ProcessInfo.processInfo.environment["VIBE_REMOTE_ENABLE_LOCK_GESTURE"] == "1"
        let savedStrictSafety = UserDefaults.standard.object(forKey: Self.strictSafetyPrefKey) as? Bool ?? false
        policy.strictSafetyMode = envStrictSafety || savedStrictSafety
        policy.remoteLockGestureEnabled = envLockGesture || policy.strictSafetyMode
        policy.deviceControlAvailable = true
        let envPowerDevice = ProcessInfo.processInfo.environment["VIBE_REMOTE_POWER_BUTTON_CONTROLS_DEVICE"] == "1"
        let savedPowerDevice = UserDefaults.standard.object(forKey: Self.powerButtonControlsDevicePrefKey) as? Bool ?? false
        policy.powerButtonControlsDevice = envPowerDevice || savedPowerDevice
        policy.allowPowerButtonFarFieldToggle = false
        let savedWorkModeRaw = UserDefaults.standard.string(forKey: Self.workModePrefKey)
        let initialWorkMode = RemoteWorkMode.explicitPreference(savedWorkModeRaw)
        policy.workMode = initialWorkMode
        lastPersistedWorkMode = initialWorkMode
        dictationPolishEnabled = UserDefaults.standard.object(forKey: Self.dictationPolishPrefKey) as? Bool ?? true
        loadQualificationIfPresent()
        policy.homeVoiceAvailable = homeVoice.isSocketPresentAndOwned()
        policy.accessibilityTrusted = injector.hasAccessibilityPermission(prompt: false)
        setupMenuBar()

        bleManager.delegate = self
        injector.onUnobservedPaste = { [weak self] target, text in
            guard let self else { return }
            self.logEvent("pasteUnobserved target=\(target.bundleID) len=\(text.count) clipboard_preserved=true")
            if case .approval = self.policy.overlay { return }
            self.hud.refresh(policy: self.policy, toast: "⚠️ 目标未接收粘贴，文本已保留在剪贴板（按 ⌘V 粘贴）")
        }
        bleManager.onBLELinkDownOnQueue = { [weak self] in
            guard let self else { return }
            if let stoppedGen = self.logMonitor.stopForDisconnect() {
                DispatchQueue.main.async { [weak self] in
                    self?.cancelLogOriginatedWork(through: stoppedGen)
                }
            }
        }
        hidMonitor.delegate = self
        logMonitor.delegate = self

        startNativeHIDMonitorIfQualified()
        startBLEManagerIfATVVLockAvailable()
        logEvent("startup tier=\(policy.qualificationTier.rawValue) workMode=\(policy.workMode.rawValue) aiBackend=\(shouldUseCodexAsDefaultAI ? "codex" : "homevoice") homeVoice=\(policy.homeVoiceAvailable) ax=\(policy.accessibilityTrusted)")

        focusObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncForegroundTarget()
        }

        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.onTick()
        }
        syncForegroundTarget()
        if !isBackgroundLaunch {
            showStatusHUD(prefix: "VibeRemote 已启动")
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showStatusHUD(prefix: "VibeRemote 运行中")
        return true
    }

    private func showStatusHUD(prefix: String) {
        let axOK = injector.hasAccessibilityPermission(prompt: false)
        hud.refresh(
            policy: policy,
            toast: "\(prefix) · 验收：\(policy.qualificationTier.rawValue) · 辅助功能：\(axOK ? "已授权" : "未授权") · 顶部菜单栏 🎙"
        )
    }

    public func applicationWillTerminate(_ notification: Notification) {
        tickTimer?.invalidate()
        if let obs = focusObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        ipcServer.stop()
        codexVoice.cancelPendingAsks()
        let stoppedGen = logMonitor.stop()
        cancelLogOriginatedWork(through: stoppedGen)
        hidMonitor.stop()
        bleManager.stopSyncAndReleaseSessionLock()
        bleHasSessionLock = false
        pendingBLEStartRetry = false
        asrClient.stop()
    }

    private var logQualification: QualificationReport?
    private var logProfileCheckGeneration: UInt64 = 0
    private var logOptInEpoch: UInt64 = 0
    private var inFlightProfileCheckKey: (bleGen: UInt64, optInEpoch: UInt64)?
    private var deniedProfileCheckKey: (bleGen: UInt64, optInEpoch: UInt64)?
    private var pendingNativeHIDRetry = false
    private var bleHasSessionLock = false
    private var pendingBLEStartRetry = false

    private func scheduleAsyncLogMonitorStart(bleGen: UInt64, uuid: String) {
        let key = (bleGen: bleGen, optInEpoch: logOptInEpoch)
        if let inflight = inFlightProfileCheckKey, inflight == key { return }
        if let denied = deniedProfileCheckKey, denied == key { return }
        inFlightProfileCheckKey = key
        logProfileCheckGeneration &+= 1
        let checkGen = logProfileCheckGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let installed = BTLEServerLogMonitor.isLoggingProfileInstalled()
            DispatchQueue.main.async {
                guard let self, self.logProfileCheckGeneration == checkGen else { return }
                self.inFlightProfileCheckKey = nil
                guard self.policy.logRecoveryLayerBOptIn,
                      let report = self.logQualification else {
                    self.policy.qualificationTier = .voiceOnly
                    self.rebuildMenu()
                    return
                }
                guard installed else {
                    self.deniedProfileCheckKey = key
                    self.policy.qualificationTier = .voiceOnly
                    self.rebuildMenu()
                    return
                }
                let os = ProcessInfo.processInfo.operatingSystemVersionString
                let started = self.bleManager.performIfConnected(expectedGeneration: bleGen) { live in
                    guard report.matchesLogReplayEnvironment(osVersion: os, live: live),
                          live.peripheralUUID == uuid else {
                        return false
                    }
                    if !self.logMonitor.isRunning {
                        return self.logMonitor.start(enrolledPeripheralUUID: uuid, preverifiedProfileInstalled: true)
                    }
                    return true
                }
                if started {
                    self.clearLogSourceHoldState()
                    self.policy.qualificationTier = self.logMonitor.isRunning ? .logCompatibility : .voiceOnly
                } else {
                    self.policy.qualificationTier = .voiceOnly
                }
                self.rebuildMenu()
            }
        }
    }

    private func startBLEManagerIfATVVLockAvailable() {
        if !bleHasSessionLock {
            guard let lock = HIDObservationLock.acquireATVVSession() else {
                pendingBLEStartRetry = true
                statusText = "等待探针释放蓝牙语音会话锁…"
                return
            }
            bleHasSessionLock = true
            pendingBLEStartRetry = false
            bleManager.start(sessionLock: lock)
            return
        }
        pendingBLEStartRetry = false
        bleManager.start()
    }

    private func cancelLogOriginatedWork(through maxGeneration: UInt64) {
        clearLogSourceHoldState()
        guard maxGeneration > 0 else { return }
        deviceControl.cancelLogWork(through: maxGeneration)
        codexVoice.cancelLogWork(through: maxGeneration)
        let logVoiceIDs = remoteVoiceLogGenerations.compactMap { (id, gen) -> UUID? in
            gen <= maxGeneration ? id : nil
        }
        for id in logVoiceIDs {
            remoteVoiceRequests.removeValue(forKey: id)
            remoteVoiceLogGenerations.removeValue(forKey: id)
        }
        if !logVoiceIDs.isEmpty {
            homeVoice.cancelLogWork(through: maxGeneration)
        }
    }

    private func refreshLogMonitor() {
        guard let report = logQualification else { return }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        if policy.logRecoveryLayerBOptIn,
           let (live, bleGen) = bleManager.connectedFingerprintWithGeneration(),
           report.matchesLogReplayEnvironment(osVersion: os, live: live),
           let uuid = live.peripheralUUID {
            if logMonitor.isRunning {
                policy.qualificationTier = .logCompatibility
                return
            }
            policy.qualificationTier = .voiceOnly
            scheduleAsyncLogMonitorStart(bleGen: bleGen, uuid: uuid)
        } else {
            logProfileCheckGeneration &+= 1
            inFlightProfileCheckKey = nil
            _ = logMonitor.stopForDisconnect()
            cancelLogOriginatedWork(through: logMonitor.lastStoppedGeneration)
            policy.qualificationTier = .voiceOnly
        }
    }

    private func loadQualificationIfPresent() {
        logQualification = nil
        logProfileCheckGeneration &+= 1
        inFlightProfileCheckKey = nil
        deniedProfileCheckKey = nil
        pendingNativeHIDRetry = false
        if logMonitor.isRunning {
            let stoppedGen = logMonitor.stop()
            cancelLogOriginatedWork(through: stoppedGen)
        }
        let url = URL(fileURLWithPath: lastQualificationPath)
        guard let data = try? Data(contentsOf: url),
              let report = try? JSONDecoder().decode(QualificationReport.self, from: data) else {
            policy.qualificationTier = .notQualified
            enrolledPeripheralUUID = nil
            hidMonitor.enrolledLocationID = nil
            bleManager.configure(targetPeripheralUUID: nil)
            return
        }
        let validation = QualificationReport.validate(report)
        if validation.tier == .logCompatibility {
            logQualification = report
            policy.qualificationTier = .voiceOnly
        } else {
            policy.qualificationTier = validation.tier
        }
        if validation.passedFullQualification {
            enrolledPeripheralUUID = report.fingerprint.peripheralUUID
            hidMonitor.enrolledLocationID = (validation.tier == .native) ? report.fingerprint.hidLocationID : nil
            bleManager.configure(targetPeripheralUUID: report.fingerprint.peripheralUUID)
        } else {
            enrolledPeripheralUUID = (validation.tier == .voiceOnly) ? report.fingerprint.peripheralUUID : nil
            hidMonitor.enrolledLocationID = nil
            bleManager.configure(targetPeripheralUUID: enrolledPeripheralUUID)
        }
        refreshLogMonitor()
    }

    private func startNativeHIDMonitorIfQualified() {
        guard policy.qualificationTier == .native else { return }
        if !hidMonitor.start() || !hidMonitor.isSeizeRequested {
            hidMonitor.stop()
            policy.qualificationTier = .voiceOnly
            pendingNativeHIDRetry = (hidMonitor.enrolledLocationID != nil)
            hud.refresh(policy: policy, toast: "未能独占接管 HID，已降级为仅语音模式")
        } else {
            pendingNativeHIDRetry = !hidMonitor.isSeized
        }
    }

    private func retryNativeHIDMonitorIfPending() {
        guard pendingNativeHIDRetry, hidMonitor.enrolledLocationID != nil else {
            return
        }
        if hidMonitor.isSeizeRequested {
            if hidMonitor.isSeized {
                pendingNativeHIDRetry = false
                policy.qualificationTier = .native
                hud.refresh(policy: policy, toast: "✓ 原生 HID 独占接管已恢复")
                rebuildMenu()
            }
            return
        }
        guard policy.qualificationTier == .voiceOnly else { return }
        if hidMonitor.start() && hidMonitor.isSeizeRequested {
            // Keep .voiceOnly until the enrolled device is actually confirmed seized in hidDidMatchDevice.
            if hidMonitor.isSeized {
                pendingNativeHIDRetry = false
                policy.qualificationTier = .native
                hud.refresh(policy: policy, toast: "✓ 原生 HID 独占接管已恢复")
                rebuildMenu()
            }
        } else {
            hidMonitor.stop()
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "🎙"
        statusItem = item
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "状态：\(statusText)", action: nil, keyEquivalent: ""))
        if let batteryLevel {
            menu.addItem(NSMenuItem(title: "遥控器电量：\(batteryLevel)%", action: nil, keyEquivalent: ""))
        }
        menu.addItem(NSMenuItem(title: "验收等级：\(policy.qualificationTier.rawValue)", action: nil, keyEquivalent: ""))
        let hidDesc = hidMonitor.isSeized ? "已独占接管" : (hidMonitor.isSeizeRequested ? "等待遥控器连接" : "未启用")
        menu.addItem(NSMenuItem(title: "HID 接管：\(hidDesc)", action: nil, keyEquivalent: ""))
        policy.homeVoiceAvailable = homeVoice.isSocketPresentAndOwned()
        let aiEngineTitle = shouldUseCodexAsDefaultAI
            ? "AI 引擎：Codex CLI（\(codexVoice.isAvailable ? "已找到 ✓" : "未找到")）"
            : "AI 引擎：家庭语音助理（\(policy.homeVoiceAvailable ? "已连接 ✓" : "未运行")）"
        menu.addItem(NSMenuItem(title: aiEngineTitle, action: nil, keyEquivalent: ""))
        let axOK = injector.hasAccessibilityPermission(prompt: false)
        let permTitle = axOK ? "辅助功能权限：已授权 ✓" : "辅助功能权限：未授权（点击授权）"
        let permItem = NSMenuItem(title: permTitle, action: #selector(checkAccessibility), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)
        menu.addItem(.separator())

        if !policy.armed || policy.strictSafetyMode {
            let armTitle = policy.armed ? "🔒 锁定遥控器" : "🔓 解锁遥控器"
            let armItem = NSMenuItem(title: armTitle, action: #selector(toggleArmed), keyEquivalent: "")
            armItem.target = self
            menu.addItem(armItem)
        }

        let workTitle: String
        switch policy.workMode {
        case .auto, .codingOnly: workTitle = "语音：✍️ 只听写（点击切换问答／控机）"
        case .homeVoice: workTitle = "语音：🗣 问答／控机（点击切换只听写）"
        }
        let workItem = NSMenuItem(title: workTitle, action: #selector(cycleWorkMode), keyEquivalent: "")
        workItem.target = self
        menu.addItem(workItem)
        let polishTitle = dictationPolishEnabled ? "✓ ✨ 听写智能润色（删口语/修术语/优化表达）" : "✨ 听写智能润色（删口语/修术语/优化表达）"
        let polishItem = NSMenuItem(title: polishTitle, action: #selector(toggleDictationPolish), keyEquivalent: "")
        polishItem.target = self
        menu.addItem(polishItem)
        let stopVoice = NSMenuItem(title: "停止当前语音", action: #selector(stopVoiceFromMenu), keyEquivalent: "")
        stopVoice.target = self
        menu.addItem(stopVoice)


        let targetMenuItem = NSMenuItem(title: "🎯 遥控目标：\(policy.activeControlTarget.displayName)", action: nil, keyEquivalent: "")
        let targetSubmenu = NSMenu()
        let controlTargets: [(String, RemoteControlTarget)] = [
            ("本机 Mac（默认）", .localMac),
            ("主力 Android（ADB 遥控）", .device(id: "android_primary", name: "主力 Android", kind: "android")),
            ("备用 Android（ADB 遥控）", .device(id: "android_secondary", name: "备用 Android", kind: "android")),
            ("iPhone（镜像遥控）", .device(id: "iphone", name: "iPhone", kind: "iphone")),
            ("远程 Mac（SSH 遥控）", .device(id: "remote_mac", name: "远程 Mac", kind: "mac")),
        ]
        for (title, tgt) in controlTargets {
            let subItem = NSMenuItem(title: (policy.activeControlTarget == tgt ? "✓ " : "") + title, action: #selector(selectControlTarget(_:)), keyEquivalent: "")
            subItem.target = self
            subItem.representedObject = tgt.id
            targetSubmenu.addItem(subItem)
        }
        targetMenuItem.submenu = targetSubmenu
        menu.addItem(targetMenuItem)

        let modeTitle = policy.micMode == .holdToTalk ? "语音模式：按住说话（切为点按免提）" : "语音模式：点按免提（切为按住说话）"
        let modeItem = NSMenuItem(title: modeTitle, action: #selector(toggleMicMode), keyEquivalent: "")
        modeItem.target = self
        menu.addItem(modeItem)

        let preToolTitle = policy.preToolUseApprovalEnabled ? "✓ 拦截 Antigravity / Cursor 工具前审批（PreToolUse）" : "拦截 Antigravity / Cursor 工具前审批（PreToolUse）"
        let preToolItem = NSMenuItem(title: preToolTitle, action: #selector(togglePreToolUseApproval), keyEquivalent: "")
        preToolItem.target = self
        menu.addItem(preToolItem)

        let allowAllTitle = policy.allowAllRemoteApprovals ? "✓ 遥控直接批准全部终端请求" : "遥控直接批准全部终端请求"
        let allowAllItem = NSMenuItem(title: allowAllTitle, action: #selector(toggleAllowAllApprovals), keyEquivalent: "")
        allowAllItem.target = self
        menu.addItem(allowAllItem)

        let strictTitle = policy.strictSafetyMode ? "✓ 安全限制模式（高危需长按 OK · Mute 长按可锁）" : "安全限制模式（可选：需长按批准/允许锁定）"
        let strictItem = NSMenuItem(title: strictTitle, action: #selector(toggleStrictSafetyMode), keyEquivalent: "")
        strictItem.target = self
        menu.addItem(strictItem)

        let powerGuardTitle = policy.powerButtonControlsDevice
            ? "✓ 允许 Power 键直控空调/电视（仅问答模式 · 5s 冷却）"
            : "Power 键防误触已保护（点此开启直控空调/电视）"
        let powerGuardItem = NSMenuItem(title: powerGuardTitle, action: #selector(togglePowerButtonControlsDevice), keyEquivalent: "")
        powerGuardItem.target = self
        menu.addItem(powerGuardItem)

        let logOptInTitle = policy.logRecoveryLayerBOptIn ? "✓ 已允许日志恢复批次控制交互按键" : "允许日志恢复批次控制交互按键"
        let logItem = NSMenuItem(title: logOptInTitle, action: #selector(toggleLogRecoveryOptIn), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())
        let showHudItem = NSMenuItem(title: "显示状态浮层", action: #selector(showStatusFromMenu), keyEquivalent: "")
        showHudItem.target = self
        menu.addItem(showHudItem)

        let devStatusItem = NSMenuItem(title: "🏠 检查全屋设备状态", action: #selector(checkHomeDevicesStatus), keyEquivalent: "")
        devStatusItem.target = self
        menu.addItem(devStatusItem)

        if shouldUseCodexAsDefaultAI {
            let resetCodexItem = NSMenuItem(title: "🧹 清空 Codex 语音上下文", action: #selector(resetCodexVoiceHistory), keyEquivalent: "")
            resetCodexItem.target = self
            menu.addItem(resetCodexItem)
        }

        let reloadQual = NSMenuItem(title: "重新读取验收报告", action: #selector(reloadQualification), keyEquivalent: "")
        reloadQual.target = self
        menu.addItem(reloadQual)

        let resetVoiceItem = NSMenuItem(title: "重置 ATVV 语音通道", action: #selector(resetVoiceChannel), keyEquivalent: "")
        resetVoiceItem.target = self
        menu.addItem(resetVoiceItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 VibeRemote", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
        if !policy.armed {
            statusItem?.button?.title = "🔒"
        } else if policy.isRecording {
            statusItem?.button?.title = "🔴"
        } else if case .device(_, _, let devKind) = policy.activeControlTarget {
            statusItem?.button?.title = (devKind == "mac") ? "💻" : "📱"
        } else if policy.workMode == .homeVoice {
            statusItem?.button?.title = "🗣"
        } else {
            statusItem?.button?.title = "✍️"
        }
    }

    private static func redactedCommandLabel(_ command: String) -> String {
        let parts = command.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        if parts.count >= 2 {
            return "\(parts[0]):\(parts[1])"
        }
        return "command"
    }

    private func logEvent(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        fputs("[\(ts)] [App] \(message)\n", stderr)
        fflush(stderr)
    }

    private func persistWorkModeIfNeeded() {
        guard policy.workMode != lastPersistedWorkMode else { return }
        lastPersistedWorkMode = policy.workMode
        UserDefaults.standard.set(policy.workMode.rawValue, forKey: Self.workModePrefKey)
    }

    @objc private func toggleArmed() {
        let res = policy.setArmed(!policy.armed)
        applyEffects(res.effects)
        if policy.armed {
            hud.refresh(policy: policy, toast: "🔓 遥控器已解锁")
        }
        rebuildMenu()
    }

    @objc private func toggleMicMode() {
        policy.micMode = (policy.micMode == .holdToTalk) ? .tapToToggle : .holdToTalk
        rebuildMenu()
    }

    @objc private func cycleWorkMode() {
        applyEffects(policy.setWorkMode(policy.workMode.otherExplicitMode).effects)
    }

    @objc private func toggleDictationPolish() {
        dictationPolishEnabled.toggle()
        UserDefaults.standard.set(dictationPolishEnabled, forKey: Self.dictationPolishPrefKey)
        let toast = dictationPolishEnabled
            ? "✓ 已开启听写智能润色（删口语词 · 术语纠错 · 表达优化）"
            : "已切换为离线快速清洗模式（零云端等待）"
        hud.refresh(policy: policy, toast: toast)
        rebuildMenu()
    }

    @objc private func selectControlTarget(_ sender: NSMenuItem) {
        let id = (sender.representedObject as? String) ?? "local"
        let nextTarget: RemoteControlTarget
        switch id {
        case "android_primary": nextTarget = .device(id: "android_primary", name: "主力 Android", kind: "android")
        case "android_secondary": nextTarget = .device(id: "android_secondary", name: "备用 Android", kind: "android")
        case "iphone": nextTarget = .device(id: "iphone", name: "iPhone", kind: "iphone")
        case "remote_mac": nextTarget = .device(id: "remote_mac", name: "远程 Mac", kind: "mac")
        default: nextTarget = .localMac
        }
        applyEffects(policy.setControlTarget(nextTarget).effects)
        rebuildMenu()
    }

    @objc private func toggleLogRecoveryOptIn() {
        policy.logRecoveryLayerBOptIn.toggle()
        logOptInEpoch &+= 1
        inFlightProfileCheckKey = nil
        deniedProfileCheckKey = nil
        if !policy.logRecoveryLayerBOptIn {
            logProfileCheckGeneration &+= 1
            let revokedGen = logMonitor.stopForOptOut()
            cancelLogOriginatedWork(through: revokedGen)
            if logQualification != nil {
                policy.qualificationTier = .voiceOnly
            }
        } else {
            refreshLogMonitor()
        }
        rebuildMenu()
    }

    @objc private func togglePreToolUseApproval() {
        let nextEnabled = !policy.preToolUseApprovalEnabled
        UserDefaults.standard.set(nextEnabled, forKey: Self.preToolUsePrefKey)
        let (withdrawnIDs, res) = policy.setPreToolUseApprovalEnabled(nextEnabled)
        for reqID in withdrawnIDs {
            approvalHookModes.removeValue(forKey: reqID)
            ipcServer.resolveRaw(requestID: reqID, decision: "passthrough")
        }
        applyEffects(res.effects)
        rebuildMenu()
    }

    @objc private func toggleAllowAllApprovals() {
        policy.allowAllRemoteApprovals.toggle()
        UserDefaults.standard.set(policy.allowAllRemoteApprovals, forKey: Self.allowAllApprovalsPrefKey)
        let toast = policy.allowAllRemoteApprovals ? "✓ 已授权遥控直接批准全部终端请求" : "已切换为仅低/中风险可遥控批准"
        hud.refresh(policy: policy, toast: toast)
        rebuildMenu()
    }

    @objc private func toggleStrictSafetyMode() {
        policy.strictSafetyMode.toggle()
        policy.remoteLockGestureEnabled = policy.strictSafetyMode || (ProcessInfo.processInfo.environment["VIBE_REMOTE_ENABLE_LOCK_GESTURE"] == "1")
        UserDefaults.standard.set(policy.strictSafetyMode, forKey: Self.strictSafetyPrefKey)
        if !policy.strictSafetyMode && !policy.armed {
            _ = policy.setArmed(true)
        }
        let toast = policy.strictSafetyMode ? "已开启安全限制模式（高危需长按 OK）" : "已关闭安全限制（家中免锁、单按 OK 直接批准）"
        hud.refresh(policy: policy, toast: toast)
        rebuildMenu()
    }

    @objc private func togglePowerButtonControlsDevice() {
        policy.powerButtonControlsDevice.toggle()
        UserDefaults.standard.set(policy.powerButtonControlsDevice, forKey: Self.powerButtonControlsDevicePrefKey)
        let toast = policy.powerButtonControlsDevice
            ? "已开启 Power 键直控空调/电视（仅问答模式有效，5 秒冷却防抖）"
            : "🛡️ 已开启 Power 键防误触保护（空调/电视请用语音或长按 Input 面板）"
        hud.refresh(policy: policy, toast: toast)
        rebuildMenu()
    }

    @objc private func stopVoiceFromMenu() {
        policy.hasInFlightRemoteVoice = !remoteVoiceRequests.isEmpty || codexVoice.hasActiveWork
        guard policy.canInterruptVoice else {
            hud.refresh(policy: policy, toast: "当前没有进行中的语音请求")
            return
        }
        applyEffects(policy.interruptVoice().effects)
    }

    @objc private func showStatusFromMenu() {
        showStatusHUD(prefix: "VibeRemote 运行中")
    }

    private var shouldUseCodexAsDefaultAI: Bool {
        let override = ProcessInfo.processInfo.environment["VIBE_REMOTE_AI_BACKEND"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return override != "homevoice"
    }

    @objc private func resetCodexVoiceHistory() {
        codexVoice.resetConversation { [weak self] _, speech in
            guard let self else { return }
            self.hud.refresh(policy: self.policy, toast: "🧹 \(speech)")
        }
    }

    @objc private func checkHomeDevicesStatus() {
        hud.refresh(policy: policy, toast: "正在检测电视 / 屏幕 / 远程 Mac / IR 桥…")
        deviceControl.fetchStatus { [weak self] summary in
            guard let self else { return }
            self.logEvent("deviceStatus \(summary)")
            self.hud.refresh(policy: self.policy, toast: summary)
        }
    }

    @objc private func checkAccessibility() {
        let trusted = injector.hasAccessibilityPermission(prompt: true)
        if !trusted {
            logEvent("accessibility check trusted=false opened_settings=true")
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            hud.refresh(policy: policy, toast: "若开关已打开仍未授权：请选中 VibeRemote 点底部「-」移除，再用「+」重新添加 ~/Applications/VibeRemote.app")
        }
        rebuildMenu()
    }

    @objc private func reloadQualification() {
        hidMonitor.stop()
        let stoppedGen = logMonitor.stop()
        cancelLogOriginatedWork(through: stoppedGen)
        bleManager.stop(releaseSessionLock: false)
        let resetRes = policy.invalidateInputStateOnEnrollmentChange()
        applyEffects(resetRes.effects)
        batteryLevel = nil
        statusText = "正在重新读取验收报告…"
        loadQualificationIfPresent()
        startNativeHIDMonitorIfQualified()
        startBLEManagerIfATVVLockAvailable()
        rebuildMenu()
    }

    @objc private func resetVoiceChannel() {
        bleManager.resetVoiceChannel()
        hud.refresh(policy: policy, toast: "已重置 ATVV 语音通道")
        rebuildMenu()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func syncForegroundTarget() {
        let prevAx = policy.accessibilityTrusted
        let curAx = injector.hasAccessibilityPermission(prompt: false)
        policy.accessibilityTrusted = curAx
        if curAx != prevAx {
            logEvent("accessibility changed \(prevAx) -> \(curAx)")
            rebuildMenu()
            if curAx {
                injector.resetManualAXCache()
                hud.refresh(policy: policy, toast: "✓ 辅助功能权限已生效")
            }
        }
        let sec = injector.isSecureInputActive()
        if sec != policy.secureInputActive {
            let secRes = policy.setSecureInput(sec)
            applyEffects(secRes.effects)
        }
        let (target, running) = injector.captureCurrentTarget()
        let res = policy.updateTarget(target, runningBundleIDs: running)
        if !policy.hasActiveDirectConfirmHold {
            injector.unpinElement(forKey: "direct-ok")
        }
        if !res.effects.isEmpty {
            applyEffects(res.effects)
        }
    }

    private func syncGestureRepeatEnabled() {
        gestureFSM.repeatEnabled = (policy.overlay == .none && !policy.tuiArrowMode && (policy.workMode != .homeVoice || policy.activeControlTarget != .localMac))
    }

    private func onTick() {
        tickCount &+= 1
        if tickCount % 10 == 0 {
            syncForegroundTarget()
        }
        if tickCount % 40 == 0 {
            retryNativeHIDMonitorIfPending()
            if pendingBLEStartRetry {
                startBLEManagerIfATVVLockAvailable()
            }
        }
        // Always expire stale modes BEFORE routing gesture ticks
        let policyRes = policy.tick()
        applyEffects(policyRes.effects)
        syncGestureRepeatEnabled()
        let logTier = policy.qualificationTier == .logCompatibility
        let logGeneration = logTier ? logMonitor.activeGeneration : nil
        if logTier && logGeneration == nil { clearLogSourceHoldState() }
        let gestureEvents = gestureFSM.tick()
        let gate = makeLogGestureGate()
        var logInvalidated = false
        for ev in gestureEvents {
            syncInFlightRemoteVoiceState()
            if ev.source == .btleServerLog {
                if logInvalidated { continue }
                guard let effects = gate.dispatch(ev, isLogTier: logTier, expectedGeneration: logGeneration, commit: evaluateGestureWithPin) else {
                    logInvalidated = true
                    continue
                }
                commitGestureEffects(effects, logGeneration: logGeneration)
                continue
            }
            handleGestureWithPin(ev)
        }
        if case .approval(let req) = policy.overlay {
            let rem = max(0, Int(ceil(req.expiresAt - ProcessInfo.processInfo.systemUptime)))
            if hud.model.approvalRemainingSeconds != rem {
                hud.model.approvalRemainingSeconds = rem
            }
        }
    }

    private func applyEffects(_ effects: [PolicyEffect], logGeneration: UInt64? = nil, explicitCodexPrompt: String? = nil) {
        var latestToast: String?
        var shouldUpdateHUD = false
        var suppressedOptimisticToastPrefix: String?
        var suppressVoiceOptionToast = false
        func logStillActive() -> Bool {
            guard let logGeneration else { return true }
            if policy.qualificationTier == .logCompatibility && logMonitor.isActive(generation: logGeneration) {
                return true
            }
            clearLogSourceHoldState()
            return false
        }
        @Sendable func runLogGated(_ body: () -> Void) -> Bool {
            guard let logGeneration else {
                body()
                return true
            }
            guard policy.qualificationTier == .logCompatibility,
                  logMonitor.performIfActive(expectedGeneration: logGeneration, body) != nil else {
                clearLogSourceHoldState()
                return false
            }
            return true
        }
        func makeLogLaunchGate() -> (@Sendable (@escaping () -> Bool) -> Bool)? {
            guard let logGeneration else { return nil }
            let monitor = self.logMonitor
            return { launch in
                monitor.performIfActive(expectedGeneration: logGeneration, launch) ?? false
            }
        }
        func makeLogWriteGate() -> (@Sendable (@escaping () -> Int) -> Int?)? {
            guard let logGeneration else { return nil }
            let monitor = self.logMonitor
            return { write in
                monitor.performIfActive(expectedGeneration: logGeneration, write)
            }
        }
        @Sendable func isLogResultStillValid() -> Bool {
            guard let logGeneration else { return true }
            return self.policy.qualificationTier == .logCompatibility && self.logMonitor.isActive(generation: logGeneration)
        }
        for eff in effects {
            switch eff {
            case .invalidateActiveGestures:
                gestureFSM.invalidateActiveGestures()
            case .startVoiceCapture:
                asrClient.warmup()
            case .stopVoiceCapture(let cancel):
                bleManager.closeVoiceFromHost(cancel: cancel)
            case .showToast(let msg):
                if let prefix = suppressedOptimisticToastPrefix, msg.hasPrefix(prefix) {
                    continue
                }
                if suppressVoiceOptionToast && (msg.hasPrefix("🎯") || msg.hasPrefix("Esc")) {
                    continue
                }
                latestToast = msg
                shouldUpdateHUD = true
            case .updateHUD:
                shouldUpdateHUD = true
            case .resolveApproval(let requestID, let decision):
                let hookMode = approvalHookModes.removeValue(forKey: requestID)
                logEvent("resolveApproval requestID=\(requestID) decision=\(decision.rawValue) hookMode=\(hookMode ?? "unknown")")
                let downgraded = (decision == .allow && hookMode == "pre_tool_use" && !policy.preToolUseApprovalEnabled)
                let ipcCompletion: (Bool) -> Void = { [weak self] ok in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.logEvent("resolveApprovalResult requestID=\(requestID) decision=\(downgraded ? "passthrough" : decision.rawValue) ok=\(ok)")
                        guard self.policy.armed && !self.policy.secureInputActive && self.policy.currentTarget?.isSecureField != true else {
                            return
                        }
                        let toast: String
                        if !ok {
                            toast = "⚠️ 审批连接已断开或发送失败，请回原客户端确认"
                        } else if downgraded {
                            toast = "已交还终端；请确认焦点在原会话后手动选择"
                        } else if decision == .allow {
                            toast = "✓ 已批准请求"
                        } else {
                            toast = "✕ 已拒绝请求"
                        }
                        self.hud.refresh(policy: self.policy, toast: toast)
                        self.rebuildMenu()
                    }
                }
                if downgraded {
                    ipcServer.resolveRaw(requestID: requestID, decision: "passthrough", completion: ipcCompletion)
                } else {
                    ipcServer.resolve(requestID: requestID, decision: decision, completion: ipcCompletion)
                }
            case .resolveApprovalWithMessage(let requestID, let decision, let message):
                let hookMode = approvalHookModes.removeValue(forKey: requestID)
                logEvent("resolveApprovalWithMessage requestID=\(requestID) decision=\(decision.rawValue) msgLen=\(message.count) hookMode=\(hookMode ?? "unknown")")
                ipcServer.resolve(requestID: requestID, decision: decision, message: message) { [weak self] ok in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.logEvent("resolveApprovalWithMessageResult requestID=\(requestID) ok=\(ok)")
                        guard self.policy.armed && !self.policy.secureInputActive && self.policy.currentTarget?.isSecureField != true else {
                            return
                        }
                        let toast = ok
                            ? "🗣️ 已发送语音决策：\(String(message.prefix(40)))"
                            : "⚠️ 审批连接已断开或发送失败，请回原客户端确认"
                        self.hud.refresh(policy: self.policy, toast: toast)
                        self.rebuildMenu()
                    }
                }
            case .passthroughApproval(let requestID):
                approvalHookModes.removeValue(forKey: requestID)
                logEvent("passthroughApproval requestID=\(requestID)")
                ipcServer.resolveRaw(requestID: requestID, decision: "passthrough") { [weak self] ok in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.logEvent("passthroughApprovalResult requestID=\(requestID) ok=\(ok)")
                        guard self.policy.armed && !self.policy.secureInputActive && self.policy.currentTarget?.isSecureField != true else {
                            return
                        }
                        let toast = ok
                            ? "已交还终端；请确认焦点在原会话后按 ←/→ 或手动选择"
                            : "⚠️ 审批连接已断开或发送失败，请回原客户端确认"
                        self.hud.refresh(policy: self.policy, toast: toast)
                        self.rebuildMenu()
                    }
                }
            case .insertDraft(let token, let text, let target):
                guard logStillActive() else { break }
                let profile = policy.catalog[target.bundleID]
                let allowUniversal = (policy.workMode == .codingOnly)
                let role = target.focusedElementFingerprint.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
                guard target.isEditableTextFocus || target.isTerminalInput || allowUniversal else {
                    let copied = injector.preserveTextOnClipboard(text)
                    logEvent("insertDraft target=\(target.bundleID) role=\(role) editable=\(target.isEditableTextFocus) outcome=non_editable_copied copied=\(copied) len=\(text.count)")
                    let confirm = policy.confirmDraftInserted(
                        token: token,
                        verifiedAXInsertion: false,
                        pastedUnconfirmed: false,
                        copiedToClipboard: copied
                    )
                    applyEffects(confirm.effects, logGeneration: logGeneration)
                    continue
                }
                var outcome: DraftInsertionOutcome = .failed
                guard runLogGated({
                    outcome = injector.insertDraft(
                        text,
                        expectedTarget: target,
                        profile: profile,
                        pinKey: activeVoiceSessionIDForInsert,
                        saveDraftPinKey: token,
                        allowUniversalPaste: allowUniversal
                    )
                }) else { break }
                logEvent("insertDraft target=\(target.bundleID) role=\(role) editable=\(target.isEditableTextFocus) outcome=\(outcome.rawValue) len=\(text.count)")
                let confirm = policy.confirmDraftInserted(
                    token: token,
                    verifiedAXInsertion: outcome == .confirmedAX,
                    pastedUnconfirmed: outcome == .pastedUnconfirmed,
                    copiedToClipboard: outcome == .copiedToClipboard || outcome == .pastedUnconfirmed
                )
                applyEffects(confirm.effects, logGeneration: logGeneration)
            case .preserveClipboard(let text, let toast):
                guard logStillActive() else { break }
                let copied = injector.preserveTextOnClipboard(text)
                logEvent("preserveClipboard copied=\(copied) len=\(text.count)")
                latestToast = copied ? toast : "⚠️ 写入失败且剪贴板不可用"
                shouldUpdateHUD = true
            case .sendConfirmReturn(let target):
                guard logStillActive() else { break }
                let pinKey = activeVoiceSessionIDForInsert ?? "direct-ok"
                // Checked here and again at the last moment before the key; consumed only afterwards.
                let pinOK = injector.verifyPinnedElement(forKey: pinKey, expectedTarget: target, consume: false)
                // In option mode the confirmation must also land on the control the mode began on.
                let optionKey = optionModePinned ? Self.optionPinKey : nil
                var ok = false
                let ran = runLogGated({
                    ok = pinOK && injector.execute(eff, catalog: policy.catalog, pinnedKey: optionKey, extraPins: [pinKey])
                })
                injector.unpinElement(forKey: pinKey)
                if !ran { break }
                logEvent("sendConfirmReturn target=\(target.bundleID) pid=\(target.pid) pinOK=\(pinOK) ok=\(ok)")
                let name = policy.catalog[target.bundleID]?.displayName ?? (target.appDisplayName.isEmpty ? target.bundleID : target.appDisplayName)
                latestToast = ok
                    ? "⏎ 已批准确认 → \(name)"
                    : "⚠️ 目标控件已变化或无法绑定，已取消批准确认"
                shouldUpdateHUD = true
            case .sendReturn(let target):
                guard logStillActive() else { break }
                let name = policy.catalog[target.bundleID]?.displayName ?? (target.appDisplayName.isEmpty ? target.bundleID : target.appDisplayName)
                if let draftTok = policy.consumeLastCommittedDraftToken() {
                    var ok = false
                    guard runLogGated({ ok = injector.executeDraftReturn(target: target, draftToken: draftTok) }) else { break }
                    logEvent("sendDraftReturn target=\(target.bundleID) ok=\(ok)")
                    latestToast = ok
                        ? "⏎ 已发送 → \(name)"
                        : "⚠️ 输入框焦点已变化，已取消发送回车"
                    shouldUpdateHUD = true
                } else {
                    let pinOK = !optionModePinned
                        || injector.verifyPinnedElement(forKey: Self.optionPinKey, expectedTarget: target, consume: false)
                    var ok = false
                    guard runLogGated({
                        ok = pinOK && injector.execute(eff, catalog: policy.catalog,
                                                       pinnedKey: optionModePinned ? Self.optionPinKey : nil)
                    }) else { break }
                    logEvent("sendReturn target=\(target.bundleID) optionPinOK=\(pinOK) ok=\(ok)")
                    latestToast = ok
                        ? "⏎ 已确认 → \(name)"
                        : "⚠️ 目标焦点不可核验，已取消发送回车"
                    shouldUpdateHUD = true
                }
            case .sendCtrlC(let target):
                guard logStillActive() else { break }
                var ok = false
                guard runLogGated({ ok = injector.execute(eff, catalog: policy.catalog) }) else { break }
                logEvent("sendCtrlC target=\(target.bundleID) pid=\(target.pid) ok=\(ok)")
                if !ok {
                    suppressedOptimisticToastPrefix = "⌃C 中断"
                    latestToast = "⚠️ 目标焦点不可核验，已取消发送 Ctrl+C"
                    shouldUpdateHUD = true
                }
            case .sendEscape(let target), .arrowKey(_, let target), .navKey(_, let target):
                guard logStillActive() else { break }
                if let voiceSID = activeVoiceSessionIDForInsert,
                   !injector.verifyPinnedElement(forKey: voiceSID, expectedTarget: target, consume: false) {
                    logEvent("voice option skipped due to pinned AX element mismatch target=\(target.bundleID)")
                    suppressVoiceOptionToast = true
                    latestToast = "⚠️ 目标控件已变化或无法绑定，已取消语音选项操作"
                    shouldUpdateHUD = true
                    continue
                }
                if optionModePinned,
                   !injector.verifyPinnedElement(forKey: Self.optionPinKey, expectedTarget: target, consume: false) {
                    logEvent("option key skipped: focused control is not the one option mode began on target=\(target.bundleID)")
                    suppressVoiceOptionToast = true
                    latestToast = "⚠️ 焦点控件已变化，按键未发送，请重新进入选项模式"
                    shouldUpdateHUD = true
                    continue
                }
                var sent = false
                guard runLogGated({
                    sent = injector.execute(eff, catalog: policy.catalog,
                                            pinnedKey: optionModePinned ? Self.optionPinKey : nil,
                                            extraPins: activeVoiceSessionIDForInsert.map { [$0] } ?? [])
                }) else { break }
                if !sent {
                    // Report the real result: the toast that follows must not claim the key went out.
                    logEvent("option key not sent target=\(target.bundleID) pid=\(target.pid)")
                    suppressVoiceOptionToast = true
                    latestToast = "⚠️ 目标焦点不可核验，按键未发送"
                    shouldUpdateHUD = true
                }
            case .scroll, .switchApp:
                guard logStillActive() else { break }
                _ = runLogGated { _ = injector.execute(eff, catalog: policy.catalog) }
            case .cancelPendingHomeVoice:
                remoteVoiceRequests.removeAll()
                remoteVoiceLogGenerations.removeAll()
                homeVoice.cancelPendingAsks()
                clearPendingPolishSession()
                codexVoice.cancelPendingAsks()
            case .interruptRemoteVoice(let resetASR):
                if resetASR { asrClient.stop() }
                homeVoice.cancelPendingAsks(voiceOnly: true)
                let wasHomeBackend = remoteVoiceRequests.values.contains { $0.wasSent }
                remoteVoiceRequests.removeAll()
                remoteVoiceLogGenerations.removeAll()
                clearPendingPolishSession()
                codexVoice.cancelPendingAsks()
                deviceControl.invalidateVoiceWork()
                latestToast = wasHomeBackend
                    ? "⚠️ 已丢弃本机回复；家庭语音服务不支持停止正在执行的指令"
                    : "⏹ 已请求停止语音；已经完成的动作不会撤销"
                shouldUpdateHUD = true
            case .cancelPendingDeviceControl:
                deviceControl.invalidatePendingWork()
            case .deviceControl(let command, let title):
                guard logStillActive() else { break }
                let capturedGen = policy.targetGeneration
                if command.hasPrefix("iphone:") {
                    let op = String(command.dropFirst("iphone:".count))
                    let fastOps = Set(["up", "down", "left", "right", "scroll_up", "scroll_down", "swipe_left", "swipe_right", "tap", "ok", "home", "recents", "spotlight", "back"])
                    if fastOps.contains(op) {
                        let ok = injector.executeIPhoneMirrorGesture(
                            op: op,
                            shouldAbort: { [weak self] in
                                guard let self else { return true }
                                if let logGeneration,
                                   (self.policy.qualificationTier != .logCompatibility || !self.logMonitor.isActive(generation: logGeneration)) {
                                    return true
                                }
                                return !self.policy.armed
                                    || self.policy.secureInputActive
                                    || self.policy.targetGeneration != capturedGen
                                    || self.policy.overlay != .none
                            },
                            commitPost: logGeneration.map { gen in
                                { [weak self] post in
                                    guard let self, self.policy.qualificationTier == .logCompatibility else { return false }
                                    return self.logMonitor.performIfActive(expectedGeneration: gen, post) ?? false
                                }
                            }
                        )
                        logEvent("deviceControl fast_iphone op=\(op) ok=\(ok)")
                        guard policy.targetGeneration == capturedGen, policy.armed, policy.overlay == .none, logStillActive() else { break }
                        latestToast = ok ? "📱 \(title)" : "⚠️ 请先打开并将 iPhone 镜像窗口置于前台（未被遮挡）"
                        shouldUpdateHUD = true
                        break
                    }
                }
                let launchGate = makeLogLaunchGate()
                // Never hold logMonitor.queue while enqueueing on DeviceControlClient (keeps lock order strictly stateLock -> logMonitor.queue).
                deviceControl.executeCommand(command, logGeneration: logGeneration, launchGate: launchGate) { [weak self] result in
                    guard let self else { return }
                    let safeCmd = Self.redactedCommandLabel(command)
                    guard self.policy.targetGeneration == capturedGen, self.policy.armed, isLogResultStillValid() else {
                        if result.speech.contains("剪贴板恢复失败") {
                            self.logEvent("deviceControl clipboard_restore_failed cmd=\(safeCmd)")
                            if self.policy.overlay == .none {
                                self.hud.refresh(policy: self.policy, toast: "⚠️ \(result.speech)")
                            }
                        } else {
                            self.logEvent("deviceControl stale_drop cmd=\(safeCmd)")
                        }
                        return
                    }
                    self.logEvent("deviceControl cmd=\(safeCmd) ok=\(result.ok) speechLen=\(result.speech.count)")
                    if let nextTarget = result.switchTarget {
                        var switchEffects: [PolicyEffect] = []
                        guard runLogGated({
                            switchEffects = self.policy.setControlTarget(nextTarget).effects
                        }) else { return }
                        self.applyEffects(switchEffects, logGeneration: logGeneration)
                        self.rebuildMenu()
                        return
                    }
                    if case .approval = self.policy.overlay { return }
                    let msg = result.ok ? result.speech : "⚠️ \(result.speech.isEmpty ? title + "失败" : result.speech)"
                    self.hud.refresh(policy: self.policy, toast: msg)
                }
            case .homeVoicePrewarm:
                guard logStillActive() else { break }
                if policy.homeVoiceAvailable {
                    let prewarmed = homeVoice.handoffAndPrewarm(writeGate: makeLogWriteGate())
                    guard logStillActive() else { break }
                    if !prewarmed && !policy.deviceControlAvailable {
                        bleManager.closeVoiceFromHost(cancel: true)
                        if let s = policy.activeVoiceSession {
                            policy.cancelActiveVoiceAuthorization(sessionID: s.sessionID)
                        }
                        latestToast = "⚠️ 家庭语音助理未响应，已取消本次录音"
                        shouldUpdateHUD = true
                    }
                }
            case .localMedia(let key):
                guard logStillActive(),
                      policy.armed, !policy.secureInputActive, policy.currentTarget?.isSecureField != true,
                      policy.overlay == .none, policy.activeControlTarget == .localMac else { break }
                let route = LocalMediaKeys.route(
                    for: key,
                    output: LocalMediaKeys.currentAudioOutputStatus(),
                    deviceControlAvailable: policy.deviceControlAvailable
                )
                switch route {
                case .localBetterDisplay(let command, let title):
                    let capturedGen = policy.targetGeneration
                    let launchGate = makeLogLaunchGate()
                    deviceControl.executeCommand(command, logGeneration: logGeneration, launchGate: launchGate) { [weak self] result in
                        guard let self else { return }
                        guard self.policy.targetGeneration == capturedGen, self.policy.armed, isLogResultStillValid() else { return }
                        if case .approval = self.policy.overlay { return }
                        let msg = result.ok ? result.speech : "⚠️ \(result.speech.isEmpty ? title + "失败" : result.speech)"
                        self.hud.refresh(policy: self.policy, toast: msg)
                    }
                case .systemMediaKey(let mediaKey):
                    var sent = false
                    if !runLogGated({ sent = LocalMediaKeys.send(mediaKey) }) { break }
                    if !sent {
                        latestToast = "⚠️ 未发送系统媒体键，请检查辅助功能权限"
                        shouldUpdateHUD = true
                    }
                }
            case .homeVoiceAsk(let text):
                guard logStillActive() else { break }
                let codexPrompt = explicitCodexPrompt ?? VoiceRoute.explicitCodexPrompt(text)
                if !remoteVoiceRequests.isEmpty || codexVoice.hasActiveWork {
                    latestToast = "已有语音指令在处理 · \(policy.voiceStopHint)"
                    shouldUpdateHUD = true
                    break
                }
                if codexPrompt == nil, policy.activeControlTarget == .localMac,
                   let dictateText = ActionPolicyEngine.extractDictateCommand(from: text) {
                    let sanitized = TextSanitizer.sanitizeForDesktopComposer(dictateText, allowMultiline: true)
                    var outcome: DraftInsertionOutcome = .failed
                    guard runLogGated({ outcome = injector.insertTextIntoCurrentFocus(sanitized) }) else { break }
                    lastVoiceEvent = "dictate_any:\(outcome.rawValue)"
                    logEvent("dictateAny outcome=\(outcome.rawValue) len=\(sanitized.count)")
                    if case .approval = policy.overlay { break }
                    let msg: String
                    switch outcome {
                    case .confirmedAX:
                        msg = "⌨️ 已输入：\(String(sanitized.prefix(40)))"
                    case .pastedUnconfirmed:
                        msg = "⌨️ 已粘贴（已留剪贴板，未上屏可 ⌘V）：\(String(sanitized.prefix(30)))"
                    case .copiedToClipboard:
                        msg = "📋 自动输入失败，文本已保留在剪贴板（按 ⌘V 粘贴）"
                    case .failed:
                        msg = "⚠️ 未检测到可输入光标或未授辅助功能权限"
                    }
                    hud.refresh(policy: policy, toast: msg)
                    rebuildMenu()
                    break
                }
                let capturedGen = policy.targetGeneration
                let voiceID = UUID()
                let delivery = HomeVoiceDelivery()
                let voiceLaunchGate = makeLogLaunchGate()
                let voiceWriteGate = makeLogWriteGate()
                guard runLogGated({
                    remoteVoiceRequests[voiceID] = delivery
                    if let logGeneration {
                        remoteVoiceLogGenerations[voiceID] = logGeneration
                    }
                    latestToast = "正在匹配语音指令 · \(policy.voiceStopHint)"
                    shouldUpdateHUD = true
                }) else { break }
                let handleDevice: @Sendable (DeviceControlResult) -> Void = { [weak self] devRes in
                    guard let self else { return }
                    var handedOff = false
                    defer {
                        if !handedOff { self.finishRemoteVoice(voiceID) }
                    }
                    guard self.remoteVoiceRequests[voiceID] != nil, self.policy.targetGeneration == capturedGen,
                          self.policy.armed, self.policy.workMode != .codingOnly, isLogResultStillValid() else {
                        if devRes.speech.contains("剪贴板恢复失败") {
                            self.logEvent("deviceVoice clipboard_restore_failed")
                            if self.policy.overlay == .none {
                                self.hud.refresh(policy: self.policy, toast: "⚠️ \(devRes.speech)")
                            }
                        }
                        return
                    }
                    let speak: (String) -> Void = { message in
                        self.codexVoice.speakFeedback(message, logGeneration: logGeneration, launchGate: voiceLaunchGate)
                    }
                    if devRes.workerFailed {
                        self.lastVoiceEvent = "device_voice:error"
                        self.logEvent("deviceVoice workerFailed len=\(devRes.speech.count)")
                        if case .approval = self.policy.overlay { return }
                        speak("设备控制器没有返回结果，请检查设备状态。")
                        let msg = devRes.speech.isEmpty ? "⚠️ 设备控制器异常" : "⚠️ \(devRes.speech)"
                        self.hud.refresh(policy: self.policy, toast: msg)
                        self.rebuildMenu()
                        return
                    }
                    if devRes.matched {
                        self.lastVoiceEvent = "device_voice:\(devRes.ok ? "ok" : "fail")"
                        self.logEvent("deviceVoice ok=\(devRes.ok) speechLen=\(devRes.speech.count)")
                        if let nextTarget = devRes.switchTarget {
                            var switchEffects: [PolicyEffect] = []
                            guard runLogGated({
                                switchEffects = self.policy.setControlTarget(nextTarget).effects
                            }) else { return }
                            self.applyEffects(switchEffects, logGeneration: logGeneration)
                            if self.policy.overlay == .none && self.policy.activeControlTarget == nextTarget {
                                let switched = "已切换到" + nextTarget.displayName
                                let receipt = VoiceRoute.deviceFeedback(devRes, switched: switched)
                                self.hud.refresh(policy: self.policy, toast: receipt.hud)
                                speak(receipt.speech)
                            }
                            self.rebuildMenu()
                            return
                        }
                        if case .approval = self.policy.overlay { return }
                        let receipt = VoiceRoute.deviceFeedback(devRes)
                        speak(receipt.speech)
                        self.hud.refresh(policy: self.policy, toast: receipt.hud)
                        self.rebuildMenu()
                        return
                    }
                    if codexPrompt == nil && !devRes.isQuestion && (devRes.containsInput || VoiceRoute.hasTargetedLiteralInput(text)) {
                        let message = "没有执行，请先单独说要在哪个应用输入。"
                        speak(message)
                        self.hud.refresh(policy: self.policy, toast: message)
                        self.rebuildMenu()
                        return
                    }
                    if codexPrompt == nil && !devRes.isQuestion && VoiceRoute.declinesAction(text) {
                        let message = "好的，没有执行操作。"
                        speak(message)
                        self.hud.refresh(policy: self.policy, toast: message)
                        self.rebuildMenu()
                        return
                    }
                    let target = self.policy.activeControlTarget
                    let canHandToHome = target == .localMac && devRes.canUseHomeVoice && VoiceRoute.beforeDevice(text, target: target)
                    if devRes.partial && !canHandToHome {
                        let message = "这几个操作需要分开说，请先说第一条。本次没有执行。"
                        speak(message)
                        self.hud.refresh(policy: self.policy, toast: message)
                        self.rebuildMenu()
                        return
                    }
                    guard let aiPrompt = codexPrompt ?? ActionPolicyEngine.resolveUnmatchedVoiceAIFallback(
                        text: text,
                        activeTarget: self.policy.activeControlTarget
                    ) else {
                        self.lastVoiceEvent = "device_voice:unmatched_remote"
                        self.logEvent("deviceVoice unmatchedRemote target=\(self.policy.activeControlTarget.id)")
                        if case .approval = self.policy.overlay { return }
                        let targetLabel = self.policy.activeControlTarget.displayName
                        speak("没有匹配到" + targetLabel + "的指令。")
                        self.hud.refresh(
                            policy: self.policy,
                            toast: "⚠️ 未匹配 \(targetLabel) 指令（打字请说「输入：内容」，问AI请加「问Codex：」，长按 Back 回本机）"
                        )
                        self.rebuildMenu()
                        return
                    }
                    let localTools = target == .localMac &&
                        (canHandToHome || VoiceRoute.isCodexTask(aiPrompt) || VoiceRoute.usesLocalTools(aiPrompt, target: target))
                    let outputQuery = target == .localMac && VoiceRoute.isOutputQuery(aiPrompt)
                    let question = devRes.isQuestion || (!VoiceRoute.isCodexTask(aiPrompt) && VoiceRoute.isQuestion(aiPrompt))
                    if VoiceRoute.shouldAskCodex(explicit: codexPrompt != nil,
                                                  defaultCodex: self.shouldUseCodexAsDefaultAI,
                                                  outputQuery: outputQuery, question: question, localTools: localTools) {
                        if case .approval = self.policy.overlay { return }
                        guard self.codexVoice.isAvailable else {
                            speak("本机问答服务不可用。")
                            self.hud.refresh(policy: self.policy, toast: "⚠️ 本机 Codex 不可用，本次指令未转交其他服务")
                            self.rebuildMenu()
                            return
                        }
                        self.hud.refresh(policy: self.policy, toast: "🤖 Codex 处理中：\(String(aiPrompt.prefix(36)))")
                        handedOff = true
                        self.codexVoice.ask(text: aiPrompt, audible: false, logGeneration: logGeneration, launchGate: voiceLaunchGate) { [weak self] ok, speech in
                            guard let self else { return }
                            self.finishRemoteVoice(voiceID)
                            guard self.policy.targetGeneration == capturedGen, self.policy.armed,
                                  self.policy.workMode != .codingOnly, isLogResultStillValid() else { return }
                            self.lastVoiceEvent = "codex:\(ok ? "ok" : "fail")"
                            self.logEvent("codexVoice ok=\(ok) speechLen=\(speech.count)")
                            if case .approval = self.policy.overlay { return }
                            let trimmed = speech.trimmingCharacters(in: .whitespacesAndNewlines)
                            speak(VoiceRoute.codexFeedback(ok: ok, speech: trimmed))
                            if !trimmed.isEmpty {
                                let shown = String(trimmed.prefix(120))
                                self.hud.refresh(policy: self.policy, toast: (ok ? "🤖 " : "⚠️ ") + shown)
                            } else if !ok {
                                self.hud.refresh(policy: self.policy, toast: "⚠️ Codex 执行失败")
                            }
                            self.rebuildMenu()
                        }
                        return
                    }
                    if case .approval = self.policy.overlay { return }
                    guard self.homeVoice.isSocketPresentAndOwned() else {
                        let reason = "家庭语音助理未连接，本次没有执行。"
                        speak(reason)
                        self.hud.refresh(policy: self.policy, toast: reason)
                        self.rebuildMenu()
                        return
                    }
                    handedOff = true
                    self.homeVoice.askWithFeedback(text: aiPrompt, audible: false, delivery: delivery, logGeneration: logGeneration, writeGate: voiceWriteGate) { [weak self] ok, speech, silent in
                        guard let self else { return }
                        self.finishRemoteVoice(voiceID)
                        guard self.policy.targetGeneration == capturedGen, self.policy.armed,
                              self.policy.workMode != .codingOnly, isLogResultStillValid() else { return }
                        self.lastVoiceEvent = "home_voice:\(ok ? "ok" : "fail")"
                        self.logEvent("homeVoiceAsk ok=\(ok) speechLen=\(speech.count)")
                        if case .approval = self.policy.overlay { return }
                        guard self.policy.workMode != .codingOnly else { return }
                        let trimmed = speech.trimmingCharacters(in: .whitespacesAndNewlines)
                        let message = trimmed.isEmpty ?
                            (silent ? "已收到家庭语音状态。" : "没有收到操作回执，请先查看执行状态。") : trimmed
                        if !silent { speak(message) }
                        self.hud.refresh(policy: self.policy, toast: (ok ? "🏠 " : "⚠️ ") + String(message.prefix(120)))
                        self.rebuildMenu()
                    }
                }
                if codexPrompt != nil || (policy.activeControlTarget == .localMac && VoiceRoute.isCodexTask(text)) {
                    handleDevice(DeviceControlResult(ok: false, matched: false, speech: ""))
                } else {
                    deviceControl.tryVoiceCommand(text, activeTarget: policy.activeControlTarget.id,
                                                  logGeneration: logGeneration, launchGate: voiceLaunchGate,
                                                  completion: handleDevice)
                }
            case .homeVoiceStandDown:
                guard logStillActive() else { break }
                homeVoice.standDown(writeGate: makeLogWriteGate()) { [weak self] ok in
                    guard let self, isLogResultStillValid() else { return }
                    if case .approval = self.policy.overlay { return }
                    if ok {
                        self.hud.refresh(policy: self.policy, toast: "🤫 已抑制远场唤醒")
                        self.rebuildMenu()
                    } else if self.policy.homeVoiceAvailable {
                        self.hud.refresh(policy: self.policy, toast: "⚠️ 家庭语音助理未响应")
                        self.rebuildMenu()
                    }
                }
            case .homeVoiceToggleFarFieldPause:
                guard logStillActive() else { break }
                homeVoice.toggleFarFieldPause(writeGate: makeLogWriteGate()) { [weak self] ok, paused in
                    guard let self, isLogResultStillValid() else { return }
                    if case .approval = self.policy.overlay { return }
                    let msg = ok ? (paused ? "🤫 已暂停桌面远场监听" : "🎤 已恢复桌面远场监听") : "⚠️ 家庭语音助理未运行"
                    self.hud.refresh(policy: self.policy, toast: msg)
                    self.rebuildMenu()
                }

            }
        }
        persistWorkModeIfNeeded()
        syncGestureRepeatEnabled()
        if optionModePinned && !policy.tuiArrowMode {
            injector.unpinElement(forKey: Self.optionPinKey)
            optionModePinned = false
        }
        if shouldUpdateHUD || latestToast != nil {
            hud.refresh(policy: policy, toast: latestToast)
            rebuildMenu()
        }
    }

    // MARK: - BluetoothATVVDelegate

    public func bluetoothShouldAuthorizeVoiceStart() -> VoiceSessionAuthorization? {
        syncForegroundTarget()
        policy.homeVoiceAvailable = homeVoice.isSocketPresentAndOwned()
        switch policy.authorizeIncomingVoiceStreamResult() {
        case .failure(let reason):
            let message: String
            switch reason {
            case .locked:
                message = "🔒 遥控器已锁定，请在菜单栏解锁"
            case .secureInput:
                message = "🔒 安全输入框已激活，无法语音"
            case .overlayActive:
                message = "当前有确认浮层，请先用 OK/Back 处理"
            case .alreadyRecording:
                message = "正在录音中，请稍候"
            case .homeVoiceUnavailable:
                message = "⚠️ 家庭语音助理未运行，请先启动 家庭语音助理.app"
            case .accessibilityRequired:
                message = "⚠️ 听写需辅助功能权限，可在菜单栏授权"
            case .codingFocusUnresolved:
                message = "✍️ 只听写：请先点进可编辑输入框，本次未执行指令"
            }
            lastVoiceEvent = "rejected:\(reason.rawValue)"
            logEvent("voice start rejected reason=\(reason.rawValue) workMode=\(policy.workMode.rawValue) ax=\(policy.accessibilityTrusted) target=\(policy.currentTarget?.bundleID ?? "none")")
            hud.refresh(policy: policy, toast: message)
            rebuildMenu()
            return nil

        case .success(let session):
            if session.destination == .homeVoice && policy.homeVoiceAvailable && !homeVoice.handoffAndPrewarm() {
                if !policy.deviceControlAvailable {
                    policy.cancelActiveVoiceAuthorization(sessionID: session.sessionID)
                    lastVoiceEvent = "rejected:home_voice_stand_down_failed"
                    logEvent("voice start rejected reason=home_voice_stand_down_failed")
                    hud.refresh(policy: policy, toast: "⚠️ 家庭语音助理未响应，已取消本次录音")
                    rebuildMenu()
                    return nil
                }
                logEvent("homeVoice handoff failed; continuing with standalone device control")
            }
            lastVoiceEvent = "authorized:\(session.destination.rawValue)"
            logEvent("voice start authorized destination=\(session.destination.rawValue) target=\(session.target.bundleID)")
            return session
        }
    }

    public func bluetoothDidUpdateState(statusText: String, fingerprint: DeviceFingerprint, battery: Int?) {
        self.statusText = statusText
        if let battery { self.batteryLevel = battery }
        refreshLogMonitor()
        rebuildMenu()
    }

    public func bluetoothDidReceiveCapabilities(_ caps: ATVVCapabilities, fingerprint: DeviceFingerprint) {
        statusText = "ATVV v\(caps.versionString) 就绪"
        logEvent("ATVV capabilities ready version=\(caps.versionString)")
        rebuildMenu()
    }

    public func bluetoothDidStartVoiceStream(session: VoiceSessionAuthorization) {
        clearPendingPolishSession()
        asrClient.warmup()
        lastVoiceEvent = "recording:\(session.destination.rawValue)"
        logEvent("voice stream started sessionID=\(session.sessionID) destination=\(session.destination.rawValue)")
        let startToast: String
        switch session.destination {
        case .approvalDecision:
            startToast = "🔴 请说审批决策（批准 / 拒绝 / 交回终端 / 或说「回复：…」）"
        case .tuiOptionDecision:
            injector.pinFocusedElement(forKey: session.sessionID, expectedTarget: session.target)
            startToast = "🔴 请说选项决策（批准 / 拒绝 / 选第几个 / 上一个 / 下一个）"
        case .homeVoice:
            if policy.workMode == .auto && !policy.accessibilityTrusted && policy.currentTarget.flatMap({ policy.catalog[$0.bundleID] }) != nil {
                startToast = "🔴 正在听指令（光标听写请在菜单栏授权辅助功能）"
            } else {
                startToast = "🔴 问答／控机 · 松开处理 · \(policy.voiceStopHint)"
            }
        case .codingDraft:
            injector.pinFocusedElement(forKey: session.sessionID, expectedTarget: session.target)
            let name = policy.currentTarget.map { policy.catalog[$0.bundleID]?.displayName ?? ($0.appDisplayName.isEmpty ? $0.bundleID : $0.appDisplayName) } ?? "当前输入框"
            startToast = session.tuiArrowModeAtStart
                ? "🔴 选项／审批 · 识别到的选项口令会发键"
                : "🔴 正在听写 → \(name)（松开写入，不发送）"
        }
        hud.refresh(policy: policy, toast: startToast)
        rebuildMenu()
    }

    public func bluetoothDidUpdateVoiceLevel(rms: Double, durationSeconds: Double) {
        hud.model.audioRMS = rms
        hud.model.recordingDuration = durationSeconds
    }

    public func bluetoothDidFinishVoiceStream(
        session: VoiceSessionAuthorization,
        pcm16Samples: [Int16],
        sampleRate: Int,
        stopReason: String,
        stats: VoiceProbeStats
    ) {
        guard policy.activeVoiceSession?.sessionID == session.sessionID else { return }
        policy.beginVoiceTranscription(sessionID: session.sessionID)
        let duration = Double(pcm16Samples.count) / Double(max(1, sampleRate))
        logEvent("voice stream finished samples=\(pcm16Samples.count) duration=\(String(format: "%.2f", duration))s reason=\(stopReason) dropped=\(stats.droppedFrames)")
        guard pcm16Samples.count >= 4800 else {
            injector.unpinElement(forKey: session.sessionID)
            _ = policy.handleCompletedTranscription(
                sessionID: session.sessionID,
                rawText: "",
                targetAtStart: session.target,
                focusGenerationAtStart: session.focusGeneration
            )
            lastVoiceEvent = "too_short:\(pcm16Samples.count)"
            hud.refresh(policy: policy, toast: "语音太短，请按住 Mic 说完整句再松开")
            rebuildMenu()
            return
        }
        let transcribing = switch session.destination {
        case .codingDraft: session.tuiArrowModeAtStart ? "选项／审批 · 正在转写" : "只听写 · 正在转写"
        case .homeVoice: "问答／控机 · 正在转写 · \(policy.voiceStopHint)"
        case .approvalDecision, .tuiOptionDecision: "审批／选项 · 正在转写"
        }
        hud.refresh(policy: policy, toast: transcribing)
        rebuildMenu()
        let hints = session.destination == .homeVoice ? VoiceRoute.commandHotwords : nil
        asrClient.transcribe(pcm16Samples: pcm16Samples, sampleRate: sampleRate, hotwords: hints) { [weak self] resp in
            guard let self else { return }
            self.syncForegroundTarget()
            guard self.policy.pendingTranscriptionSessions[session.sessionID] != nil else {
                self.injector.unpinElement(forKey: session.sessionID)
                return
            }
            if resp.ok, let text = resp.text {
                self.lastVoiceEvent = "asr_ok:\(text.count)chars"
                self.logEvent("asr ok len=\(text.count) latencyMs=\(resp.latencyMs ?? 0)")
                let localDirectDictation: String? = (
                    session.destination == .codingDraft &&
                    self.policy.activeControlTarget == .localMac &&
                    !self.policy.tuiArrowMode
                ) ? ActionPolicyEngine.extractDictateCommand(from: text) : nil
                let shouldTryDeviceFirst = (
                    localDirectDictation == nil &&
                    VoiceRoute.explicitCodexPrompt(text) == nil &&
                    session.destination == .codingDraft &&
                    !self.policy.tuiArrowMode &&
                    self.policy.workMode != .codingOnly &&
                    self.policy.deviceControlAvailable &&
                    self.policy.pendingTranscriptionSessions[session.sessionID] != nil
                )
                if session.destination != .approvalDecision && shouldTryDeviceFirst {
                    let capturedGen = self.policy.targetGeneration
                    let probeText = ActionPolicyEngine.extractHomeVoiceWakeCommand(from: text) ?? text
                    self.deviceControl.tryVoiceCommand(probeText, activeTarget: self.policy.activeControlTarget.id) { [weak self] devRes in
                        guard let self else { return }
                        let validSession = (
                            self.policy.targetGeneration == capturedGen &&
                            self.policy.armed &&
                            self.policy.workMode != .codingOnly &&
                            self.policy.overlay == .none &&
                            self.policy.pendingTranscriptionSessions[session.sessionID] != nil
                        )
                        if !validSession {
                            self.injector.unpinElement(forKey: session.sessionID)
                            self.policy.consumeVoiceSessionSilently(sessionID: session.sessionID)
                            return
                        }
                        if devRes.workerFailed {
                            self.injector.unpinElement(forKey: session.sessionID)
                            self.policy.consumeVoiceSessionSilently(sessionID: session.sessionID)
                            self.lastVoiceEvent = "device_voice_direct:error"
                            self.logEvent("deviceVoice direct workerFailed len=\(devRes.speech.count)")
                            let msg = devRes.speech.isEmpty ? "⚠️ 设备控制器异常" : "⚠️ \(devRes.speech)"
                            self.hud.refresh(policy: self.policy, toast: msg)
                            self.rebuildMenu()
                            return
                        }
                        if devRes.matched {
                            self.injector.unpinElement(forKey: session.sessionID)
                            self.policy.consumeVoiceSessionSilently(sessionID: session.sessionID)
                            self.lastVoiceEvent = "device_voice_direct:\(devRes.ok ? "ok" : "fail")"
                            self.logEvent("deviceVoice direct ok=\(devRes.ok) speechLen=\(devRes.speech.count)")
                            if let nextTarget = devRes.switchTarget {
                                let res = self.policy.setControlTarget(nextTarget)
                                self.applyEffects(res.effects)
                                self.rebuildMenu()
                                return
                            }
                            let msg = devRes.ok ? devRes.speech : "⚠️ \(devRes.speech)"
                            self.hud.refresh(policy: self.policy, toast: msg)
                            self.rebuildMenu()
                            return
                        }
                        if devRes.partial || VoiceRoute.hasTargetedLiteralInput(probeText) {
                            self.injector.unpinElement(forKey: session.sessionID)
                            self.policy.consumeVoiceSessionSilently(sessionID: session.sessionID)
                            let message = devRes.containsInput || VoiceRoute.hasTargetedLiteralInput(probeText)
                                ? "没有执行，请先单独说要在哪个应用输入。"
                                : "本次没有执行，请每次说一条操作。"
                            self.hud.refresh(policy: self.policy, toast: message)
                            self.rebuildMenu()
                            return
                        }
                        self.deliverTranscriptionWithOptionalPolish(session: session, text: text)
                    }
                    return
                }
                self.deliverTranscriptionWithOptionalPolish(session: session, text: text)
            } else {
                self.injector.unpinElement(forKey: session.sessionID)
                _ = self.policy.handleCompletedTranscription(
                    sessionID: session.sessionID,
                    rawText: "",
                    targetAtStart: session.target,
                    focusGenerationAtStart: session.focusGeneration
                )
                let err = resp.error ?? "unknown"
                self.lastVoiceEvent = "asr_failed:\(err)"
                self.logEvent("asr failed error=\(err) msg=\(resp.message ?? "")")
                let toast: String
                switch err {
                case "model-not-found":
                    toast = "Voice unavailable — ASR model not found"
                case "timeout":
                    toast = "本地语音识别超时，请重试"
                case "worker-unavailable":
                    toast = "本地语音引擎未就绪"
                default:
                    toast = "未识别到清晰语音，请靠近遥控器再试"
                }
                if session.destination == .homeVoice && self.policy.workMode == .homeVoice &&
                   self.policy.armed && self.policy.overlay == .none &&
                   self.remoteVoiceRequests.isEmpty && !self.codexVoice.hasActiveWork {
                    self.codexVoice.speakFeedback(err == "2t-not-mounted" ? "语音模型所在的磁盘未连接。" : toast)
                }
                self.hud.refresh(policy: self.policy, toast: toast)
                self.rebuildMenu()
            }
        }
    }

    public func bluetoothDidFailVoiceStream(session: VoiceSessionAuthorization?, reason: String) {
        lastVoiceEvent = "failed:\(reason)"
        logEvent("voice stream failed reason=\(reason)")
        if let session {
            injector.unpinElement(forKey: session.sessionID)
            let ownsSession = (policy.activeVoiceSession?.sessionID == session.sessionID) ||
                (policy.pendingTranscriptionSessions[session.sessionID] != nil)
            _ = policy.handleCompletedTranscription(
                sessionID: session.sessionID,
                rawText: "",
                targetAtStart: session.target,
                focusGenerationAtStart: session.focusGeneration
            )
            guard ownsSession else { return }
        }
        gestureFSM.invalidateActiveGestures()
        hud.refresh(policy: policy, toast: "语音会话中断：\(reason)")
        rebuildMenu()
    }

    private func clearPendingPolishSession() {
        codexVoice.cancelPendingPolish()
        if let oldID = activePolishSessionID {
            activePolishSessionID = nil
            injector.unpinElement(forKey: oldID)
            policy.consumeVoiceSessionSilently(sessionID: oldID)
        }
    }

    private func deliverTranscriptionWithOptionalPolish(session: VoiceSessionAuthorization, text: String) {
        let shouldPolish = (
            session.destination == .codingDraft &&
            !session.tuiArrowModeAtStart &&
            !policy.tuiArrowMode &&
            dictationPolishEnabled &&
            text.count >= 16 &&
            codexVoice.isAvailable &&
            ActionPolicyEngine.extractDictateCommand(from: text) == nil &&
            ActionPolicyEngine.extractHomeVoiceWakeCommand(from: text) == nil
        )
        guard shouldPolish else {
            commitTranscribedText(session: session, text: text, allowCommandRouting: true)
            return
        }
        clearPendingPolishSession()
        activePolishSessionID = session.sessionID
        hud.refresh(policy: policy, toast: "✨ 只听写 · 正在精修表达（删口语/修术语）…")
        rebuildMenu()
        let timeout = min(35.0, max(18.0, Double(text.count) * 0.04 + 14.0))
        codexVoice.polishDictation(text: text, timeoutSeconds: timeout) { [weak self] ok, polished in
            guard let self else { return }
            if self.activePolishSessionID == session.sessionID {
                self.activePolishSessionID = nil
            }
            guard self.policy.pendingTranscriptionSessions[session.sessionID] != nil else {
                self.injector.unpinElement(forKey: session.sessionID)
                return
            }
            let finalText = (ok && !polished.isEmpty) ? polished : text
            self.logEvent("dictationPolish ok=\(ok) inLen=\(text.count) outLen=\(finalText.count)")
            self.commitTranscribedText(session: session, text: finalText, allowCommandRouting: false)
        }
    }

    private func commitTranscribedText(
        session: VoiceSessionAuthorization,
        text: String,
        allowCommandRouting: Bool
    ) {
        syncForegroundTarget()
        guard policy.pendingTranscriptionSessions[session.sessionID] != nil else {
            injector.unpinElement(forKey: session.sessionID)
            return
        }
        activeVoiceSessionIDForInsert = session.sessionID
        let res = policy.handleCompletedTranscription(
            sessionID: session.sessionID,
            rawText: text,
            targetAtStart: session.target,
            focusGenerationAtStart: session.focusGeneration,
            allowCommandRouting: allowCommandRouting
        )
        applyEffects(res.effects, explicitCodexPrompt: VoiceRoute.explicitCodexPrompt(text))
        activeVoiceSessionIDForInsert = nil
        injector.unpinElement(forKey: session.sessionID)
    }

    // MARK: - HID & Log Monitor Delegates

    public func hidDidMatchDevice(name: String, hidVersion: Int?, locationID: Int?, descriptor: Data?) {
        activeSource = .iohid
        logEvent("HID matched device=\(name) locationID=\(locationID.map(String.init) ?? "nil") seized=\(hidMonitor.isSeized)")
        if pendingNativeHIDRetry && hidMonitor.isSeized {
            pendingNativeHIDRetry = false
            policy.qualificationTier = .native
            hud.refresh(policy: policy, toast: "✓ 原生 HID 独占接管已恢复")
        }
        rebuildMenu()
    }

    public func hidDidFailExclusiveSeize(status: IOReturn) {
        logEvent("HID exclusive seize failed status=\(status)")
        hidMonitor.stop()
        if hidMonitor.enrolledLocationID != nil {
            pendingNativeHIDRetry = true
        }
        if policy.qualificationTier == .native {
            policy.qualificationTier = .voiceOnly
            let (withdrawnIDs, withdrawRes) = policy.withdrawAllPendingApprovals()
            for reqID in withdrawnIDs {
                approvalHookModes.removeValue(forKey: reqID)
                ipcServer.resolveRaw(requestID: reqID, decision: "passthrough")
            }
            applyEffects(withdrawRes.effects)
            applyEffects(policy.invalidateInputStateOnEnrollmentChange().effects)
            hud.refresh(policy: policy, toast: "HID 独占接管失败（\(status)），已降级为仅语音模式")
            rebuildMenu()
        }
    }

    public func hidDidReceiveButtons(_ buttons: Set<RemoteButton>, reportID: UInt32, byteCount: Int, eventTimestamp: TimeInterval) {
        activeSource = .iohid
        policy.homeVoiceAvailable = homeVoice.isSocketPresentAndOwned()
        syncForegroundTarget()
        let tickRes = policy.tick()
        applyEffects(tickRes.effects)
        syncGestureRepeatEnabled()
        let events = gestureFSM.applySnapshot(buttons, source: .iohid, eventTimestamp: eventTimestamp)
        for ev in events {
            if case .longPressTriggered(let btn, _, _, _) = ev, btn == .ok || btn == .back || btn == .power || btn == .input {
                logEvent("hid gesture=\(btn.rawValue)_long overlay=\(policy.overlay == .none ? "none" : "modal") mode=\(policy.workMode.rawValue) target=\(policy.currentTarget?.bundleID ?? "none")")
            } else if case .shortPress(let btn, _, _, _) = ev, btn == .ok || btn == .back || btn == .netflix || btn == .power || btn == .input {
                logEvent("hid gesture=\(btn.rawValue)_short overlay=\(policy.overlay == .none ? "none" : "modal") mode=\(policy.workMode.rawValue) tui=\(policy.tuiArrowMode) target=\(policy.currentTarget?.bundleID ?? "none")")
            }
            handleGestureWithPin(ev)
        }
    }

    private func finishRemoteVoice(_ id: UUID) {
        remoteVoiceRequests.removeValue(forKey: id)
        remoteVoiceLogGenerations.removeValue(forKey: id)
    }

    /// Reads Codex worker lock OUTSIDE `logMonitor.queue` so lock order stays strictly `codex.stateLock -> logMonitor.queue`.
    private func syncInFlightRemoteVoiceState() {
        policy.hasInFlightRemoteVoice = !remoteVoiceRequests.isEmpty || codexVoice.hasActiveWork
    }

    private func evaluateGestureWithPin(_ ev: GestureEvent) -> [PolicyEffect] {
        // applySnapshot builds a whole batch before any effect runs; drop actions whose
        // gesture an earlier event in the same batch invalidated (cleanup events still pass).
        if ev.isStaleAction(currentGeneration: gestureFSM.currentGeneration) { return [] }
        let wasOptionMode = policy.tuiArrowMode
        let res = policy.handleGesture(ev)
        if !wasOptionMode && policy.tuiArrowMode {
            // Pinned before any effect runs: an arrow that enters the mode also sends its key.
            injector.unpinElement(forKey: Self.optionPinKey)
            if let target = policy.currentTarget {
                injector.pinFocusedElement(forKey: Self.optionPinKey, expectedTarget: target)
            }
            optionModePinned = true
        }
        if case .down(let btn, _, _) = ev, btn == .ok, policy.hasActiveDirectConfirmHold {
            if let target = policy.currentTarget {
                injector.pinFocusedElement(forKey: "direct-ok", expectedTarget: target)
            } else {
                injector.unpinElement(forKey: "direct-ok")
            }
            return res.effects
        }
        return res.effects
    }

    private func commitGestureEffects(_ effects: [PolicyEffect], logGeneration: UInt64? = nil) {
        applyEffects(effects, logGeneration: logGeneration)
        if !policy.hasActiveDirectConfirmHold {
            injector.unpinElement(forKey: "direct-ok")
        }
    }

    private func handleGestureWithPin(_ ev: GestureEvent) {
        syncInFlightRemoteVoiceState()
        let effects = evaluateGestureWithPin(ev)
        commitGestureEffects(effects)
    }

    private func clearLogSourceHoldState() {
        let hadHold = policy.hasActiveDirectConfirmHold
        gestureFSM.invalidateActivePresses(source: .btleServerLog)
        policy.clearHeldBindings(for: .btleServerLog)
        if !policy.hasActiveDirectConfirmHold {
            injector.unpinElement(forKey: "direct-ok")
            if hadHold {
                hud.refresh(policy: policy)
            }
        }
    }

    private func makeLogGestureGate() -> LogGestureGate {
        LogGestureGate(monitor: logMonitor) { [weak self] in
            self?.clearLogSourceHoldState()
        }
    }

    public func logMonitorDidDecodeButtons(_ buttons: Set<RemoteButton>, peripheralUUID: String) {
        guard policy.qualificationTier == .logCompatibility,
              let generation = logMonitor.activeGeneration else {
            clearLogSourceHoldState()
            return
        }
        syncForegroundTarget()
        let tickRes = policy.tick()
        applyEffects(tickRes.effects)
        syncGestureRepeatEnabled()
        let events = gestureFSM.applySnapshot(buttons, source: .btleServerLog, eventTimestamp: ProcessInfo.processInfo.systemUptime)
        let gate = makeLogGestureGate()
        for ev in events {
            syncInFlightRemoteVoiceState()
            guard let effects = gate.dispatch(ev, isLogTier: policy.qualificationTier == .logCompatibility, expectedGeneration: generation, commit: evaluateGestureWithPin) else {
                break
            }
            commitGestureEffects(effects, logGeneration: generation)
        }
    }

    public func logMonitorDidPauseRedacted() {
        guard logQualification != nil else { return }
        logQualification = nil
        policy.qualificationTier = .voiceOnly
        cancelLogOriginatedWork(through: logMonitor.lastStoppedGeneration)
        hud.refresh(policy: policy, toast: "蓝牙日志仍含 <private>，已安全暂停日志按键恢复")
        rebuildMenu()
    }

    public func logMonitorDidStopUnexpectedly() {
        guard logQualification != nil else { return }
        logQualification = nil
        policy.qualificationTier = .voiceOnly
        cancelLogOriginatedWork(through: logMonitor.lastStoppedGeneration)
        hud.refresh(policy: policy, toast: "蓝牙日志监听意外中断，已退回语音模式")
        rebuildMenu()
    }

    // MARK: - ApprovalIPCServerDelegate

    public func ipcStatusSnapshot() -> [String: Any] {
        policy.homeVoiceAvailable = homeVoice.isSocketPresentAndOwned()
        let axTrusted = injector.hasAccessibilityPermission(prompt: false)
        policy.accessibilityTrusted = axTrusted
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var snap: [String: Any] = [
            "v": 1,
            "ok": true,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "tier": policy.qualificationTier.rawValue,
            "armed": policy.armed,
            "remote_mode": policy.workMode.rawValue,
            "control_target": policy.activeControlTarget.id,
            "home_voice_available": policy.homeVoiceAvailable,
            "codex_available": codexVoice.isAvailable,
            "ai_backend": shouldUseCodexAsDefaultAI ? "codex" : "homevoice",
            "device_control_available": policy.deviceControlAvailable,
            "power_button_controls_device": policy.powerButtonControlsDevice,
            "hid_seized": hidMonitor.isSeized,
            "hid_seize_requested": hidMonitor.isSeizeRequested,
            "ble_status": statusText,
            "battery": batteryLevel ?? NSNull(),
            "accessibility_trusted": axTrusted,
            "pre_tool_use_enabled": policy.preToolUseApprovalEnabled,
            "allow_all_approvals": policy.allowAllRemoteApprovals,
            "strict_safety_mode": policy.strictSafetyMode,
            "dictation_polish_enabled": dictationPolishEnabled,
            "unlimited_voice_duration": true,
            "catalog_count": policy.catalog.count,
            "last_voice_event": lastVoiceEvent,
            "log_path": "\(home)/Library/Logs/VibeRemote/vibe-remote.log"
        ]
        for (k, v) in bleManager.diagnosticSnapshot() {
            snap[k] = v
        }
        return snap
    }

    public func ipcDidReceiveReopenPing() {
        showStatusHUD(prefix: "VibeRemote 运行中")
    }

    public func ipcShouldAcceptApprovalRequest(_ request: ApprovalRequest, hookMode: String, source: String) -> Bool {
        guard policy.armed, policy.qualificationTier == .native, !policy.secureInputActive else {
            logEvent("approval rejected gate source=\(source) hookMode=\(hookMode) armed=\(policy.armed) tier=\(policy.qualificationTier.rawValue) sec=\(policy.secureInputActive)")
            return false
        }
        if hookMode == "pre_tool_use" {
            guard policy.preToolUseApprovalEnabled && hidMonitor.isSeized else {
                logEvent("approval rejected pre_tool_use source=\(source) enabled=\(policy.preToolUseApprovalEnabled) seized=\(hidMonitor.isSeized)")
                return false
            }
            if !policy.allowAllRemoteApprovals && (request.risk == .destructive || request.risk == .unknown) {
                logEvent("approval rejected strict_risk source=\(source) risk=\(request.risk.rawValue)")
                return false
            }
            return true
        }
        return true
    }

    public func ipcDidReceiveApprovalRequest(_ request: ApprovalRequest) {
        logEvent("approval received id=\(request.requestID) source=\(request.source) tool=\(request.toolName) risk=\(request.risk.rawValue) hookMode=\(request.hookMode)")
        approvalHookModes[request.requestID] = request.hookMode
        let res = policy.presentApprovalRequest(request)
        applyEffects(res.effects)
    }

    public func ipcDidExpireOrDisconnect(requestID: String) {
        logEvent("approval expired_or_disconnected id=\(requestID)")
        approvalHookModes.removeValue(forKey: requestID)
        let res = policy.expireOrWithdrawApproval(requestID: requestID)
        applyEffects(res.effects)
    }
}

// MARK: - Headless Smoke Test & Entry Point

@main
enum VibeRemoteMain {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--smoke-test") {
            let exitCode = runSmokeTest()
            exit(exitCode)
        }
        let app = NSApplication.shared
        let delegate = VibeRemoteAppDelegate()
        app.delegate = delegate
        app.run()
    }

    private static func runSmokeTest() -> Int32 {
        let shortID = String(UUID().uuidString.prefix(8))
        let tmpDir = URL(fileURLWithPath: "/tmp/vr-smoke-\(shortID)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sockPath = tmpDir.appendingPathComponent("ipc.sock").path
        let ipc = ApprovalIPCServer(socketPath: sockPath)
        let ipcStarted = ipc.start()

        let asr = ASRWorkerClient(callbackQueue: DispatchQueue.global(qos: .userInitiated))
        let sema = DispatchSemaphore(value: 0)
        var pingOK = false
        var pingError: String?
        asr.ping { resp in
            pingOK = resp.ok
            pingError = resp.error
            sema.signal()
        }
        _ = sema.wait(timeout: .now() + 10.0)
        asr.stop()
        ipc.stop()

        let policy = ActionPolicyEngine()
        let summary: [String: Any] = [
            "smoke_test": true,
            "ipc_started": ipcStarted,
            "asr_ping_ok": pingOK,
            "asr_error": pingError ?? NSNull(),
            "catalog_count": policy.catalog.count
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted]),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            print(jsonStr)
        }
        return (ipcStarted && pingOK) ? 0 : 1
    }
}
