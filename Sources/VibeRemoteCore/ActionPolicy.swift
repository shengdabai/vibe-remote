import Foundation

public struct AppSurfaceProfile: Codable, Equatable, Sendable {
    public let bundleID: String
    public let displayName: String
    public let isTerminal: Bool
    public let avoidAXSelectedText: Bool
    public let allowInteractiveLayerB: Bool

    public init(
        bundleID: String,
        displayName: String,
        isTerminal: Bool,
        avoidAXSelectedText: Bool,
        allowInteractiveLayerB: Bool
    ) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.isTerminal = isTerminal
        self.avoidAXSelectedText = avoidAXSelectedText
        self.allowInteractiveLayerB = allowInteractiveLayerB
    }

    public static let defaultCatalog: [String: AppSurfaceProfile] = [
        "com.mitchellh.ghostty": AppSurfaceProfile(
            bundleID: "com.mitchellh.ghostty",
            displayName: "Ghostty",
            isTerminal: true,
            avoidAXSelectedText: true,
            allowInteractiveLayerB: true
        ),
        "com.todesktop.230313mzl4w4u92": AppSurfaceProfile(
            bundleID: "com.todesktop.230313mzl4w4u92",
            displayName: "Cursor",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "com.google.antigravity": AppSurfaceProfile(
            bundleID: "com.google.antigravity",
            displayName: "Antigravity",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "com.anthropic.claudefordesktop": AppSurfaceProfile(
            bundleID: "com.anthropic.claudefordesktop",
            displayName: "Claude",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "com.openai.codex": AppSurfaceProfile(
            bundleID: "com.openai.codex",
            displayName: "ChatGPT / Codex",
            isTerminal: false,
            avoidAXSelectedText: true,
            allowInteractiveLayerB: true
        ),
        "com.google.GeminiMacOS": AppSurfaceProfile(
            bundleID: "com.google.GeminiMacOS",
            displayName: "Gemini",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "com.stablyai.orca": AppSurfaceProfile(
            bundleID: "com.stablyai.orca",
            displayName: "Orca",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "com.claudepot.app": AppSurfaceProfile(
            bundleID: "com.claudepot.app",
            displayName: "Claudepot",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "com.apple.Terminal": AppSurfaceProfile(
            bundleID: "com.apple.Terminal",
            displayName: "Terminal",
            isTerminal: true,
            avoidAXSelectedText: true,
            allowInteractiveLayerB: true
        ),
        "com.googlecode.iterm2": AppSurfaceProfile(
            bundleID: "com.googlecode.iterm2",
            displayName: "iTerm2",
            isTerminal: true,
            avoidAXSelectedText: true,
            allowInteractiveLayerB: true
        ),
        "dev.warp.Warp-Stable": AppSurfaceProfile(
            bundleID: "dev.warp.Warp-Stable",
            displayName: "Warp",
            isTerminal: true,
            avoidAXSelectedText: true,
            allowInteractiveLayerB: true
        ),
        "com.github.wez.wezterm": AppSurfaceProfile(
            bundleID: "com.github.wez.wezterm",
            displayName: "WezTerm",
            isTerminal: true,
            avoidAXSelectedText: true,
            allowInteractiveLayerB: true
        ),
        "net.kovidgoyal.kitty": AppSurfaceProfile(
            bundleID: "net.kovidgoyal.kitty",
            displayName: "Kitty",
            isTerminal: true,
            avoidAXSelectedText: true,
            allowInteractiveLayerB: true
        ),
        "com.microsoft.VSCode": AppSurfaceProfile(
            bundleID: "com.microsoft.VSCode",
            displayName: "VS Code",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "dev.zed.Zed": AppSurfaceProfile(
            bundleID: "dev.zed.Zed",
            displayName: "Zed",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        ),
        "com.apple.dt.Xcode": AppSurfaceProfile(
            bundleID: "com.apple.dt.Xcode",
            displayName: "Xcode",
            isTerminal: false,
            avoidAXSelectedText: false,
            allowInteractiveLayerB: true
        )
    ]
}

public struct TargetSnapshot: Equatable, Sendable {
    public let bundleID: String
    public let pid: Int32
    public let windowTitle: String
    public let focusedElementFingerprint: String
    public let focusResolved: Bool
    public let isSecureField: Bool

    public init(
        bundleID: String,
        pid: Int32,
        windowTitle: String = "",
        focusedElementFingerprint: String = "",
        focusResolved: Bool = true,
        isSecureField: Bool = false
    ) {
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.focusedElementFingerprint = focusedElementFingerprint
        self.focusResolved = focusResolved
        self.isSecureField = isSecureField
    }

    public func matchesSurface(_ other: TargetSnapshot) -> Bool {
        bundleID == other.bundleID
            && pid == other.pid
            && windowTitle == other.windowTitle
            && focusedElementFingerprint == other.focusedElementFingerprint
            && focusResolved == other.focusResolved
    }
}

public enum ApprovalRiskLevel: String, Codable, Sendable {
    case low
    case elevated
    case destructive
    case unknown
}

public struct ApprovalRequest: Equatable, Codable, Sendable {
    public let requestID: String
    public let sessionID: String
    public let toolName: String
    public let summary: String
    public let risk: ApprovalRiskLevel
    public let createdAt: TimeInterval
    public let expiresAt: TimeInterval
    public let source: String
    public let hookMode: String
    public let workspace: String?

    public init(
        requestID: String,
        sessionID: String,
        toolName: String,
        summary: String,
        risk: ApprovalRiskLevel,
        createdAt: TimeInterval,
        expiresAt: TimeInterval,
        source: String = "claude",
        hookMode: String = "permission_request",
        workspace: String? = nil
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.toolName = toolName
        self.summary = summary
        self.risk = risk
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.source = source
        self.hookMode = hookMode
        self.workspace = workspace
    }
}

public struct CannedPromptItem: Equatable, Codable, Sendable {
    public let id: String
    public let title: String
    public let text: String

    public init(id: String, title: String, text: String) {
        self.id = id
        self.title = title
        self.text = text
    }

    public static let defaults: [CannedPromptItem] = [
        CannedPromptItem(id: "continue", title: "继续执行", text: "继续"),
        CannedPromptItem(id: "run-tests", title: "跑测试验证", text: "跑测试并验证"),
        CannedPromptItem(id: "summarize-risk", title: "总结改动和风险", text: "总结改动和风险"),
        CannedPromptItem(id: "plan-first", title: "先给方案", text: "先给方案不要改代码")
    ]
}

public enum RemoteWorkMode: String, Codable, Sendable {
    case auto
    case homeVoice
    case codingOnly
}

public enum VoiceSessionDestination: String, Codable, Sendable {
    case codingDraft
    case homeVoice
}

public struct HomeQuickActionItem: Equatable, Codable, Sendable {
    public let id: String
    public let title: String
    public let text: String
    public let category: String
    public let deviceCommand: String?

    public init(
        id: String,
        title: String,
        text: String,
        category: String = "🏠 快捷",
        deviceCommand: String? = nil
    ) {
        self.id = id
        self.title = title
        self.text = text
        self.category = category
        self.deviceCommand = deviceCommand
    }

    public static func orderedCategories(in actions: [HomeQuickActionItem]) -> [(category: String, indices: [Int])] {
        var order: [String] = []
        var grouped: [String: [Int]] = [:]
        for (idx, item) in actions.enumerated() {
            if grouped[item.category] == nil {
                order.append(item.category)
                grouped[item.category] = []
            }
            grouped[item.category]?.append(idx)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    public static let defaults: [HomeQuickActionItem] = [
        // 📺 智能电视（Android IR / Wi-Fi ADB）
        HomeQuickActionItem(id: "tv-on", title: "智能电视 · 开机 (红外/ADB)", text: "", category: "📺 电视", deviceCommand: "tv:on"),
        HomeQuickActionItem(id: "tv-off", title: "智能电视 · 关机", text: "", category: "📺 电视", deviceCommand: "tv:off"),
        HomeQuickActionItem(id: "tv-stream-primary", title: "智能电视 · 投屏桌面主机", text: "", category: "📺 电视", deviceCommand: "tv:stream_primary"),
        HomeQuickActionItem(id: "tv-stream-secondary", title: "智能电视 · 投屏笔记本", text: "", category: "📺 电视", deviceCommand: "tv:stream_secondary"),
        HomeQuickActionItem(id: "tv-home", title: "智能电视 · 退出投屏", text: "", category: "📺 电视", deviceCommand: "tv:home"),
        HomeQuickActionItem(id: "tv-vol-up", title: "智能电视 · 音量 +", text: "", category: "📺 电视", deviceCommand: "tv:volume_up"),
        HomeQuickActionItem(id: "tv-vol-down", title: "智能电视 · 音量 -", text: "", category: "📺 电视", deviceCommand: "tv:volume_down"),
        HomeQuickActionItem(id: "tv-mute", title: "智能电视 · 静音切换", text: "", category: "📺 电视", deviceCommand: "tv:mute"),

        // 🖥 电脑屏幕（BetterDisplay DDC + 远程 SSH）
        HomeQuickActionItem(id: "secondary-off", title: "副屏 · 关屏 (待机)", text: "", category: "🖥 屏幕", deviceCommand: "secondary:off"),
        HomeQuickActionItem(id: "secondary-on", title: "副屏 · 开屏 (恢复)", text: "", category: "🖥 屏幕", deviceCommand: "secondary:on"),
        HomeQuickActionItem(id: "primary-off", title: "主屏 · 暗屏", text: "", category: "🖥 屏幕", deviceCommand: "primary:off"),
        HomeQuickActionItem(id: "primary-on", title: "主屏 · 恢复亮屏", text: "", category: "🖥 屏幕", deviceCommand: "primary:on"),
        HomeQuickActionItem(id: "local-all-off", title: "本机双屏 · 息屏", text: "", category: "🖥 屏幕", deviceCommand: "local_all:off"),
        HomeQuickActionItem(id: "local-all-on", title: "本机双屏 · 唤醒", text: "", category: "🖥 屏幕", deviceCommand: "local_all:on"),
        HomeQuickActionItem(id: "remote-off", title: "远程 Mac · 息屏", text: "", category: "🖥 屏幕", deviceCommand: "remote_mac:off"),
        HomeQuickActionItem(id: "remote-on", title: "远程 Mac · 唤醒亮屏", text: "", category: "🖥 屏幕", deviceCommand: "remote_mac:on"),
        HomeQuickActionItem(id: "remote-bright-50", title: "远程 Mac · 亮度 50%", text: "", category: "🖥 屏幕", deviceCommand: "remote_mac:brightness:50"),
        HomeQuickActionItem(id: "remote-bright-100", title: "远程 Mac · 亮度 100%", text: "", category: "🖥 屏幕", deviceCommand: "remote_mac:brightness:100"),

        // ❄️ 空调（红外桥或米家云端）
        HomeQuickActionItem(id: "ac-aux-cool", title: "奥克斯 AUX · 开机 (制冷 26°C)", text: "", category: "❄️ 空调", deviceCommand: "ac_aux:cool:26"),
        HomeQuickActionItem(id: "ac-aux-heat", title: "奥克斯 AUX · 制热 24°C", text: "", category: "❄️ 空调", deviceCommand: "ac_aux:heat:24"),
        HomeQuickActionItem(id: "ac-aux-up", title: "奥克斯 AUX · 升温 +1°C", text: "", category: "❄️ 空调", deviceCommand: "ac_aux:temp_up"),
        HomeQuickActionItem(id: "ac-aux-down", title: "奥克斯 AUX · 降温 -1°C", text: "", category: "❄️ 空调", deviceCommand: "ac_aux:temp_down"),
        HomeQuickActionItem(id: "ac-aux-off", title: "奥克斯 AUX · 关机", text: "", category: "❄️ 空调", deviceCommand: "ac_aux:off"),
        HomeQuickActionItem(id: "ac-pana1-cool", title: "松下 1 · 开机 (制冷 26°C)", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_1:cool:26"),
        HomeQuickActionItem(id: "ac-pana1-heat", title: "松下 1 · 制热 24°C", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_1:heat:24"),
        HomeQuickActionItem(id: "ac-pana1-up", title: "松下 1 · 升温 +1°C", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_1:temp_up"),
        HomeQuickActionItem(id: "ac-pana1-down", title: "松下 1 · 降温 -1°C", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_1:temp_down"),
        HomeQuickActionItem(id: "ac-pana1-off", title: "松下 1 · 关机", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_1:off"),
        HomeQuickActionItem(id: "ac-pana2-cool", title: "松下 2 · 开机 (制冷 26°C)", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_2:cool:26"),
        HomeQuickActionItem(id: "ac-pana2-heat", title: "松下 2 · 制热 24°C", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_2:heat:24"),
        HomeQuickActionItem(id: "ac-pana2-up", title: "松下 2 · 升温 +1°C", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_2:temp_up"),
        HomeQuickActionItem(id: "ac-pana2-down", title: "松下 2 · 降温 -1°C", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_2:temp_down"),
        HomeQuickActionItem(id: "ac-pana2-off", title: "松下 2 · 关机", text: "", category: "❄️ 空调", deviceCommand: "ac_panasonic_2:off"),
        HomeQuickActionItem(id: "ac-all-off", title: "全部空调 · 一键关机", text: "", category: "❄️ 空调", deviceCommand: "ac_all:off"),

        // 🏠 家庭语音快捷指令
        HomeQuickActionItem(id: "pause", title: "暂停播放", text: "暂停播放", category: "🏠 快捷"),
        HomeQuickActionItem(id: "resume", title: "继续播放", text: "继续播放", category: "🏠 快捷"),
        HomeQuickActionItem(id: "next-track", title: "下一首歌", text: "下一首", category: "🏠 快捷"),
        HomeQuickActionItem(id: "weather", title: "今天天气", text: "今天天气怎么样", category: "🏠 快捷"),
        HomeQuickActionItem(id: "schedule", title: "今日日程与待办", text: "我今天有什么日程", category: "🏠 快捷"),
        HomeQuickActionItem(id: "status", title: "查屏幕亮度与音量", text: "现在亮度多少", category: "🏠 快捷"),
        HomeQuickActionItem(id: "stand-down", title: "抑制远场唤醒", text: "__stand_down__", category: "🏠 快捷"),

        // 📱 手机遥控（Android ADB + iPhone Mirroring）
        HomeQuickActionItem(id: "target-android-1", title: "接管主力 Android 按键遥控", text: "", category: "📱 手机", deviceCommand: "control_target:switch:android_primary"),
        HomeQuickActionItem(id: "android-1-battery", title: "主力 Android · 查看电量", text: "", category: "📱 手机", deviceCommand: "android_primary:battery"),
        HomeQuickActionItem(id: "target-android-2", title: "接管备用 Android 按键遥控", text: "", category: "📱 手机", deviceCommand: "control_target:switch:android_secondary"),
        HomeQuickActionItem(id: "android-2-home", title: "备用 Android · 返回主页", text: "", category: "📱 手机", deviceCommand: "android_secondary:home"),
        HomeQuickActionItem(id: "target-iphone", title: "接管 iPhone 镜像遥控", text: "", category: "📱 手机", deviceCommand: "control_target:switch:iphone"),
        HomeQuickActionItem(id: "iphone-open", title: "iPhone · 打开镜像窗口", text: "", category: "📱 手机", deviceCommand: "iphone:open"),
        HomeQuickActionItem(id: "iphone-close", title: "iPhone · 关闭镜像窗口", text: "", category: "📱 手机", deviceCommand: "iphone:close"),
        HomeQuickActionItem(id: "target-local", title: "切回本机 Mac 遥控", text: "", category: "📱 手机", deviceCommand: "control_target:switch:local"),

        // 💻 电脑遥控（本机 Mac + 远程 SSH Mac）
        HomeQuickActionItem(id: "target-remote-mac", title: "接管远程 Mac 按键遥控", text: "", category: "💻 电脑", deviceCommand: "control_target:switch:remote_mac"),
        HomeQuickActionItem(id: "local-vol-up", title: "本机 Mac · 音量 +", text: "", category: "💻 电脑", deviceCommand: "local_mac:volume_up"),
        HomeQuickActionItem(id: "local-vol-down", title: "本机 Mac · 音量 -", text: "", category: "💻 电脑", deviceCommand: "local_mac:volume_down"),
        HomeQuickActionItem(id: "local-mute", title: "本机 Mac · 静音切换", text: "", category: "💻 电脑", deviceCommand: "local_mac:mute"),
        HomeQuickActionItem(id: "local-swap", title: "本机 Mac · 切换屏幕焦点", text: "", category: "💻 电脑", deviceCommand: "local_mac:swap_screen"),
        HomeQuickActionItem(id: "remote-vol-up", title: "远程 Mac · 音量 +", text: "", category: "💻 电脑", deviceCommand: "remote_mac:volume_up"),
        HomeQuickActionItem(id: "remote-vol-down", title: "远程 Mac · 音量 -", text: "", category: "💻 电脑", deviceCommand: "remote_mac:volume_down"),
        HomeQuickActionItem(id: "remote-play-pause", title: "远程 Mac · 播放 / 暂停", text: "", category: "💻 电脑", deviceCommand: "remote_mac:play_pause"),
        HomeQuickActionItem(id: "remote-lock", title: "远程 Mac · 息屏锁屏", text: "", category: "💻 电脑", deviceCommand: "remote_mac:off")
    ]
}

public enum RemoteControlTarget: Equatable, Codable, Sendable {
    case localMac
    case device(id: String, name: String, kind: String)

    public var id: String {
        switch self {
        case .localMac: return "local"
        case .device(let id, _, _): return id
        }
    }

    public var displayName: String {
        switch self {
        case .localMac: return "本机电脑"
        case .device(_, let name, _): return name
        }
    }

    public var kind: String {
        switch self {
        case .localMac: return "local"
        case .device(_, _, let kind): return kind
        }
    }
}

public enum OverlayMode: Equatable, Sendable {
    case none
    case approval(ApprovalRequest)
    case appSwitcher(selectedIndex: Int, apps: [AppSurfaceProfile])
    case cannedPrompts(selectedIndex: Int, prompts: [CannedPromptItem])
    case homeQuickActions(selectedIndex: Int, actions: [HomeQuickActionItem])
    case cheatsheet
}

public struct StagedDraft: Equatable, Sendable {
    public let token: String
    public let text: String
    public let target: TargetSnapshot
    public let insertedAt: TimeInterval

    public init(token: String, text: String, target: TargetSnapshot, insertedAt: TimeInterval) {
        self.token = token
        self.text = text
        self.target = target
        self.insertedAt = insertedAt
    }
}

public struct PendingDraftInsertion: Equatable, Sendable {
    public let token: String
    public let text: String
    public let target: TargetSnapshot
    public let focusGeneration: UInt64
    public let displayName: String
}

public struct VoiceSessionAuthorization: Equatable, Sendable {
    public let sessionID: String
    public let target: TargetSnapshot
    public let focusGeneration: UInt64
    public let destination: VoiceSessionDestination

    public init(
        sessionID: String,
        target: TargetSnapshot,
        focusGeneration: UInt64,
        destination: VoiceSessionDestination = .codingDraft
    ) {
        self.sessionID = sessionID
        self.target = target
        self.focusGeneration = focusGeneration
        self.destination = destination
    }
}

public enum PolicyEffect: Equatable, Sendable {
    case invalidateActiveGestures
    case startVoiceCapture(sessionID: String, target: TargetSnapshot)
    case stopVoiceCapture(cancel: Bool)
    case insertDraft(token: String, text: String, target: TargetSnapshot)
    case sendReturn(target: TargetSnapshot)
    case sendConfirmReturn(target: TargetSnapshot)
    case sendEscape(target: TargetSnapshot)
    case sendCtrlC(target: TargetSnapshot)
    case scroll(direction: ScrollDirection, target: TargetSnapshot, useTerminalScrollbackBinding: Bool)
    case arrowKey(direction: ScrollDirection, target: TargetSnapshot)
    case switchApp(bundleID: String)
    case resolveApproval(requestID: String, decision: ApprovalDecision)
    case passthroughApproval(requestID: String)
    case homeVoicePrewarm
    case homeVoiceAsk(text: String, audible: Bool)
    case homeVoiceStandDown
    case homeVoiceToggleFarFieldPause
    case homeVoiceSmartMuteOrPause
    case cancelPendingHomeVoice
    case cancelPendingDeviceControl
    case deviceControl(command: String, title: String)
    case showToast(message: String)
    case updateHUD
}

public enum ScrollDirection: String, Equatable, Sendable {
    case up
    case down
}

public enum ApprovalDecision: String, Equatable, Sendable {
    case allow
    case deny
}

public enum MicInputMode: String, Codable, Sendable {
    case holdToTalk
    case tapToToggle
}

public enum VoiceAuthorizationRejectReason: String, Error, Equatable, Sendable {
    case locked
    case secureInput
    case overlayActive
    case alreadyRecording
    case homeVoiceUnavailable
    case codingFocusUnresolved
    case accessibilityRequired
}

public struct PolicyResult: Equatable, Sendable {
    public var effects: [PolicyEffect]
    public init(effects: [PolicyEffect] = []) {
        self.effects = effects
    }
}

/// Pure, deterministic controller coordinating Layer A approvals, Layer B coding controls,
/// TUI arrow mode, overlay navigation, focus tracking, and safety interlocks.
public final class ActionPolicyEngine {
    public static let homeVoiceTarget = TargetSnapshot(
        bundleID: "com.viberemote.home-voice",
        pid: 0,
        windowTitle: "家庭语音助理",
        focusedElementFingerprint: "",
        focusResolved: true,
        isSecureField: false
    )

    public var catalog: [String: AppSurfaceProfile]
    public var micMode: MicInputMode = .holdToTalk
    public var workMode: RemoteWorkMode = .auto
    public var homeVoiceAvailable: Bool = true
    public var deviceControlAvailable: Bool = true
    public var localComputerID: String = "local_mac"
    public var powerButtonControlsDevice: Bool = true
    public var accessibilityTrusted: Bool = true
    public private(set) var preToolUseApprovalEnabled: Bool = true
    public var qualificationTier: QualificationTier = .notQualified
    public var allowAllRemoteApprovals: Bool = true
    public var strictSafetyMode: Bool = false
    public var remoteLockGestureEnabled: Bool = false
    public var logRecoveryLayerBOptIn: Bool = false
    public var tuiArrowTimeoutSeconds: TimeInterval = 15.0
    public var draftReturnWindowSeconds: TimeInterval = 30.0
    public var elevatedHoldRequiredSeconds: TimeInterval = 0.80

    public private(set) var armed: Bool = true
    public private(set) var activeControlTarget: RemoteControlTarget = .localMac
    public private(set) var targetGeneration: UInt64 = 1
    public private(set) var secureInputActive: Bool = false
    public private(set) var isRecording: Bool = false
    public private(set) var activeVoiceSession: VoiceSessionAuthorization?
    public private(set) var pendingTranscriptionSessions: [String: VoiceSessionAuthorization] = [:]
    public var pendingTranscriptionSession: VoiceSessionAuthorization? {
        pendingTranscriptionSessions.values.first
    }
    public private(set) var overlay: OverlayMode = .none
    public private(set) var tuiArrowMode: Bool = false
    public private(set) var tuiArrowExpiresAt: TimeInterval?
    public private(set) var stagedDraft: StagedDraft?
    public private(set) var pendingDraftInsertion: PendingDraftInsertion?
    public private(set) var currentTarget: TargetSnapshot?
    public private(set) var focusGeneration: UInt64 = 1
    public private(set) var appGeneration: UInt64 = 1
    public private(set) var runningSwitchableApps: [AppSurfaceProfile] = []
    public private(set) var cannedPrompts: [CannedPromptItem] = CannedPromptItem.defaults
    public private(set) var homeQuickActions: [HomeQuickActionItem] = HomeQuickActionItem.defaults
    public private(set) var pendingApprovalQueue: [ApprovalRequest] = []

    private let clock: () -> TimeInterval
    private var homeMusicPausedToggle: Bool = false

    // Layer A button-down binding: an OK or Back press must originate AFTER the current request was displayed.
    private var boundApprovalDown: (requestID: String, source: InputSourceKind, gestureGen: UInt64, elevatedThresholdMet: Bool)?
    private var boundApprovalBackDown: (requestID: String, source: InputSourceKind, gestureGen: UInt64)?
    private var boundDirectConfirmDown: (target: TargetSnapshot, source: InputSourceKind, gestureGen: UInt64, appGen: UInt64, thresholdMet: Bool)?

    public var isApprovalHoldReady: Bool {
        (boundApprovalDown?.elevatedThresholdMet == true) || (boundDirectConfirmDown?.thresholdMet == true)
    }

    public init(
        catalog: [String: AppSurfaceProfile] = AppSurfaceProfile.defaultCatalog,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.catalog = catalog
        self.clock = clock
    }

    private func cancelAllVoiceSessions(into effects: inout [PolicyEffect]) -> Bool {
        guard isRecording || activeVoiceSession != nil || !pendingTranscriptionSessions.isEmpty else {
            return false
        }
        isRecording = false
        activeVoiceSession = nil
        pendingTranscriptionSessions.removeAll()
        effects.append(.stopVoiceCapture(cancel: true))
        return true
    }

    public func setArmed(_ newValue: Bool) -> PolicyResult {
        armed = newValue
        guard !newValue else {
            return PolicyResult(effects: [.updateHUD])
        }
        targetGeneration &+= 1
        var effects: [PolicyEffect] = [.invalidateActiveGestures, .cancelPendingHomeVoice, .cancelPendingDeviceControl]
        if case .approval(let active) = overlay {
            effects.append(.passthroughApproval(requestID: active.requestID))
        }
        for queued in pendingApprovalQueue {
            effects.append(.passthroughApproval(requestID: queued.requestID))
        }
        tuiArrowMode = false
        tuiArrowExpiresAt = nil
        stagedDraft = nil
        pendingDraftInsertion = nil
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        boundDirectConfirmDown = nil
        pendingApprovalQueue.removeAll()
        overlay = .none
        focusGeneration &+= 1
        _ = cancelAllVoiceSessions(into: &effects)
        effects.append(.showToast(message: "🔒 已锁定遥控器"))
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    public func setSecureInput(_ active: Bool) -> PolicyResult {
        secureInputActive = active
        guard active else { return PolicyResult() }
        return lockForUnsafeInput(toast: "安全输入已激活，遥控输入已暂停")
    }

    private func lockForUnsafeInput(toast: String) -> PolicyResult {
        targetGeneration &+= 1
        var effects: [PolicyEffect] = [.invalidateActiveGestures, .cancelPendingHomeVoice, .cancelPendingDeviceControl]
        if case .approval(let active) = overlay {
            effects.append(.passthroughApproval(requestID: active.requestID))
        }
        for queued in pendingApprovalQueue {
            effects.append(.passthroughApproval(requestID: queued.requestID))
        }
        _ = cancelAllVoiceSessions(into: &effects)
        tuiArrowMode = false
        tuiArrowExpiresAt = nil
        stagedDraft = nil
        pendingDraftInsertion = nil
        boundDirectConfirmDown = nil
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        pendingApprovalQueue.removeAll()
        overlay = .none
        focusGeneration &+= 1
        appGeneration &+= 1
        effects.append(.showToast(message: toast))
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    public func updateTarget(_ target: TargetSnapshot?, runningBundleIDs: [String] = []) -> PolicyResult {
        runningSwitchableApps = catalog.values
            .filter { runningBundleIDs.contains($0.bundleID) }
            .sorted { $0.displayName < $1.displayName }

        let appChanged: Bool
        if let prev = currentTarget, let next = target {
            appChanged = (prev.bundleID != next.bundleID) || (prev.pid != next.pid)
        } else {
            appChanged = (currentTarget != nil) || (target != nil)
        }

        let changed: Bool
        if let prev = currentTarget, let next = target {
            changed = !prev.matchesSurface(next)
        } else {
            changed = (currentTarget != nil) || (target != nil)
        }
        currentTarget = target

        if target?.isSecureField == true {
            return lockForUnsafeInput(toast: "检测到密码/安全输入框，遥控输入已暂停")
        }

        if changed {
            focusGeneration &+= 1
            if appChanged {
                appGeneration &+= 1
                boundDirectConfirmDown = nil
            }
            var effects: [PolicyEffect] = []
            // Preserve in-flight modal approval holds and same-app direct-confirm holds across terminal window-title spinner updates.
            let preserveHoldAcrossTitleChange: Bool
            if case .approval = overlay {
                preserveHoldAcrossTitleChange = true
            } else if overlay == .none && boundDirectConfirmDown != nil && !appChanged {
                preserveHoldAcrossTitleChange = true
            } else {
                preserveHoldAcrossTitleChange = false
            }
            if !preserveHoldAcrossTitleChange {
                effects.append(.invalidateActiveGestures)
            }
            stagedDraft = nil
            pendingDraftInsertion = nil
            if tuiArrowMode {
                tuiArrowMode = false
                tuiArrowExpiresAt = nil
                effects.append(.updateHUD)
            }
            let activeCoding = (activeVoiceSession?.destination == .codingDraft)
            let hasPendingCoding = pendingTranscriptionSessions.values.contains { $0.destination == .codingDraft }
            if activeCoding || hasPendingCoding {
                if activeCoding {
                    isRecording = false
                    activeVoiceSession = nil
                    effects.append(.stopVoiceCapture(cancel: true))
                }
                pendingTranscriptionSessions = pendingTranscriptionSessions.filter { $0.value.destination != .codingDraft }
                effects.append(.showToast(message: "焦点已切换，录音已取消"))
                effects.append(.updateHUD)
            }
            return PolicyResult(effects: effects)
        }
        return PolicyResult()
    }

    public func setWorkMode(_ newMode: RemoteWorkMode) -> PolicyResult {
        workMode = newMode
        targetGeneration &+= 1
        var effects: [PolicyEffect] = [.invalidateActiveGestures, .cancelPendingDeviceControl]
        if newMode == .codingOnly {
            activeControlTarget = .localMac
            effects.append(.cancelPendingHomeVoice)
        }
        tuiArrowMode = false
        tuiArrowExpiresAt = nil
        stagedDraft = nil
        pendingDraftInsertion = nil
        boundDirectConfirmDown = nil
        if case .approval = overlay {
            // Preserve active security approval modal across mode updates
        } else {
            overlay = .none
        }
        _ = cancelAllVoiceSessions(into: &effects)
        let msg: String
        switch newMode {
        case .auto: msg = "💻+🏠 智能联动模式"
        case .homeVoice: msg = "🏠 家庭语音模式（↑↓音量 ←→切歌 OK暂停）"
        case .codingOnly: msg = "💻 仅编程模式"
        }
        effects.append(.showToast(message: msg))
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    public func setControlTarget(_ target: RemoteControlTarget) -> PolicyResult {
        activeControlTarget = target
        targetGeneration &+= 1
        if case .device = target, workMode == .codingOnly {
            workMode = .auto
        }
        var effects: [PolicyEffect] = [.cancelPendingDeviceControl, .invalidateActiveGestures]
        _ = cancelAllVoiceSessions(into: &effects)
        tuiArrowMode = false
        tuiArrowExpiresAt = nil
        stagedDraft = nil
        pendingDraftInsertion = nil
        boundDirectConfirmDown = nil
        if case .approval = overlay {
            // Keep active security approval modal untouched
        } else {
            overlay = .none
        }
        let msg: String
        switch target {
        case .localMac:
            msg = "💻 已切回本机电脑遥控"
        case .device(_, let name, _):
            msg = "🎯 已接管 \(name)（长按 Back 退回电脑）"
        }
        effects.append(.showToast(message: msg))
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    @discardableResult
    private func promoteNextApprovalIfNeeded(now: TimeInterval) -> Bool {
        pendingApprovalQueue.removeAll { $0.expiresAt <= now || ($0.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled) }
        guard overlay == .none, !pendingApprovalQueue.isEmpty else {
            return false
        }
        let next = pendingApprovalQueue.removeFirst()
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        overlay = .approval(next)
        return true
    }

    public func setPreToolUseApprovalEnabled(_ enabled: Bool) -> (withdrawnIDs: [String], result: PolicyResult) {
        preToolUseApprovalEnabled = enabled
        guard !enabled else {
            return ([], PolicyResult())
        }
        var withdrawnIDs: [String] = []
        var changed = false
        var effects: [PolicyEffect] = []

        let queuedIDs = pendingApprovalQueue.filter { $0.hookMode == "pre_tool_use" }.map(\.requestID)
        if !queuedIDs.isEmpty {
            withdrawnIDs.append(contentsOf: queuedIDs)
            pendingApprovalQueue.removeAll { $0.hookMode == "pre_tool_use" }
            changed = true
        }

        if case .approval(let active) = overlay, active.hookMode == "pre_tool_use" {
            withdrawnIDs.insert(active.requestID, at: 0)
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: clock())
            effects.append(.invalidateActiveGestures)
            effects.append(.showToast(message: "已关闭 PreToolUse 审批，已转回原客户端确认"))
            changed = true
        }

        if changed {
            effects.append(.updateHUD)
        }
        return (withdrawnIDs, PolicyResult(effects: effects))
    }

    public func withdrawAllPendingApprovals() -> (withdrawnIDs: [String], result: PolicyResult) {
        var withdrawnIDs: [String] = []
        if case .approval(let active) = overlay {
            withdrawnIDs.append(active.requestID)
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
        }
        if !pendingApprovalQueue.isEmpty {
            withdrawnIDs.append(contentsOf: pendingApprovalQueue.map(\.requestID))
            pendingApprovalQueue.removeAll()
        }
        guard !withdrawnIDs.isEmpty else {
            return ([], PolicyResult())
        }
        return (withdrawnIDs, PolicyResult(effects: [.invalidateActiveGestures, .updateHUD]))
    }

    public func cancelActiveVoiceAuthorization(sessionID: String) {
        guard activeVoiceSession?.sessionID == sessionID else { return }
        isRecording = false
        activeVoiceSession = nil
    }

    public func consumeVoiceSessionSilently(sessionID: String) {
        pendingTranscriptionSessions.removeValue(forKey: sessionID)
        if activeVoiceSession?.sessionID == sessionID {
            activeVoiceSession = nil
            isRecording = false
        }
    }

    public func presentApprovalRequest(_ request: ApprovalRequest) -> PolicyResult {
        let now = clock()
        guard request.expiresAt > now else { return PolicyResult() }
        if request.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled {
            return PolicyResult()
        }
        if case .approval(let active) = overlay {
            if active.requestID == request.requestID {
                return PolicyResult()
            }
            if active.expiresAt <= now {
                boundApprovalDown = nil
                boundApprovalBackDown = nil
                overlay = .none
                if !pendingApprovalQueue.contains(where: { $0.requestID == request.requestID }) {
                    pendingApprovalQueue.append(request)
                }
                _ = promoteNextApprovalIfNeeded(now: now)
                targetGeneration &+= 1
                var effects: [PolicyEffect] = [.invalidateActiveGestures, .cancelPendingHomeVoice, .cancelPendingDeviceControl]
                _ = cancelAllVoiceSessions(into: &effects)
                effects.append(.updateHUD)
                return PolicyResult(effects: effects)
            } else {
                if !pendingApprovalQueue.contains(where: { $0.requestID == request.requestID }) {
                    pendingApprovalQueue.append(request)
                }
                return PolicyResult(effects: [.updateHUD])
            }
        }
        if pendingApprovalQueue.contains(where: { $0.requestID == request.requestID }) {
            return PolicyResult()
        }

        // Clear any bound OK/Back press and cancel in-flight voice capture / pending Home Voice when an approval modal takes precedence!
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        boundDirectConfirmDown = nil
        targetGeneration &+= 1
        overlay = .approval(request)
        var effects: [PolicyEffect] = [.invalidateActiveGestures, .cancelPendingHomeVoice, .cancelPendingDeviceControl]
        _ = cancelAllVoiceSessions(into: &effects)
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    public func expireOrWithdrawApproval(requestID: String) -> PolicyResult {
        let prevQueueCount = pendingApprovalQueue.count
        pendingApprovalQueue.removeAll { $0.requestID == requestID }
        if case .approval(let req) = overlay, req.requestID == requestID {
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: clock())
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        }
        if pendingApprovalQueue.count != prevQueueCount {
            return PolicyResult(effects: [.updateHUD])
        }
        return PolicyResult()
    }

    /// Clears pending button-to-approval bindings and active voice sessions when HID enrollment reloads.
    public func invalidateInputStateOnEnrollmentChange() -> PolicyResult {
        var effects: [PolicyEffect] = [.invalidateActiveGestures]
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        boundDirectConfirmDown = nil
        _ = cancelAllVoiceSessions(into: &effects)
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    public func tick() -> PolicyResult {
        expireStaleModes().result
    }

    private func expireStaleModes() -> (result: PolicyResult, approvalExpired: Bool) {
        let now = clock()
        var effects: [PolicyEffect] = []
        var approvalExpired = false
        if tuiArrowMode, let exp = tuiArrowExpiresAt, now >= exp {
            tuiArrowMode = false
            tuiArrowExpiresAt = nil
            effects.append(.invalidateActiveGestures)
            effects.append(.showToast(message: "已自动退出 TUI 方向键模式"))
            effects.append(.updateHUD)
        }
        if case .approval(let req) = overlay, now >= req.expiresAt {
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            approvalExpired = true
            effects.append(.invalidateActiveGestures)
            effects.append(.showToast(message: "审批请求已超时，交回终端确认"))
            effects.append(.updateHUD)
        }
        if let draft = stagedDraft, (now - draft.insertedAt) > draftReturnWindowSeconds {
            stagedDraft = nil
        }
        return (PolicyResult(effects: effects), approvalExpired)
    }

    /// Authorizes a BLE ATVV voice stream ONLY when armed, safe, and no modal overlay is active.
    public func authorizeIncomingVoiceStream() -> VoiceSessionAuthorization? {
        try? authorizeIncomingVoiceStreamResult().get()
    }

    public func authorizeIncomingVoiceStreamResult() -> Result<VoiceSessionAuthorization, VoiceAuthorizationRejectReason> {
        guard overlay == .none else { return .failure(.overlayActive) }
        guard !isRecording, activeVoiceSession == nil else { return .failure(.alreadyRecording) }
        guard armed else { return .failure(.locked) }
        guard !secureInputActive, currentTarget?.isSecureField != true else { return .failure(.secureInput) }

        let chosenDestination: VoiceSessionDestination
        let chosenTarget: TargetSnapshot
        if workMode != .codingOnly && activeControlTarget != .localMac && (deviceControlAvailable || homeVoiceAvailable) {
            chosenDestination = .homeVoice
            chosenTarget = Self.homeVoiceTarget
        } else {
            switch workMode {
            case .homeVoice:
                guard homeVoiceAvailable || deviceControlAvailable else { return .failure(.homeVoiceUnavailable) }
                chosenDestination = .homeVoice
                chosenTarget = Self.homeVoiceTarget
            case .codingOnly:
                guard accessibilityTrusted else { return .failure(.accessibilityRequired) }
                guard let target = verifiedAllowlistedTarget() else { return .failure(.codingFocusUnresolved) }
                chosenDestination = .codingDraft
                chosenTarget = target
            case .auto:
                if accessibilityTrusted, let target = verifiedAllowlistedTarget() {
                    chosenDestination = .codingDraft
                    chosenTarget = target
                } else if homeVoiceAvailable || deviceControlAvailable {
                    chosenDestination = .homeVoice
                    chosenTarget = Self.homeVoiceTarget
                } else if let current = currentTarget, catalog[current.bundleID] != nil {
                    return .failure(accessibilityTrusted ? .codingFocusUnresolved : .accessibilityRequired)
                } else {
                    return .failure(.homeVoiceUnavailable)
                }
            }
        }

        let session = VoiceSessionAuthorization(
            sessionID: UUID().uuidString,
            target: chosenTarget,
            focusGeneration: focusGeneration,
            destination: chosenDestination
        )
        isRecording = true
        activeVoiceSession = session
        return .success(session)
    }

    /// Transitions an active BLE voice session into pending ASR transcription without dropping authorization.
    public func beginVoiceTranscription(sessionID: String) {
        if let active = activeVoiceSession, active.sessionID == sessionID {
            isRecording = false
            pendingTranscriptionSessions[sessionID] = active
            activeVoiceSession = nil
        }
    }

    public func handleCompletedTranscription(
        sessionID: String,
        rawText: String,
        targetAtStart: TargetSnapshot,
        focusGenerationAtStart: UInt64
    ) -> PolicyResult {
        let authorizedSession: VoiceSessionAuthorization?
        if let pending = pendingTranscriptionSessions.removeValue(forKey: sessionID) {
            authorizedSession = pending
        } else if let active = activeVoiceSession, active.sessionID == sessionID {
            authorizedSession = active
            activeVoiceSession = nil
            isRecording = false
        } else {
            return PolicyResult(effects: [.showToast(message: "录音会话已结束或取消，忽略延迟识别结果")])
        }
        guard let active = authorizedSession else {
            return PolicyResult(effects: [.showToast(message: "录音会话无效")])
        }
        guard armed, !secureInputActive, currentTarget?.isSecureField != true else {
            return PolicyResult(effects: [.showToast(message: "遥控器已锁定或处于安全输入，草稿保留在浮窗")])
        }
        guard overlay == .none else {
            return PolicyResult(effects: [.showToast(message: "审批/交互浮层激活中，已忽略延迟语音结果")])
        }

        if active.destination == .homeVoice || targetAtStart.bundleID == Self.homeVoiceTarget.bundleID {
            guard workMode != .codingOnly else {
                return PolicyResult(effects: [.showToast(message: "已切回仅编程模式，忽略延迟家庭语音结果")])
            }
            let cleaned = TextSanitizer.sanitizeForDeviceVoice(rawText)
            guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return PolicyResult(effects: [.showToast(message: "未检测到有效语音指令")])
            }
            let toastSummary = cleaned.replacingOccurrences(of: "\n", with: " ")
            return PolicyResult(effects: [
                .homeVoiceAsk(text: cleaned, audible: true),
                .showToast(message: "🏠 \(toastSummary)"),
                .updateHUD
            ])
        }

        if workMode != .codingOnly && (homeVoiceAvailable || deviceControlAvailable),
           let wakeCommand = Self.extractHomeVoiceWakeCommand(from: rawText) {
            return PolicyResult(effects: [
                .homeVoiceAsk(text: wakeCommand, audible: true),
                .showToast(message: "🏠 \(wakeCommand)"),
                .updateHUD
            ])
        }

        guard focusGeneration == focusGenerationAtStart,
              focusGeneration == active.focusGeneration,
              let current = currentTarget,
              current.matchesSurface(targetAtStart),
              current.matchesSurface(active.target),
              current.focusResolved,
              !current.isSecureField,
              let profile = catalog[current.bundleID],
              profile.allowInteractiveLayerB else {
            return PolicyResult(effects: [.showToast(message: "焦点已变化（未写入）：\(rawText)")])
        }
        let cleaned = profile.isTerminal
            ? TextSanitizer.sanitizeForTerminal(rawText)
            : TextSanitizer.sanitizeForDesktopComposer(rawText, allowMultiline: true)
        guard !cleaned.isEmpty else {
            return PolicyResult(effects: [.showToast(message: "未检测到有效文本")])
        }

        // Clear any previous staged draft before attempting insertion; Return is armed ONLY after confirmed insertion!
        stagedDraft = nil
        let token = UUID().uuidString
        pendingDraftInsertion = PendingDraftInsertion(
            token: token,
            text: cleaned,
            target: current,
            focusGeneration: focusGeneration,
            displayName: profile.displayName
        )
        return PolicyResult(effects: [
            .insertDraft(token: token, text: cleaned, target: current),
            .updateHUD
        ])
    }

    /// Confirms whether a draft insertion actually succeeded in a verified surface before arming Return.
    public func confirmDraftInserted(token: String, verifiedAXInsertion: Bool, pastedUnconfirmed: Bool) -> PolicyResult {
        guard let pending = pendingDraftInsertion, pending.token == token else {
            return PolicyResult()
        }
        pendingDraftInsertion = nil

        guard verifiedAXInsertion else {
            stagedDraft = nil
            if pastedUnconfirmed {
                return PolicyResult(effects: [
                    .showToast(message: "草稿已粘贴至 \(pending.displayName)（未确认回读，按 Netflix 切 TUI 或键盘回车发送）"),
                    .updateHUD
                ])
            }
            return PolicyResult(effects: [
                .showToast(message: "草稿插入失败，未武装回车"),
                .updateHUD
            ])
        }

        guard armed, !secureInputActive,
              focusGeneration == pending.focusGeneration,
              let current = currentTarget,
              current.matchesSurface(pending.target),
              !current.isSecureField else {
            stagedDraft = nil
            return PolicyResult(effects: [.showToast(message: "焦点已变化，未武装回车"), .updateHUD])
        }

        stagedDraft = StagedDraft(token: token, text: pending.text, target: current, insertedAt: clock())
        return PolicyResult(effects: [
            .showToast(message: "草稿已插入 \(pending.displayName)（按 OK 发送）"),
            .updateHUD
        ])
    }

    public func handleGesture(_ event: GestureEvent) -> PolicyResult {
        let expiry = expireStaleModes()
        var combined = expiry.result.effects

        if expiry.approvalExpired {
            switch event {
            case .down, .upAfterCancel:
                break
            case .shortPress, .longPressTriggered, .longPressReleased, .repeatTick:
                // Never route a release/repeat belonging to an expired approval into the newly promoted request or underlying surface.
                return PolicyResult(effects: combined)
            }
        }

        let routeResult: PolicyResult
        switch event {
        case .down(let button, let source, let gen):
            routeResult = handleDown(button: button, source: source, generation: gen)

        case .shortPress(let button, let source, let gen, let holdDuration):
            routeResult = handleShortPress(button: button, source: source, generation: gen, holdDuration: holdDuration)

        case .longPressTriggered(let button, let threshold, let source, let gen):
            routeResult = handleLongPressTriggered(button: button, threshold: threshold, source: source, generation: gen)

        case .longPressReleased(let button, let holdDuration, let source, let gen):
            routeResult = handleLongPressReleased(button: button, holdDuration: holdDuration, source: source, generation: gen)

        case .repeatTick(let button, let source, _):
            routeResult = handleRepeatTick(button: button, source: source)

        case .upAfterCancel(let button, _, _):
            if button == .ok {
                boundApprovalDown = nil
                boundDirectConfirmDown = nil
            } else if button == .back {
                boundApprovalBackDown = nil
            }
            if button == .mic && micMode == .holdToTalk && isRecording {
                isRecording = false
                activeVoiceSession = nil
                routeResult = PolicyResult(effects: [.stopVoiceCapture(cancel: false), .updateHUD])
            } else {
                routeResult = PolicyResult()
            }
        }
        combined.append(contentsOf: routeResult.effects)
        return PolicyResult(effects: combined)
    }

    // MARK: - Private Gesture Routing

    private func handleDown(button: RemoteButton, source: InputSourceKind, generation: UInt64) -> PolicyResult {
        if button == .mic {
            return handleMicDown()
        }
        if case .approval(let req) = overlay {
            boundDirectConfirmDown = nil
            let validSource = (qualificationTier == .native && source == .iohid && armed && !secureInputActive && currentTarget?.isSecureField != true && clock() < req.expiresAt)
            if button == .ok {
                boundApprovalDown = validSource ? (req.requestID, source, generation, false) : nil
            } else if button == .back {
                boundApprovalBackDown = validSource ? (req.requestID, source, generation) : nil
            }
        } else if overlay == .none, button == .ok, activeControlTarget == .localMac {
            if isLayerBAllowed(source: source), armed, !secureInputActive,
               let current = verifiedAllowlistedAppTarget() {
                boundDirectConfirmDown = (current, source, generation, appGeneration, false)
            } else {
                boundDirectConfirmDown = nil
            }
        }
        return PolicyResult()
    }

    private func handleMicDown() -> PolicyResult {
        guard armed, !secureInputActive else {
            return PolicyResult(effects: [.showToast(message: "遥控器已锁定")])
        }
        if micMode == .tapToToggle && isRecording {
            isRecording = false
            activeVoiceSession = nil
            return PolicyResult(effects: [.stopVoiceCapture(cancel: false), .updateHUD])
        }
        guard let session = authorizeIncomingVoiceStream() else {
            return PolicyResult(effects: [.showToast(message: "请先聚焦允许的编码输入框")])
        }
        var effects: [PolicyEffect] = [.startVoiceCapture(sessionID: session.sessionID, target: session.target), .updateHUD]
        if session.destination == .homeVoice {
            effects.insert(.homeVoicePrewarm, at: 0)
        }
        return PolicyResult(effects: effects)
    }

    private func handleShortPress(button: RemoteButton, source: InputSourceKind, generation: UInt64, holdDuration: TimeInterval) -> PolicyResult {
        if button == .mic {
            if micMode == .holdToTalk && isRecording {
                isRecording = false
                activeVoiceSession = nil
                return PolicyResult(effects: [.stopVoiceCapture(cancel: false), .updateHUD])
            }
            return PolicyResult()
        }

        guard armed, !secureInputActive, currentTarget?.isSecureField != true else {
            return PolicyResult(effects: [.showToast(message: "遥控器已锁定或处于安全输入框")])
        }

        // Overlay-first precedence: modal overlays consume ALL presses and never leak to foreground apps.
        switch overlay {
        case .approval(let req):
            return handleApprovalOverlayShortPress(button: button, source: source, generation: generation, request: req)
        case .appSwitcher(let index, let apps):
            return handleAppSwitcherShortPress(button: button, index: index, apps: apps, source: source)
        case .cannedPrompts(let index, let prompts):
            return handleCannedPromptsShortPress(button: button, index: index, prompts: prompts, source: source)
        case .homeQuickActions(let index, let actions):
            return handleHomeQuickActionsShortPress(button: button, index: index, actions: actions, source: source)
        case .cheatsheet:
            if button == .back || button == .ok || button == .netflix {
                overlay = .none
                return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
            }
            return PolicyResult()
        case .none:
            break
        }

        guard isLayerBAllowed(source: source) else {
            return PolicyResult(effects: [.showToast(message: "请先完成硬件验收或开启日志兼容控制")])
        }

        if workMode != .codingOnly, case .device(let devID, let devName, let devKind) = activeControlTarget, deviceControlAvailable {
            switch button {
            case .input:
                return setControlTarget(.localMac)
            case .up:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):up", title: "\(devName) 上")])
            case .down:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):down", title: "\(devName) 下")])
            case .left:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):left", title: "\(devName) 左")])
            case .right:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):right", title: "\(devName) 右")])
            case .ok:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):ok", title: "\(devName) 确认")])
            case .back:
                var backEffects: [PolicyEffect] = []
                if cancelAllVoiceSessions(into: &backEffects) {
                    backEffects.append(.showToast(message: "已取消录音/转写"))
                    backEffects.append(.updateHUD)
                    return PolicyResult(effects: backEffects)
                }
                return PolicyResult(effects: [.deviceControl(command: "\(devID):back", title: "\(devName) 返回")])
            case .home:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):home", title: "\(devName) 主页")])
            case .youtube:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):recents", title: "\(devName) 多任务")])
            case .netflix:
                let op = (devKind == "android") ? "toggle_nav" : "spotlight"
                let title = (devKind == "android") ? "\(devName) 切换导航模式" : "\(devName) 聚焦搜索"
                return PolicyResult(effects: [.deviceControl(command: "\(devID):\(op)", title: title)])
            case .volumeUp:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):volume_up", title: "\(devName) 音量 +")])
            case .volumeDown:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):volume_down", title: "\(devName) 音量 -")])
            case .mute:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):mute", title: "\(devName) 静音")])
            case .power:
                return PolicyResult(effects: [.deviceControl(command: "\(devID):power", title: "\(devName) 电源")])
            default:
                return PolicyResult()
            }
        }

        // Home-voice-capable seized keys active only outside .codingOnly mode
        if workMode != .codingOnly {
            switch button {
            case .input:
                return setWorkMode(workMode == .homeVoice ? .auto : .homeVoice)

            case .volumeUp:
                if homeVoiceAvailable {
                    return PolicyResult(effects: [.homeVoiceAsk(text: "音量调大一点", audible: false), .showToast(message: "🔊 音量 +")])
                }
                if deviceControlAvailable {
                    return PolicyResult(effects: [.deviceControl(command: "\(localComputerID):volume_up", title: "电脑音量 +")])
                }
                return PolicyResult()

            case .volumeDown:
                if homeVoiceAvailable {
                    return PolicyResult(effects: [.homeVoiceAsk(text: "音量调小一点", audible: false), .showToast(message: "🔉 音量 -")])
                }
                if deviceControlAvailable {
                    return PolicyResult(effects: [.deviceControl(command: "\(localComputerID):volume_down", title: "电脑音量 -")])
                }
                return PolicyResult()

            case .mute:
                if homeVoiceAvailable {
                    return PolicyResult(effects: [.homeVoiceSmartMuteOrPause])
                }
                if deviceControlAvailable {
                    return PolicyResult(effects: [.deviceControl(command: "\(localComputerID):mute", title: "电脑静音")])
                }
                return PolicyResult()

            case .power:
                if deviceControlAvailable && powerButtonControlsDevice {
                    return PolicyResult(effects: [.deviceControl(command: "power:toggle", title: "电源开关")])
                }
                guard homeVoiceAvailable else { return PolicyResult() }
                return PolicyResult(effects: [.homeVoiceToggleFarFieldPause])

            default:
                break
            }
        } else if button == .mute || button == .volumeUp || button == .volumeDown || button == .power || button == .input {
            return PolicyResult()
        }

        if workMode == .homeVoice && overlay == .none {
            switch button {
            case .back:
                var backEffects: [PolicyEffect] = []
                if cancelAllVoiceSessions(into: &backEffects) {
                    backEffects.append(.showToast(message: "已取消录音/转写"))
                    backEffects.append(.updateHUD)
                    return PolicyResult(effects: backEffects)
                }
                workMode = .auto
                return PolicyResult(effects: [.invalidateActiveGestures, .homeVoiceStandDown, .showToast(message: "🏠 返回智能模式"), .updateHUD])
            case .left:
                return PolicyResult(effects: [.homeVoiceAsk(text: "上一首", audible: false), .showToast(message: "⏮ 上一首")])
            case .right:
                return PolicyResult(effects: [.homeVoiceAsk(text: "下一首", audible: false), .showToast(message: "⏭ 下一首")])
            case .up:
                return PolicyResult(effects: [.homeVoiceAsk(text: "音量调大一点", audible: false), .showToast(message: "🔊 音量 +")])
            case .down:
                return PolicyResult(effects: [.homeVoiceAsk(text: "音量调小一点", audible: false), .showToast(message: "🔉 音量 -")])
            case .ok:
                homeMusicPausedToggle.toggle()
                let cmd = homeMusicPausedToggle ? "暂停播放" : "继续播放"
                let toast = homeMusicPausedToggle ? "⏸ 暂停播放" : "▶ 继续播放"
                return PolicyResult(effects: [.homeVoiceAsk(text: cmd, audible: false), .showToast(message: toast)])
            case .home:
                let apps = runningSwitchableApps.isEmpty ? Array(catalog.values.sorted { $0.displayName < $1.displayName }) : runningSwitchableApps
                overlay = .appSwitcher(selectedIndex: 0, apps: apps)
                return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
            default:
                return PolicyResult()
            }
        }

        switch button {
        case .back:
            var backEffects: [PolicyEffect] = []
            if cancelAllVoiceSessions(into: &backEffects) {
                backEffects.append(.showToast(message: "已取消录音/转写"))
                backEffects.append(.updateHUD)
                return PolicyResult(effects: backEffects)
            }
            if tuiArrowMode {
                tuiArrowMode = false
                tuiArrowExpiresAt = nil
                return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "已退出 TUI 方向键模式"), .updateHUD])
            }
            guard let target = verifiedAllowlistedAppTarget() else { return PolicyResult() }
            return PolicyResult(effects: [.sendEscape(target: target), .showToast(message: "Esc → \(displayName(target))")])

        case .home:
            let apps = runningSwitchableApps.isEmpty ? Array(catalog.values.sorted { $0.displayName < $1.displayName }) : runningSwitchableApps
            overlay = .appSwitcher(selectedIndex: 0, apps: apps)
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])

        case .youtube:
            overlay = .cannedPrompts(selectedIndex: 0, prompts: cannedPrompts)
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])

        case .netflix:
            guard verifiedAllowlistedAppTarget() != nil else {
                return PolicyResult(effects: [.showToast(message: "当前不在支持的应用中")])
            }
            tuiArrowMode.toggle()
            tuiArrowExpiresAt = tuiArrowMode ? (clock() + tuiArrowTimeoutSeconds) : nil
            let msg = tuiArrowMode ? "↑↓ TUI · OK ↵（15s 自动退出）" : "已切回滚动模式"
            return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: msg), .updateHUD])

        case .left, .right:
            return PolicyResult()

        case .up, .down:
            return handleUpDown(direction: button == .up ? .up : .down)

        case .ok:
            if tuiArrowMode, let target = verifiedAllowlistedAppTarget() {
                tuiArrowMode = false
                tuiArrowExpiresAt = nil
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .sendReturn(target: target),
                    .showToast(message: "⏎ 已确认 → \(displayName(target))"),
                    .updateHUD
                ])
            }
            guard let target = verifiedAllowlistedTarget() else { return PolicyResult() }
            if let draft = stagedDraft, draft.target.matchesSurface(target), (clock() - draft.insertedAt) <= draftReturnWindowSeconds {
                stagedDraft = nil
                return PolicyResult(effects: [
                    .sendReturn(target: target),
                    .showToast(message: "⏎ 已发送 → \(displayName(target))"),
                    .updateHUD
                ])
            }
            return PolicyResult(effects: [.showToast(message: "空闲态忽略短按 OK（长按 OK ≥0.8s 可直接批准当前终端）")])

        default:
            return PolicyResult()
        }
    }

    private func handleLongPressTriggered(button: RemoteButton, threshold: TimeInterval, source: InputSourceKind, generation: UInt64) -> PolicyResult {
        if button == .mute && threshold >= 0.75 {
            guard remoteLockGestureEnabled || strictSafetyMode else {
                return PolicyResult()
            }
            guard isLayerBAllowed(source: source) else {
                return PolicyResult()
            }
            return setArmed(false)
        }

        guard armed, !secureInputActive, currentTarget?.isSecureField != true else { return PolicyResult() }

        // Modal overlays consume long-presses cleanly and NEVER leak Ctrl+C or mode switches behind the overlay.
        switch overlay {
        case .approval(let req):
            if button == .ok {
                guard qualificationTier == .native, source == .iohid else {
                    boundApprovalDown = nil
                    return PolicyResult(effects: [.showToast(message: "仅通过原生验收的设备可批准工具请求")])
                }
                guard let bound = boundApprovalDown,
                      bound.requestID == req.requestID,
                      bound.source == .iohid,
                      bound.gestureGen == generation,
                      threshold >= elevatedHoldRequiredSeconds else {
                    return PolicyResult(effects: [.showToast(message: "请在新请求出现后重新长按 OK ≥0.8s")])
                }
                let riskAllowed = (req.risk == .low || req.risk == .elevated)
                    || (allowAllRemoteApprovals && (req.risk == .destructive || req.risk == .unknown))
                if riskAllowed {
                    boundApprovalDown = (bound.requestID, bound.source, bound.gestureGen, true)
                    return PolicyResult(effects: [.showToast(message: "✓ 已达长按阈值，松开 OK 即批准（\(req.toolName)）"), .updateHUD])
                }
                boundApprovalDown = nil
                return PolicyResult(effects: [.showToast(message: "高危/未知操作禁止遥控批准，请在菜单栏开启全终端批准或回键盘确认"), .updateHUD])
            }
            return PolicyResult()

        case .appSwitcher, .cannedPrompts, .homeQuickActions, .cheatsheet:
            return PolicyResult()

        case .none:
            break
        }

        guard isLayerBAllowed(source: source) else { return PolicyResult() }

        if button == .power && threshold >= 0.75 && deviceControlAvailable {
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .deviceControl(command: "tv:power", title: "电视电源开关")
            ])
        }

        if button == .ok && threshold >= elevatedHoldRequiredSeconds {
            guard let current = verifiedAllowlistedAppTarget() else {
                boundDirectConfirmDown = nil
                return PolicyResult(effects: [.showToast(message: "当前窗口不在终端/编码白名单中（按 Home 切换窗口）"), .updateHUD])
            }
            guard accessibilityTrusted else {
                boundDirectConfirmDown = nil
                return PolicyResult(effects: [.showToast(message: "⚠️ 需先授权辅助功能权限才能向终端发回车批准（点顶部菜单栏 🎙 授权）"), .updateHUD])
            }
            guard let bound = boundDirectConfirmDown,
                  bound.source == source,
                  bound.gestureGen == generation,
                  bound.appGen == appGeneration,
                  bound.target.bundleID == current.bundleID,
                  bound.target.pid == current.pid else {
                return PolicyResult(effects: [.showToast(message: "请重新长按 OK ≥0.8s 确认"), .updateHUD])
            }
            boundDirectConfirmDown = (bound.target, bound.source, bound.gestureGen, bound.appGen, true)
            return PolicyResult(effects: [.showToast(message: "✓ 已达长按阈值，松开 OK 即向 \(displayName(current)) 发送回车批准"), .updateHUD])
        }

        if button == .input && threshold >= 0.75 {
            overlay = .homeQuickActions(selectedIndex: 0, actions: homeQuickActions)
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        }

        if button == .netflix {
            overlay = .cheatsheet
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        }

        if button == .back && threshold >= 0.75 {
            if activeControlTarget != .localMac {
                return setControlTarget(.localMac)
            }
            guard workMode != .homeVoice,
                  let target = verifiedAllowlistedAppTarget(),
                  catalog[target.bundleID]?.isTerminal == true else {
                return PolicyResult()
            }
            tuiArrowMode = false
            tuiArrowExpiresAt = nil
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .sendCtrlC(target: target),
                .showToast(message: "⌃C 中断 → \(displayName(target))"),
                .updateHUD
            ])
        }

        if case .device = activeControlTarget {
            return PolicyResult()
        }

        return PolicyResult()
    }

    private func handleLongPressReleased(button: RemoteButton, holdDuration: TimeInterval, source: InputSourceKind, generation: UInt64) -> PolicyResult {
        if case .approval(let req) = overlay, button == .ok {
            let bound = boundApprovalDown
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            let riskAllowed = (req.risk == .low || req.risk == .elevated)
                || (allowAllRemoteApprovals && (req.risk == .destructive || req.risk == .unknown))
            guard qualificationTier == .native,
                  source == .iohid,
                  armed, !secureInputActive, currentTarget?.isSecureField != true,
                  riskAllowed,
                  !(req.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled),
                  let bound,
                  bound.requestID == req.requestID,
                  bound.source == .iohid,
                  bound.gestureGen == generation,
                  bound.elevatedThresholdMet,
                  holdDuration >= elevatedHoldRequiredSeconds,
                  clock() < req.expiresAt else {
                return PolicyResult()
            }
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: clock())
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .resolveApproval(requestID: req.requestID, decision: .allow),
                .showToast(message: "✓ 已批准请求（\(req.toolName)）"),
                .updateHUD
            ])
        }
        if case .none = overlay, button == .ok, activeControlTarget == .localMac {
            let bound = boundDirectConfirmDown
            boundDirectConfirmDown = nil
            guard armed, !secureInputActive,
                  accessibilityTrusted,
                  isLayerBAllowed(source: source),
                  let current = verifiedAllowlistedAppTarget(),
                  let bound,
                  bound.thresholdMet,
                  bound.source == source,
                  bound.gestureGen == generation,
                  bound.appGen == appGeneration,
                  bound.target.bundleID == current.bundleID,
                  bound.target.pid == current.pid,
                  holdDuration >= elevatedHoldRequiredSeconds else {
                return PolicyResult()
            }
            tuiArrowMode = false
            tuiArrowExpiresAt = nil
            stagedDraft = nil
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .sendConfirmReturn(target: current),
                .showToast(message: "⏎ 已批准确认 → \(displayName(current))"),
                .updateHUD
            ])
        }
        return PolicyResult()
    }

    private func handleRepeatTick(button: RemoteButton, source: InputSourceKind) -> PolicyResult {
        guard armed, !secureInputActive, overlay == .none, !tuiArrowMode else {
            return PolicyResult()
        }
        guard isLayerBAllowed(source: source) else { return PolicyResult() }
        guard button == .up || button == .down else { return PolicyResult() }
        if workMode != .codingOnly, case .device(let devID, let devName, _) = activeControlTarget, deviceControlAvailable {
            let op = (button == .up) ? "up" : "down"
            let title = (button == .up) ? "\(devName) 上" : "\(devName) 下"
            return PolicyResult(effects: [.deviceControl(command: "\(devID):\(op)", title: title)])
        }
        guard workMode != .homeVoice else {
            return PolicyResult()
        }
        return handleUpDown(direction: button == .up ? .up : .down)
    }

    private func handleUpDown(direction: ScrollDirection) -> PolicyResult {
        if tuiArrowMode, let target = verifiedAllowlistedAppTarget() {
            tuiArrowExpiresAt = clock() + tuiArrowTimeoutSeconds
            return PolicyResult(effects: [.arrowKey(direction: direction, target: target)])
        }
        guard let target = verifiedAllowlistedAppTarget() else { return PolicyResult() }
        let isTerminal = catalog[target.bundleID]?.isTerminal == true
        return PolicyResult(effects: [
            .scroll(direction: direction, target: target, useTerminalScrollbackBinding: isTerminal)
        ])
    }

    private func handleApprovalOverlayShortPress(
        button: RemoteButton,
        source: InputSourceKind,
        generation: UInt64,
        request: ApprovalRequest
    ) -> PolicyResult {
        let now = clock()
        guard now < request.expiresAt else {
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "审批请求已过期"), .updateHUD])
        }
        // Source & native-qualification gate BEFORE ANY Layer A decision (including Back denial!)
        guard qualificationTier == .native, source == .iohid else {
            return PolicyResult(effects: [.showToast(message: "未完成原生验收或非原生通道，不可响应审批")])
        }
        switch button {
        case .back:
            defer { boundApprovalBackDown = nil }
            guard let bound = boundApprovalBackDown,
                  bound.requestID == request.requestID,
                  bound.source == .iohid,
                  bound.gestureGen == generation else {
                return PolicyResult(effects: [.showToast(message: "请在该审批出现后重新按下 Back")])
            }
            boundApprovalDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .resolveApproval(requestID: request.requestID, decision: .deny),
                .showToast(message: "✕ 已拒绝请求（\(request.toolName)）"),
                .updateHUD
            ])
        case .ok:
            defer { boundApprovalDown = nil }
            guard let bound = boundApprovalDown,
                  bound.requestID == request.requestID,
                  bound.source == .iohid,
                  bound.gestureGen == generation else {
                return PolicyResult(effects: [.showToast(message: "请在该审批出现后重新按下 OK")])
            }
            switch request.risk {
            case .low:
                guard !(request.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled) else {
                    boundApprovalBackDown = nil
                    overlay = .none
                    _ = promoteNextApprovalIfNeeded(now: now)
                    return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "PreToolUse 审批已关闭"), .updateHUD])
                }
                boundApprovalBackDown = nil
                overlay = .none
                _ = promoteNextApprovalIfNeeded(now: now)
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .resolveApproval(requestID: request.requestID, decision: .allow),
                    .showToast(message: "✓ 已批准请求（\(request.toolName)）"),
                    .updateHUD
                ])
            case .elevated:
                if !strictSafetyMode && allowAllRemoteApprovals {
                    guard !(request.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled) else {
                        boundApprovalBackDown = nil
                        overlay = .none
                        _ = promoteNextApprovalIfNeeded(now: now)
                        return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "PreToolUse 审批已关闭"), .updateHUD])
                    }
                    boundApprovalBackDown = nil
                    overlay = .none
                    _ = promoteNextApprovalIfNeeded(now: now)
                    return PolicyResult(effects: [
                        .invalidateActiveGestures,
                        .resolveApproval(requestID: request.requestID, decision: .allow),
                        .showToast(message: "✓ 已批准请求（\(request.toolName)）"),
                        .updateHUD
                    ])
                }
                return PolicyResult(effects: [.showToast(message: "请长按 OK ≥0.8s 后松开批准（\(request.toolName)）")])
            case .destructive, .unknown:
                if allowAllRemoteApprovals {
                    if !strictSafetyMode {
                        guard !(request.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled) else {
                            boundApprovalBackDown = nil
                            overlay = .none
                            _ = promoteNextApprovalIfNeeded(now: now)
                            return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "PreToolUse 审批已关闭"), .updateHUD])
                        }
                        boundApprovalBackDown = nil
                        overlay = .none
                        _ = promoteNextApprovalIfNeeded(now: now)
                        return PolicyResult(effects: [
                            .invalidateActiveGestures,
                            .resolveApproval(requestID: request.requestID, decision: .allow),
                            .showToast(message: "✓ 已批准请求（\(request.toolName)）"),
                            .updateHUD
                        ])
                    }
                    return PolicyResult(effects: [.showToast(message: "高危/未知操作请长按 OK ≥0.8s 后松开批准（\(request.toolName)）")])
                }
                return PolicyResult(effects: [.showToast(message: "高危/未知操作禁止遥控批准，请回键盘确认")])
            }
        default:
            return PolicyResult()
        }
    }

    private func handleAppSwitcherShortPress(button: RemoteButton, index: Int, apps: [AppSurfaceProfile], source: InputSourceKind) -> PolicyResult {
        guard !apps.isEmpty else {
            overlay = .none
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        }
        switch button {
        case .up, .left:
            let next = (index - 1 + apps.count) % apps.count
            overlay = .appSwitcher(selectedIndex: next, apps: apps)
            return PolicyResult(effects: [.updateHUD])
        case .down, .right:
            let next = (index + 1) % apps.count
            overlay = .appSwitcher(selectedIndex: next, apps: apps)
            return PolicyResult(effects: [.updateHUD])
        case .ok:
            overlay = .none
            guard isLayerBAllowed(source: source) else {
                return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "当前来源未授权切换应用"), .updateHUD])
            }
            let chosen = apps[max(0, min(index, apps.count - 1))]
            return PolicyResult(effects: [.invalidateActiveGestures, .switchApp(bundleID: chosen.bundleID), .updateHUD])
        case .back, .home:
            overlay = .none
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        default:
            return PolicyResult()
        }
    }

    private func handleCannedPromptsShortPress(
        button: RemoteButton,
        index: Int,
        prompts: [CannedPromptItem],
        source: InputSourceKind
    ) -> PolicyResult {
        guard !prompts.isEmpty else {
            overlay = .none
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        }
        switch button {
        case .up, .left:
            let next = (index - 1 + prompts.count) % prompts.count
            overlay = .cannedPrompts(selectedIndex: next, prompts: prompts)
            return PolicyResult(effects: [.updateHUD])
        case .down, .right:
            let next = (index + 1) % prompts.count
            overlay = .cannedPrompts(selectedIndex: next, prompts: prompts)
            return PolicyResult(effects: [.updateHUD])
        case .ok:
            guard isLayerBAllowed(source: source), let target = verifiedAllowlistedTarget(),
                  let profile = catalog[target.bundleID] else {
                overlay = .none
                return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "请先聚焦允许的编码应用"), .updateHUD])
            }
            let chosen = prompts[max(0, min(index, prompts.count - 1))]
            overlay = .none
            stagedDraft = nil
            let token = UUID().uuidString
            pendingDraftInsertion = PendingDraftInsertion(
                token: token,
                text: chosen.text,
                target: target,
                focusGeneration: focusGeneration,
                displayName: profile.displayName
            )
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .insertDraft(token: token, text: chosen.text, target: target),
                .updateHUD
            ])
        case .back, .youtube:
            overlay = .none
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        default:
            return PolicyResult()
        }
    }

    private func handleHomeQuickActionsShortPress(
        button: RemoteButton,
        index: Int,
        actions: [HomeQuickActionItem],
        source: InputSourceKind
    ) -> PolicyResult {
        guard !actions.isEmpty else {
            overlay = .none
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        }
        let clampedIndex = max(0, min(index, actions.count - 1))
        let categories = HomeQuickActionItem.orderedCategories(in: actions)
        let activeCatPos = categories.firstIndex(where: { $0.indices.contains(clampedIndex) }) ?? 0
        let activeIndices = categories[activeCatPos].indices
        let posInCat = activeIndices.firstIndex(of: clampedIndex) ?? 0

        switch button {
        case .up:
            let nextPos = (posInCat - 1 + activeIndices.count) % activeIndices.count
            overlay = .homeQuickActions(selectedIndex: activeIndices[nextPos], actions: actions)
            return PolicyResult(effects: [.updateHUD])
        case .down:
            let nextPos = (posInCat + 1) % activeIndices.count
            overlay = .homeQuickActions(selectedIndex: activeIndices[nextPos], actions: actions)
            return PolicyResult(effects: [.updateHUD])
        case .left:
            let nextCat = (activeCatPos - 1 + categories.count) % categories.count
            let nextIndex = categories[nextCat].indices.first ?? 0
            overlay = .homeQuickActions(selectedIndex: nextIndex, actions: actions)
            return PolicyResult(effects: [.updateHUD])
        case .right:
            let nextCat = (activeCatPos + 1) % categories.count
            let nextIndex = categories[nextCat].indices.first ?? 0
            overlay = .homeQuickActions(selectedIndex: nextIndex, actions: actions)
            return PolicyResult(effects: [.updateHUD])
        case .ok:
            guard isLayerBAllowed(source: source) else {
                overlay = .none
                return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
            }
            let chosen = actions[clampedIndex]
            if let cmd = chosen.deviceCommand {
                if cmd.hasPrefix("control_target:switch:") {
                    overlay = .none
                    return PolicyResult(effects: [
                        .invalidateActiveGestures,
                        .deviceControl(command: cmd, title: chosen.title),
                        .showToast(message: "⏳ \(chosen.title)…"),
                        .updateHUD
                    ])
                }
                return PolicyResult(effects: [
                    .deviceControl(command: cmd, title: chosen.title),
                    .showToast(message: "⏳ \(chosen.title)…"),
                    .updateHUD
                ])
            }
            overlay = .none
            guard homeVoiceAvailable else {
                return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "家庭语音助理未运行"), .updateHUD])
            }
            if chosen.text == "__stand_down__" {
                return PolicyResult(effects: [.invalidateActiveGestures, .homeVoiceStandDown, .showToast(message: "🤫 正在抑制远场唤醒…"), .updateHUD])
            }
            return PolicyResult(effects: [.invalidateActiveGestures, .homeVoiceAsk(text: chosen.text, audible: true), .showToast(message: "🏠 \(chosen.title)"), .updateHUD])
        case .back, .input:
            overlay = .none
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])
        default:
            return PolicyResult()
        }
    }

    private static func configuredWakePrefixes() -> [String] {
        if let raw = ProcessInfo.processInfo.environment["VIBE_REMOTE_WAKE_PREFIXES"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let parsed = raw
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            if !parsed.isEmpty {
                return parsed
            }
        }
        return ["问codex", "让codex", "codex", "问ai", "让ai", "家庭语音助手", "家庭助手", "语音助手", "hey assistant", "assistant"]
    }

    public static func extractHomeVoiceWakeCommand(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let prefixes = configuredWakePrefixes()
        // Require an explicit delimiter (whitespace or comma/colon/bang/question/pause mark — never `.` or word continuation).
        let delimiters = CharacterSet(charactersIn: " \t,，:：!！?？、")
        let trimSet = delimiters.union(.whitespacesAndNewlines)
        for prefix in prefixes {
            guard lower.hasPrefix(prefix) else { continue }
            let restStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
            let rest = trimmed[restStart...]
            guard let firstScalar = rest.unicodeScalars.first, delimiters.contains(firstScalar) else {
                continue
            }
            let body = String(rest).trimmingCharacters(in: trimSet)
            if !body.isEmpty {
                return body
            }
        }
        return nil
    }

    public static func extractDictateCommand(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let delimiters = CharacterSet(charactersIn: " \t,，:：!！?？、")
        let trimSet = delimiters.union(.whitespacesAndNewlines)

        for directPrefix in ["输入文字", "打字输入", "帮我输入"] {
            if trimmed.hasPrefix(directPrefix) {
                let rest = String(trimmed.dropFirst(directPrefix.count)).trimmingCharacters(in: trimSet)
                if !rest.isEmpty {
                    return rest
                }
            }
        }
        for delimitedPrefix in ["输入", "打字"] {
            guard trimmed.hasPrefix(delimitedPrefix) else { continue }
            let rest = trimmed.dropFirst(delimitedPrefix.count)
            guard let firstScalar = rest.unicodeScalars.first, delimiters.contains(firstScalar) else {
                continue
            }
            let body = String(rest).trimmingCharacters(in: trimSet)
            if !body.isEmpty {
                return body
            }
        }
        return nil
    }

    public static func resolveUnmatchedVoiceAIFallback(
        text: String,
        activeTarget: RemoteControlTarget
    ) -> String? {
        if activeTarget == .localMac {
            return text
        }
        return extractHomeVoiceWakeCommand(from: text)
    }

    private func isLayerBAllowed(source: InputSourceKind) -> Bool {
        switch source {
        case .iohid:
            return qualificationTier == .native
        case .btleServerLog:
            return qualificationTier == .logCompatibility && logRecoveryLayerBOptIn
        case .coreBluetoothATVV:
            return false
        }
    }

    private func verifiedAllowlistedTarget() -> TargetSnapshot? {
        guard let target = currentTarget,
              target.focusResolved,
              !target.isSecureField,
              let profile = catalog[target.bundleID],
              profile.allowInteractiveLayerB else {
            return nil
        }
        return target
    }

    private func verifiedAllowlistedAppTarget() -> TargetSnapshot? {
        guard let target = currentTarget,
              !target.isSecureField,
              let profile = catalog[target.bundleID],
              profile.allowInteractiveLayerB else {
            return nil
        }
        return target
    }

    private func displayName(_ target: TargetSnapshot) -> String {
        catalog[target.bundleID]?.displayName ?? target.bundleID
    }
}
