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
    public let isEditableTextFocus: Bool
    public let isTerminalInput: Bool
    public let appDisplayName: String
    public let windowID: UInt32?

    public init(
        bundleID: String,
        pid: Int32,
        windowTitle: String = "",
        focusedElementFingerprint: String = "",
        focusResolved: Bool = true,
        isSecureField: Bool = false,
        isEditableTextFocus: Bool? = nil,
        isTerminalInput: Bool = false,
        appDisplayName: String = "",
        windowID: UInt32? = nil
    ) {
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.focusedElementFingerprint = focusedElementFingerprint
        self.focusResolved = focusResolved
        self.isSecureField = isSecureField
        if let explicitEditable = isEditableTextFocus {
            self.isEditableTextFocus = explicitEditable
        } else {
            let role = focusedElementFingerprint.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            self.isEditableTextFocus = focusResolved && !isSecureField && (isTerminalInput || role == "AXTextArea" || role == "AXTextField" || role == "AXSearchField")
        }
        self.isTerminalInput = isTerminalInput
        self.appDisplayName = appDisplayName
        self.windowID = windowID
    }

    public func matchesSurface(_ other: TargetSnapshot) -> Bool {
        bundleID == other.bundleID
            && pid == other.pid
            && windowID == other.windowID
            && windowTitle == other.windowTitle
            && focusedElementFingerprint == other.focusedElementFingerprint
            && focusResolved == other.focusResolved
    }

    public func matchesInputElement(_ other: TargetSnapshot) -> Bool {
        guard focusResolved,
              other.focusResolved,
              !focusedElementFingerprint.isEmpty,
              !other.focusedElementFingerprint.isEmpty else {
            return false
        }
        return bundleID == other.bundleID
            && pid == other.pid
            && windowID == other.windowID
            && focusedElementFingerprint == other.focusedElementFingerprint
    }

    /// Matches the same control in the same window even when a dynamic web/editor input
    /// resizes or shifts slightly on screen during dictation.
    public func matchesInputElementIgnoringGeometry(_ other: TargetSnapshot) -> Bool {
        if matchesInputElement(other) {
            return true
        }
        guard focusResolved,
              other.focusResolved,
              !focusedElementFingerprint.isEmpty,
              !other.focusedElementFingerprint.isEmpty,
              bundleID == other.bundleID,
              pid == other.pid,
              windowID == other.windowID else {
            return false
        }
        let aParts = focusedElementFingerprint.split(separator: "|", omittingEmptySubsequences: false)
        let bParts = other.focusedElementFingerprint.split(separator: "|", omittingEmptySubsequences: false)
        // Real AX fingerprints have 8 parts: role|subrole|desc|id|placeholder|title|elemGeometry|windowBoxKey
        guard aParts.count >= 8, bParts.count >= 8 else {
            return false
        }
        return aParts[0..<6].elementsEqual(bParts[0..<6])
    }

    public func matchesSameBoundControl(_ other: TargetSnapshot) -> Bool {
        guard bundleID == other.bundleID,
              pid == other.pid,
              windowID == other.windowID else {
            return false
        }
        if !focusedElementFingerprint.isEmpty || !other.focusedElementFingerprint.isEmpty {
            return matchesInputElement(other)
        }
        return focusResolved == other.focusResolved
    }

    public func matchesLiveExecutionTarget(
        _ live: TargetSnapshot?,
        frontmostBundleID: String?,
        frontmostPID: Int32?,
        requireResolvedFocus: Bool = true,
        requireSameElement: Bool = true
    ) -> Bool {
        guard frontmostBundleID == bundleID,
              frontmostPID == pid,
              let live,
              live.bundleID == bundleID,
              live.pid == pid,
              !live.isSecureField else {
            return false
        }
        if requireResolvedFocus && !live.focusResolved {
            return false
        }
        if let expectedWid = windowID {
            guard let liveWid = live.windowID, liveWid == expectedWid else {
                return false
            }
        }
        if requireSameElement && focusResolved && !focusedElementFingerprint.isEmpty {
            return live.matchesInputElement(self)
        }
        return true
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

    public static func explicitPreference(_ saved: String?) -> Self {
        saved == Self.homeVoice.rawValue ? .homeVoice : .codingOnly
    }

    public var otherExplicitMode: Self {
        self == .homeVoice ? .codingOnly : .homeVoice
    }
}

public enum VoiceSessionDestination: String, Codable, Sendable {
    case codingDraft
    case homeVoice
    case approvalDecision
    case tuiOptionDecision
}

public enum NavKey: Equatable, Sendable {
    case up
    case down
    case left
    case right
    case tab
    case digit(Int)
}

public enum ApprovalVoiceIntent: Equatable, Sendable {
    case approve
    case deny
    case selectOption(Int)
    case switchToOptions
    case customDecision(String)
}

public enum StandaloneVoiceControlCommand: Equatable, Sendable {
    case confirm
    case cancel
    case selectOption(Int)
    case arrow(ScrollDirection)
    case reply(String)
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
    public let appGeneration: UInt64
    public let elementGeneration: UInt64

    public init(
        token: String,
        text: String,
        target: TargetSnapshot,
        insertedAt: TimeInterval,
        appGeneration: UInt64 = 1,
        elementGeneration: UInt64 = 1
    ) {
        self.token = token
        self.text = text
        self.target = target
        self.insertedAt = insertedAt
        self.appGeneration = appGeneration
        self.elementGeneration = elementGeneration
    }
}

public struct PendingDraftInsertion: Equatable, Sendable {
    public let token: String
    public let text: String
    public let target: TargetSnapshot
    public let focusGeneration: UInt64
    public let displayName: String
    public let appGeneration: UInt64
    public let elementGeneration: UInt64

    public init(
        token: String,
        text: String,
        target: TargetSnapshot,
        focusGeneration: UInt64,
        displayName: String,
        appGeneration: UInt64 = 1,
        elementGeneration: UInt64 = 1
    ) {
        self.token = token
        self.text = text
        self.target = target
        self.focusGeneration = focusGeneration
        self.displayName = displayName
        self.appGeneration = appGeneration
        self.elementGeneration = elementGeneration
    }
}

public struct VoiceSessionAuthorization: Equatable, Sendable {
    public let sessionID: String
    public let target: TargetSnapshot
    public let focusGeneration: UInt64
    public let appGeneration: UInt64
    public let elementGeneration: UInt64
    public let destination: VoiceSessionDestination
    public let approvalRequestID: String?
    public let tuiArrowModeAtStart: Bool
    public let tuiModeGeneration: UInt64

    public init(
        sessionID: String,
        target: TargetSnapshot,
        focusGeneration: UInt64,
        appGeneration: UInt64 = 1,
        elementGeneration: UInt64 = 1,
        destination: VoiceSessionDestination = .codingDraft,
        approvalRequestID: String? = nil,
        tuiArrowModeAtStart: Bool = false,
        tuiModeGeneration: UInt64 = 1
    ) {
        self.sessionID = sessionID
        self.target = target
        self.focusGeneration = focusGeneration
        self.appGeneration = appGeneration
        self.elementGeneration = elementGeneration
        self.destination = destination
        self.approvalRequestID = approvalRequestID
        self.tuiArrowModeAtStart = tuiArrowModeAtStart
        self.tuiModeGeneration = tuiModeGeneration
    }
}

public enum LocalMediaKey: Equatable, Sendable {
    case volumeUp, volumeDown, mute, playPause, next, previous
}

public enum PolicyEffect: Equatable, Sendable {
    case invalidateActiveGestures
    case startVoiceCapture(sessionID: String, target: TargetSnapshot)
    case stopVoiceCapture(cancel: Bool)
    case insertDraft(token: String, text: String, target: TargetSnapshot)
    case preserveClipboard(text: String, toast: String)
    case sendReturn(target: TargetSnapshot)
    case sendConfirmReturn(target: TargetSnapshot)
    case sendEscape(target: TargetSnapshot)
    case sendCtrlC(target: TargetSnapshot)
    case scroll(direction: ScrollDirection, target: TargetSnapshot, useTerminalScrollbackBinding: Bool)
    case arrowKey(direction: ScrollDirection, target: TargetSnapshot)
    case navKey(key: NavKey, target: TargetSnapshot)
    case switchApp(bundleID: String)
    case resolveApproval(requestID: String, decision: ApprovalDecision)
    case resolveApprovalWithMessage(requestID: String, decision: ApprovalDecision, message: String)
    case passthroughApproval(requestID: String)
    case homeVoicePrewarm
    case homeVoiceAsk(text: String)
    case localMedia(LocalMediaKey)
    case homeVoiceStandDown
    case homeVoiceToggleFarFieldPause
    case cancelPendingHomeVoice
    case interruptRemoteVoice(resetASR: Bool)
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
    public var hasInFlightRemoteVoice = false
    public var micMode: MicInputMode = .holdToTalk
    public var workMode: RemoteWorkMode = .auto
    public var homeVoiceAvailable: Bool = true
    public var deviceControlAvailable: Bool = true
    public var powerButtonControlsDevice: Bool = false
    public var allowPowerButtonFarFieldToggle: Bool = false
    public var powerDeviceCooldownSeconds: TimeInterval = 5.0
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
    public private(set) var tuiModeGeneration: UInt64 = 1
    public private(set) var stagedDraft: StagedDraft?
    public private(set) var lastCommittedDraftToken: String?
    public private(set) var pendingDraftInsertion: PendingDraftInsertion?
    public private(set) var currentTarget: TargetSnapshot?
    public private(set) var focusGeneration: UInt64 = 1
    public private(set) var appGeneration: UInt64 = 1
    public private(set) var elementGeneration: UInt64 = 1
    public private(set) var runningSwitchableApps: [AppSurfaceProfile] = []
    public private(set) var cannedPrompts: [CannedPromptItem] = CannedPromptItem.defaults
    public private(set) var homeQuickActions: [HomeQuickActionItem] = HomeQuickActionItem.defaults
    public private(set) var pendingApprovalQueue: [ApprovalRequest] = []

    private let clock: () -> TimeInterval

    // Layer A button-down binding: an OK or Back press must originate AFTER the current request was displayed.
    private var boundApprovalDown: (requestID: String, source: InputSourceKind, gestureGen: UInt64, elevatedThresholdMet: Bool)?
    private var boundApprovalBackDown: (requestID: String, source: InputSourceKind, gestureGen: UInt64)?
    private var boundDirectConfirmDown: (target: TargetSnapshot, source: InputSourceKind, gestureGen: UInt64, appGen: UInt64, thresholdMet: Bool)?
    private var boundMuteVoiceStop: (source: InputSourceKind, gestureGen: UInt64)?
    private var tuiArrowBoundTarget: (bundleID: String, pid: Int32, windowID: UInt32?, boundElement: TargetSnapshot?)?
    private var lastPowerDeviceTriggerAt: TimeInterval?

    private func consumePowerDeviceCooldown() -> Bool {
        let now = clock()
        if let last = lastPowerDeviceTriggerAt, (now - last) < powerDeviceCooldownSeconds {
            return false
        }
        lastPowerDeviceTriggerAt = now
        return true
    }

    private func setTuiArrowMode(_ enabled: Bool, expiresAt: TimeInterval? = nil, boundTarget: TargetSnapshot? = nil, bindElement: Bool = false) {
        if tuiArrowMode != enabled {
            tuiModeGeneration &+= 1
        }
        tuiArrowMode = enabled
        tuiArrowExpiresAt = enabled ? expiresAt : nil
        if enabled {
            if let t = boundTarget ?? currentTarget {
                tuiArrowBoundTarget = (t.bundleID, t.pid, t.windowID, bindElement ? t : nil)
            } else {
                tuiArrowBoundTarget = nil
            }
        } else {
            tuiArrowBoundTarget = nil
        }
    }

    private func matchesTuiBoundTarget(_ target: TargetSnapshot) -> Bool {
        guard activeControlTarget == .localMac, workMode != .homeVoice, target.focusResolved else {
            return false
        }
        if let bound = tuiArrowBoundTarget {
            guard target.bundleID == bound.bundleID
                && target.pid == bound.pid
                && target.windowID == bound.windowID else {
                return false
            }
            if let boundElem = bound.boundElement {
                return target.matchesInputElement(boundElem)
            }
        }
        return true
    }

    public func consumeLastCommittedDraftToken() -> String? {
        defer { lastCommittedDraftToken = nil }
        return lastCommittedDraftToken
    }

    public var hasActiveDirectConfirmHold: Bool {
        boundDirectConfirmDown != nil
    }

    /// Clears button-hold confirmation bindings originating from a stopped input source.
    public func clearHeldBindings(for source: InputSourceKind) {
        if boundDirectConfirmDown?.source == source {
            boundDirectConfirmDown = nil
        }
        if boundApprovalDown?.source == source {
            boundApprovalDown = nil
        }
        if boundApprovalBackDown?.source == source {
            boundApprovalBackDown = nil
        }
        if boundMuteVoiceStop?.source == source {
            boundMuteVoiceStop = nil
        }
    }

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
        setTuiArrowMode(false)
        stagedDraft = nil
        lastCommittedDraftToken = nil
        pendingDraftInsertion = nil
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        boundDirectConfirmDown = nil
        boundMuteVoiceStop = nil
        pendingApprovalQueue.removeAll()
        overlay = .none
        focusGeneration &+= 1
        appGeneration &+= 1
        elementGeneration &+= 1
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
        setTuiArrowMode(false)
        stagedDraft = nil
        lastCommittedDraftToken = nil
        pendingDraftInsertion = nil
        boundDirectConfirmDown = nil
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        boundMuteVoiceStop = nil
        pendingApprovalQueue.removeAll()
        overlay = .none
        focusGeneration &+= 1
        appGeneration &+= 1
        elementGeneration &+= 1
        effects.append(.showToast(message: toast))
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    public func updateTarget(_ target: TargetSnapshot?, runningBundleIDs: [String] = []) -> PolicyResult {
        runningSwitchableApps = catalog.values
            .filter { runningBundleIDs.contains($0.bundleID) }
            .sorted { $0.displayName < $1.displayName }

        let appChanged: Bool
        let windowChanged: Bool
        let sameInputElement: Bool
        let sameBoundControl: Bool
        if let prev = currentTarget, let next = target {
            appChanged = (prev.bundleID != next.bundleID) || (prev.pid != next.pid)
            windowChanged = (prev.windowID != next.windowID)
            sameInputElement = prev.matchesInputElement(next)
            sameBoundControl = prev.matchesSameBoundControl(next)
        } else {
            appChanged = (currentTarget != nil) || (target != nil)
            windowChanged = appChanged
            sameInputElement = (currentTarget == nil) && (target == nil)
            sameBoundControl = sameInputElement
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
            if appChanged || windowChanged || !sameBoundControl {
                if appChanged {
                    appGeneration &+= 1
                }
                boundDirectConfirmDown = nil
            }
            if !sameInputElement {
                elementGeneration &+= 1
                stagedDraft = nil
                lastCommittedDraftToken = nil
                pendingDraftInsertion = nil
            }
            var effects: [PolicyEffect] = []
            // Preserve in-flight modal approval holds, same-control direct-confirm holds, and same-element title updates.
            let preserveHoldAcrossTitleChange: Bool
            if case .approval = overlay {
                preserveHoldAcrossTitleChange = true
            } else if overlay == .none && boundDirectConfirmDown != nil && sameBoundControl {
                preserveHoldAcrossTitleChange = true
            } else if !appChanged && sameInputElement {
                preserveHoldAcrossTitleChange = true
            } else {
                preserveHoldAcrossTitleChange = false
            }
            if !preserveHoldAcrossTitleChange {
                effects.append(.invalidateActiveGestures)
            }
            if (appChanged || windowChanged || (tuiArrowBoundTarget?.boundElement != nil && !sameInputElement)) && tuiArrowMode {
                setTuiArrowMode(false)
                effects.append(.updateHUD)
            }
            if !sameInputElement || appChanged || windowChanged {
                let shouldCancelActive: (VoiceSessionAuthorization) -> Bool = { session in
                    if session.destination == .tuiOptionDecision || session.tuiArrowModeAtStart {
                        return appChanged || windowChanged || !sameInputElement
                    }
                    if session.destination == .codingDraft {
                        // Only cancel active plain dictation on actual app/window switch so dynamic
                        // web layouts or AX wrapper refreshes inside the same window never cut off speech.
                        return appChanged || windowChanged
                    }
                    return false
                }
                let shouldCancelPending: (VoiceSessionAuthorization) -> Bool = { session in
                    if session.destination == .tuiOptionDecision || session.tuiArrowModeAtStart {
                        return appChanged || windowChanged || !sameInputElement
                    }
                    // Keep plain pending .codingDraft ASR sessions so handleCompletedTranscription can
                    // still preserve transcribed text on the clipboard if focus moved away.
                    return false
                }
                let activeShouldCancel = activeVoiceSession.map(shouldCancelActive) ?? false
                let hasPendingToCancel = pendingTranscriptionSessions.values.contains(where: shouldCancelPending)
                if activeShouldCancel || hasPendingToCancel {
                    if activeShouldCancel {
                        isRecording = false
                        activeVoiceSession = nil
                        effects.append(.stopVoiceCapture(cancel: true))
                    }
                    pendingTranscriptionSessions = pendingTranscriptionSessions.filter { !shouldCancelPending($0.value) }
                    effects.append(.showToast(message: "焦点已切换，录音已取消"))
                    effects.append(.updateHUD)
                }
            }
            return PolicyResult(effects: effects)
        }
        return PolicyResult()
    }

    public func setWorkMode(_ newMode: RemoteWorkMode) -> PolicyResult {
        workMode = newMode
        targetGeneration &+= 1
        var effects: [PolicyEffect] = [.invalidateActiveGestures, .cancelPendingDeviceControl, .cancelPendingHomeVoice]
        if newMode == .codingOnly {
            activeControlTarget = .localMac
        }
        setTuiArrowMode(false)
        stagedDraft = nil
        lastCommittedDraftToken = nil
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
        case .homeVoice: msg = "🗣 问答／控机 · 按住 Mic 说话 · \(voiceStopHint)"
        case .codingOnly: msg = "✍️ 只听写 · 按住 Mic 写入光标（非审批/选项态不发送）"
        }
        effects.append(.showToast(message: msg))
        effects.append(.updateHUD)
        return PolicyResult(effects: effects)
    }

    public func setControlTarget(_ target: RemoteControlTarget) -> PolicyResult {
        activeControlTarget = target
        targetGeneration &+= 1
        if case .device = target, workMode == .codingOnly {
            workMode = .homeVoice
        }
        var effects: [PolicyEffect] = [.cancelPendingDeviceControl, .cancelPendingHomeVoice, .invalidateActiveGestures]
        _ = cancelAllVoiceSessions(into: &effects)
        setTuiArrowMode(false)
        stagedDraft = nil
        lastCommittedDraftToken = nil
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
            msg = "🎯 已接管 \(name) · 问答／控机（长按 Back 退回电脑）"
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

        // Clear any bound OK/Back press, stale tuiArrowMode, and cancel in-flight voice capture / pending Home Voice when an approval modal takes precedence!
        setTuiArrowMode(false)
        boundApprovalDown = nil
        boundApprovalBackDown = nil
        boundDirectConfirmDown = nil
        boundMuteVoiceStop = nil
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
        boundMuteVoiceStop = nil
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
            setTuiArrowMode(false)
            effects.append(.invalidateActiveGestures)
            effects.append(.showToast(message: "已自动退出选项/审批导航模式"))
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
        guard !isRecording, activeVoiceSession == nil else { return .failure(.alreadyRecording) }
        guard armed else { return .failure(.locked) }
        guard !secureInputActive, currentTarget?.isSecureField != true else { return .failure(.secureInput) }

        if case .approval(let req) = overlay {
            guard qualificationTier == .native, clock() < req.expiresAt else {
                return .failure(.overlayActive)
            }
            let session = VoiceSessionAuthorization(
                sessionID: UUID().uuidString,
                target: currentTarget ?? Self.homeVoiceTarget,
                focusGeneration: focusGeneration,
                appGeneration: appGeneration,
                elementGeneration: elementGeneration,
                destination: .approvalDecision,
                approvalRequestID: req.requestID
            )
            isRecording = true
            activeVoiceSession = session
            return .success(session)
        }

        guard overlay == .none else { return .failure(.overlayActive) }

        let chosenDestination: VoiceSessionDestination
        let chosenTarget: TargetSnapshot
        if workMode != .codingOnly && activeControlTarget != .localMac && (deviceControlAvailable || homeVoiceAvailable) {
            chosenDestination = .homeVoice
            chosenTarget = Self.homeVoiceTarget
        } else if activeControlTarget == .localMac && tuiArrowMode && workMode != .homeVoice {
            guard accessibilityTrusted else { return .failure(.accessibilityRequired) }
            if let editable = (verifiedAllowlistedTarget() ?? verifiedAnyEditableTextTarget()),
               matchesTuiBoundTarget(editable) {
                chosenDestination = .codingDraft
                chosenTarget = editable
            } else if let localTarget = verifiedAnyLocalAppTarget(),
                      matchesTuiBoundTarget(localTarget) {
                chosenDestination = .tuiOptionDecision
                chosenTarget = localTarget
            } else {
                return .failure(.codingFocusUnresolved)
            }
        } else {
            switch workMode {
            case .homeVoice:
                guard homeVoiceAvailable || deviceControlAvailable else { return .failure(.homeVoiceUnavailable) }
                chosenDestination = .homeVoice
                chosenTarget = Self.homeVoiceTarget
            case .codingOnly:
                guard accessibilityTrusted else { return .failure(.accessibilityRequired) }
                guard let target = (verifiedAllowlistedTarget() ?? verifiedAnyEditableTextTarget() ?? verifiedAnyResolvedLocalAppTarget()) else {
                    return .failure(.codingFocusUnresolved)
                }
                chosenDestination = .codingDraft
                chosenTarget = target
            case .auto:
                if accessibilityTrusted, let target = (verifiedAllowlistedTarget() ?? verifiedAnyEditableTextTarget()) {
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
            appGeneration: appGeneration,
            elementGeneration: elementGeneration,
            destination: chosenDestination,
            tuiArrowModeAtStart: tuiArrowMode,
            tuiModeGeneration: tuiModeGeneration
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
        focusGenerationAtStart: UInt64,
        allowCommandRouting: Bool = true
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
        let cleanedDraftFallback: String = {
            guard active.destination == .codingDraft else { return "" }
            let effective = (allowCommandRouting && activeControlTarget == .localMac && !active.tuiArrowModeAtStart)
                ? (Self.extractDictateCommand(from: rawText) ?? rawText)
                : rawText
            let startProfile = catalog[active.target.bundleID]
            let isTerm = (startProfile?.isTerminal == true) || active.target.isTerminalInput
            return isTerm
                ? TextSanitizer.sanitizeForTerminal(effective)
                : TextSanitizer.sanitizeForDesktopComposer(effective, allowMultiline: true)
        }()
        func preserveDraftOrToast(_ toast: String, fallbackToast: String) -> PolicyResult {
            if !cleanedDraftFallback.isEmpty {
                return PolicyResult(effects: [.preserveClipboard(text: cleanedDraftFallback, toast: toast), .updateHUD])
            }
            return PolicyResult(effects: [.showToast(message: fallbackToast)])
        }

        guard armed, !secureInputActive, currentTarget?.isSecureField != true else {
            return preserveDraftOrToast(
                "📋 遥控器已锁定或处于安全输入，转写已保留在剪贴板（按 ⌘V 粘贴）",
                fallbackToast: "遥控器已锁定或处于安全输入，草稿保留在浮窗"
            )
        }

        if active.destination == .approvalDecision {
            return handleApprovalVoiceDecision(session: active, rawText: rawText)
        }

        guard overlay == .none else {
            return preserveDraftOrToast(
                "📋 审批/交互浮层激活中，转写已保留在剪贴板（按 ⌘V 粘贴）",
                fallbackToast: "审批/交互浮层激活中，已忽略延迟语音结果"
            )
        }

        let sameAppSession = (appGeneration == active.appGeneration)
        let sameElementSession = sameAppSession && (elementGeneration == active.elementGeneration)

        if activeControlTarget == .localMac,
           active.tuiArrowModeAtStart,
           tuiArrowMode,
           active.tuiModeGeneration == tuiModeGeneration,
           active.destination != .homeVoice,
           accessibilityTrusted,
           sameAppSession,
           let boundCurrent = currentTarget,
           boundCurrent.bundleID == active.target.bundleID,
           boundCurrent.pid == active.target.pid,
           !boundCurrent.isSecureField,
           let cmd = Self.parseStandaloneApprovalOrOptionCommand(from: rawText) {
            switch cmd {
            case .confirm:
                guard unclassifiedConfirmAllowed else {
                    return PolicyResult(effects: [.showToast(message: "安全模式下不遥控确认无审批浮层的提示，请回键盘确认")])
                }
                guard let target = verifiedAnyLocalAppTarget(),
                      target.focusResolved,
                      sameElementSession,
                      target.matchesInputElement(active.target),
                      matchesTuiBoundTarget(target) else {
                    setTuiArrowMode(false)
                    return PolicyResult(effects: [.showToast(message: "⚠️ 焦点已切换，已取消语音确认"), .updateHUD])
                }
                setTuiArrowMode(false)
                stagedDraft = nil
                lastCommittedDraftToken = nil
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .sendConfirmReturn(target: target),
                    .updateHUD
                ])
            case .cancel:
                guard let target = verifiedAnyLocalAppTarget(),
                      target.focusResolved,
                      sameElementSession,
                      target.matchesInputElement(active.target),
                      matchesTuiBoundTarget(target) else {
                    setTuiArrowMode(false)
                    return PolicyResult(effects: [.showToast(message: "⚠️ 焦点已切换，已取消语音取消"), .updateHUD])
                }
                setTuiArrowMode(false)
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .sendEscape(target: target),
                    .showToast(message: "Esc 语音取消 → \(displayName(target))"),
                    .updateHUD
                ])
            case .selectOption(let n):
                guard let target = verifiedAnyLocalAppTarget(),
                      target.focusResolved,
                      sameElementSession,
                      target.matchesInputElement(active.target),
                      matchesTuiBoundTarget(target) else {
                    setTuiArrowMode(false)
                    return PolicyResult(effects: [.showToast(message: "⚠️ 焦点已切换，已取消选项选择"), .updateHUD])
                }
                tuiArrowExpiresAt = clock() + tuiArrowTimeoutSeconds
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .navKey(key: .digit(n), target: target),
                    .showToast(message: "🎯 已选第 \(n) 项 → \(displayName(target))"),
                    .updateHUD
                ])
            case .arrow(let dir):
                guard let target = verifiedAnyLocalAppTarget(),
                      target.focusResolved,
                      sameElementSession,
                      target.matchesInputElement(active.target),
                      matchesTuiBoundTarget(target) else {
                    setTuiArrowMode(false)
                    return PolicyResult(effects: [.showToast(message: "⚠️ 焦点已切换，已取消方向移动"), .updateHUD])
                }
                tuiArrowExpiresAt = clock() + tuiArrowTimeoutSeconds
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .arrowKey(direction: dir, target: target),
                    .showToast(message: "🎯 选项\(dir == .up ? "上移" : "下移") → \(displayName(target))"),
                    .updateHUD
                ])
            case .reply(let body):
                guard sameElementSession,
                      let target = (verifiedAllowlistedTarget() ?? verifiedAnyEditableTextTarget()),
                      target.matchesInputElement(active.target) else {
                    return PolicyResult(effects: [.showToast(message: "⚠️ 输入焦点已变化或不可编辑，无法写入回复"), .updateHUD])
                }
                let isTerminal = (catalog[target.bundleID]?.isTerminal == true) || target.isTerminalInput
                let cleanedBody = isTerminal
                    ? TextSanitizer.sanitizeForTerminal(body)
                    : TextSanitizer.sanitizeForDesktopComposer(body, allowMultiline: true)
                guard !cleanedBody.isEmpty else {
                    return PolicyResult(effects: [.showToast(message: "未检测到有效文本")])
                }
                stagedDraft = nil
                let token = UUID().uuidString
                pendingDraftInsertion = PendingDraftInsertion(
                    token: token,
                    text: cleanedBody,
                    target: target,
                    focusGeneration: focusGeneration,
                    displayName: displayName(target),
                    appGeneration: appGeneration,
                    elementGeneration: elementGeneration
                )
                return PolicyResult(effects: [
                    .insertDraft(token: token, text: cleanedBody, target: target),
                    .updateHUD
                ])
            }
        }

        if active.destination == .tuiOptionDecision {
            return PolicyResult(effects: [.showToast(message: "未识别到选项语音决策（请说批准 / 拒绝 / 选第几个）"), .updateHUD])
        }

        if active.destination == .homeVoice || targetAtStart.bundleID == Self.homeVoiceTarget.bundleID {
            guard workMode != .codingOnly else {
                return PolicyResult(effects: [.showToast(message: "已切回仅编程模式，忽略延迟家庭语音结果")])
            }
            let cleaned = TextSanitizer.sanitizeForDeviceVoice(rawText)
            guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return PolicyResult(effects: [.showToast(message: "未检测到有效语音指令")])
            }
            return PolicyResult(effects: [.homeVoiceAsk(text: cleaned), .updateHUD])
        }

        if allowCommandRouting && workMode != .codingOnly && (homeVoiceAvailable || deviceControlAvailable),
           let wakeCommand = Self.extractHomeVoiceWakeCommand(from: rawText) {
            return PolicyResult(effects: [
                .homeVoiceAsk(text: wakeCommand),
                .showToast(message: "🏠 \(wakeCommand)"),
                .updateHUD
            ])
        }

        let sameWindowGeometryDrift = sameAppSession
            && currentTarget.map {
                $0.focusResolved
                    && !$0.isSecureField
                    && $0.matchesInputElementIgnoringGeometry(targetAtStart)
                    && $0.matchesInputElementIgnoringGeometry(active.target)
            } == true
        guard (sameElementSession || sameWindowGeometryDrift),
              let current = currentTarget,
              (sameElementSession
                ? (current.matchesInputElement(targetAtStart) && current.matchesInputElement(active.target))
                : sameWindowGeometryDrift),
              current.focusResolved,
              !current.isSecureField else {
            return preserveDraftOrToast(
                "📋 焦点已变化，转写已保留在剪贴板（按 ⌘V 粘贴）",
                fallbackToast: "焦点已变化（未写入）：\(rawText)"
            )
        }
        let profile = catalog[current.bundleID]
        let allowedSurface = current.isEditableTextFocus || current.isTerminalInput || workMode == .codingOnly
        guard allowedSurface else {
            return preserveDraftOrToast(
                "📋 焦点非可编辑文本，转写已保留在剪贴板（按 ⌘V 粘贴）",
                fallbackToast: "焦点非可编辑文本（未写入）：\(rawText)"
            )
        }
        let isTerminal = (profile?.isTerminal == true) || current.isTerminalInput
        let effectiveText = (allowCommandRouting && active.destination == .codingDraft && activeControlTarget == .localMac && !active.tuiArrowModeAtStart)
            ? (Self.extractDictateCommand(from: rawText) ?? rawText)
            : rawText
        let cleaned = isTerminal
            ? TextSanitizer.sanitizeForTerminal(effectiveText)
            : TextSanitizer.sanitizeForDesktopComposer(effectiveText, allowMultiline: true)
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
            displayName: displayName(current),
            appGeneration: appGeneration,
            elementGeneration: elementGeneration
        )
        return PolicyResult(effects: [
            .insertDraft(token: token, text: cleaned, target: current),
            .updateHUD
        ])
    }

    /// Confirms that cannot see the prompt's risk (no Hook overlay) follow the same switches
    /// that block remote approval of high-risk requests.
    var unclassifiedConfirmAllowed: Bool { allowAllRemoteApprovals && !strictSafetyMode }

    private func remoteApprovalPermission(for req: ApprovalRequest) -> (allowed: Bool, requiresHold: Bool, rejectToast: String) {
        if req.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled {
            return (false, false, "PreToolUse 审批已关闭")
        }
        switch req.risk {
        case .low:
            return (true, false, "")
        case .elevated:
            if !strictSafetyMode && allowAllRemoteApprovals {
                return (true, false, "")
            }
            return (true, true, "请长按 OK ≥0.8s 后松开批准（\(req.toolName)）")
        case .destructive, .unknown:
            guard allowAllRemoteApprovals else {
                return (false, false, "高危/未知操作禁止遥控批准，请回键盘确认")
            }
            if !strictSafetyMode {
                return (true, false, "")
            }
            return (true, true, "高危/未知操作请长按 OK ≥0.8s 后松开批准（\(req.toolName)）")
        }
    }

    private func handleApprovalVoiceDecision(session: VoiceSessionAuthorization, rawText: String) -> PolicyResult {
        let now = clock()
        guard case .approval(let req) = overlay,
              req.requestID == session.approvalRequestID,
              now < req.expiresAt,
              qualificationTier == .native else {
            return PolicyResult(effects: [.showToast(message: "审批请求已结束或过期，忽略语音决策"), .updateHUD])
        }
        guard let intent = Self.parseApprovalVoiceIntent(from: rawText) else {
            return PolicyResult(effects: [.showToast(message: "未识别到明确语音决策（或为疑问句），请重试"), .updateHUD])
        }
        let perm = remoteApprovalPermission(for: req)
        switch intent {
        case .approve:
            guard perm.allowed else {
                if req.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled {
                    boundApprovalDown = nil
                    boundApprovalBackDown = nil
                    overlay = .none
                    _ = promoteNextApprovalIfNeeded(now: now)
                    return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: perm.rejectToast), .updateHUD])
                }
                return PolicyResult(effects: [.showToast(message: perm.rejectToast), .updateHUD])
            }
            guard !perm.requiresHold else {
                return PolicyResult(effects: [.showToast(message: "⚠️ 当前处于安全/长按模式，不可语音直接批准，\(perm.rejectToast)"), .updateHUD])
            }
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .resolveApproval(requestID: req.requestID, decision: .allow),
                .updateHUD
            ])
        case .deny:
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .resolveApproval(requestID: req.requestID, decision: .deny),
                .updateHUD
            ])
        case .selectOption:
            guard perm.allowed, !perm.requiresHold else {
                let denyReason = perm.rejectToast.isEmpty ? "受安全限制不可遥控交还终端，请回键盘或按要求确认" : "受安全限制不可交还终端：\(perm.rejectToast)"
                return PolicyResult(effects: [.showToast(message: denyReason), .updateHUD])
            }
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            setTuiArrowMode(false)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .passthroughApproval(requestID: req.requestID),
                .updateHUD
            ])
        case .switchToOptions:
            guard perm.allowed, !perm.requiresHold else {
                let denyReason = perm.rejectToast.isEmpty ? "受安全限制不可遥控交还终端，请回键盘或按要求确认" : "受安全限制不可交还终端：\(perm.rejectToast)"
                return PolicyResult(effects: [.showToast(message: denyReason), .updateHUD])
            }
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            setTuiArrowMode(false)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .passthroughApproval(requestID: req.requestID),
                .updateHUD
            ])
        case .customDecision(let message):
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .resolveApprovalWithMessage(requestID: req.requestID, decision: .deny, message: message),
                .updateHUD
            ])
        }
    }

    /// Confirms whether a draft insertion actually succeeded in a verified surface before arming Return.
    public func confirmDraftInserted(
        token: String,
        verifiedAXInsertion: Bool,
        pastedUnconfirmed: Bool,
        copiedToClipboard: Bool = false
    ) -> PolicyResult {
        guard let pending = pendingDraftInsertion, pending.token == token else {
            return PolicyResult()
        }
        pendingDraftInsertion = nil

        guard verifiedAXInsertion else {
            stagedDraft = nil
            if pastedUnconfirmed {
                let msg = copiedToClipboard
                    ? "已粘贴至 \(pending.displayName)（文本已留剪贴板，未上屏可直接 ⌘V）"
                    : "草稿已粘贴至 \(pending.displayName)（未确认回读，按 ←/→ 或 Netflix 选确认或键盘回车发送）"
                return PolicyResult(effects: [
                    .showToast(message: msg),
                    .updateHUD
                ])
            }
            let failMsg = copiedToClipboard
                ? "⚠️ 自动输入未生效，文本已保留在剪贴板（按 ⌘V 粘贴）"
                : "草稿插入失败，未武装回车"
            return PolicyResult(effects: [
                .showToast(message: failMsg),
                .updateHUD
            ])
        }

        guard armed, !secureInputActive,
              appGeneration == pending.appGeneration,
              elementGeneration == pending.elementGeneration,
              let current = currentTarget,
              current.matchesInputElement(pending.target),
              !current.isSecureField else {
            stagedDraft = nil
            return PolicyResult(effects: [.showToast(message: "焦点已变化，未武装回车"), .updateHUD])
        }

        stagedDraft = StagedDraft(
            token: token,
            text: pending.text,
            target: current,
            insertedAt: clock(),
            appGeneration: appGeneration,
            elementGeneration: elementGeneration
        )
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
            } else if button == .mute {
                boundMuteVoiceStop = nil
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
        if button == .mute {
            if isLayerBAllowed(source: source) && canInterruptVoice {
                boundMuteVoiceStop = (source, generation)
            } else {
                boundMuteVoiceStop = nil
            }
            return PolicyResult()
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
               let current = verifiedAnyLocalAppTarget() {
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

        // Cancellation never sends keystrokes or answers an approval, even over a modal.
        if button == .mute {
            let hadStopIntent = (boundMuteVoiceStop?.source == source && boundMuteVoiceStop?.gestureGen == generation)
            boundMuteVoiceStop = nil
            if isLayerBAllowed(source: source) {
                if canInterruptVoice {
                    return interruptVoice()
                }
                if hadStopIntent {
                    return PolicyResult(effects: [.showToast(message: "语音已结束"), .updateHUD])
                }
            }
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
                return setWorkMode(.codingOnly)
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
                guard powerButtonControlsDevice, consumePowerDeviceCooldown() else {
                    return PolicyResult()
                }
                return PolicyResult(effects: [.deviceControl(command: "\(devID):power", title: "\(devName) 电源")])
            default:
                return PolicyResult()
            }
        }

        if button == .input {
            return setWorkMode(workMode.otherExplicitMode)
        }

        // These physical controls have fixed actions independent of the Mic mode.
        switch button {
        case .volumeUp: return PolicyResult(effects: [.localMedia(.volumeUp)])
        case .volumeDown: return PolicyResult(effects: [.localMedia(.volumeDown)])
        case .mute: return PolicyResult(effects: [.localMedia(.mute)])
        case .power:
            // Anti-ghost guard: Power never controls home devices during dictation mode or unless explicitly enabled.
            guard workMode != .codingOnly else { return PolicyResult() }
            if deviceControlAvailable && powerButtonControlsDevice {
                guard consumePowerDeviceCooldown() else { return PolicyResult() }
                return PolicyResult(effects: [.deviceControl(command: "power:toggle", title: "电源开关")])
            }
            guard allowPowerButtonFarFieldToggle, homeVoiceAvailable else { return PolicyResult() }
            return PolicyResult(effects: [.homeVoiceToggleFarFieldPause])
        default: break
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
                return setWorkMode(.codingOnly)
            case .left:
                return PolicyResult(effects: [.localMedia(.previous)])
            case .right:
                return PolicyResult(effects: [.localMedia(.next)])
            case .up:
                return PolicyResult(effects: [.localMedia(.volumeUp)])
            case .down:
                return PolicyResult(effects: [.localMedia(.volumeDown)])
            case .ok:
                return PolicyResult(effects: [.localMedia(.playPause)])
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
                setTuiArrowMode(false)
                return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "已退出选项/审批导航模式"), .updateHUD])
            }
            guard let target = verifiedAnyLocalAppTarget() else { return PolicyResult() }
            return PolicyResult(effects: [.sendEscape(target: target), .showToast(message: "Esc → \(displayName(target))")])

        case .home:
            let apps = runningSwitchableApps.isEmpty ? Array(catalog.values.sorted { $0.displayName < $1.displayName }) : runningSwitchableApps
            overlay = .appSwitcher(selectedIndex: 0, apps: apps)
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])

        case .youtube:
            overlay = .cannedPrompts(selectedIndex: 0, prompts: cannedPrompts)
            return PolicyResult(effects: [.invalidateActiveGestures, .updateHUD])

        case .netflix:
            guard let target = verifiedAnyLocalAppTarget(), target.focusResolved else {
                return PolicyResult(effects: [.showToast(message: "未检测到可核验的当前应用焦点")])
            }
            setTuiArrowMode(!tuiArrowMode, expiresAt: !tuiArrowMode ? (clock() + tuiArrowTimeoutSeconds) : nil, boundTarget: target, bindElement: true)
            let msg = tuiArrowMode ? "🎯 选项/审批模式（↑↓←→选择 · OK确认 · Mic说决策 · Back退出）" : "已切回滚动模式"
            return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: msg), .updateHUD])

        case .left, .right:
            guard let target = verifiedAnyLocalAppTarget() else { return PolicyResult() }
            let navKey: NavKey = (button == .left) ? .left : .right
            if !tuiArrowMode {
                setTuiArrowMode(true, expiresAt: clock() + tuiArrowTimeoutSeconds, boundTarget: target, bindElement: true)
                // An OK pressed before option mode opened must not confirm an option on release.
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .navKey(key: navKey, target: target),
                    .showToast(message: "🎯 选项/审批模式（↑↓←→选择 · OK确认 · Mic说决策 · Back退出）"),
                    .updateHUD
                ])
            }
            guard matchesTuiBoundTarget(target) else {
                setTuiArrowMode(false)
                return PolicyResult(effects: [.showToast(message: "⚠️ 窗口已切换，已退出选项模式"), .updateHUD])
            }
            tuiArrowExpiresAt = clock() + tuiArrowTimeoutSeconds
            return PolicyResult(effects: [.navKey(key: navKey, target: target)])

        case .up, .down:
            return handleUpDown(direction: button == .up ? .up : .down)

        case .ok:
            if tuiArrowMode, let target = verifiedAnyLocalAppTarget() {
                guard unclassifiedConfirmAllowed else {
                    return PolicyResult(effects: [.showToast(message: "安全模式下不遥控确认无审批浮层的提示，请回键盘确认")])
                }
                guard matchesTuiBoundTarget(target) else {
                    setTuiArrowMode(false)
                    stagedDraft = nil
                    lastCommittedDraftToken = nil
                    return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "⚠️ 窗口已切换，已取消选项确认"), .updateHUD])
                }
                setTuiArrowMode(false)
                stagedDraft = nil
                lastCommittedDraftToken = nil
                return PolicyResult(effects: [
                    .invalidateActiveGestures,
                    .sendReturn(target: target),
                    .updateHUD
                ])
            }
            if let target = (verifiedAllowlistedTarget() ?? verifiedAnyEditableTextTarget()),
               let draft = stagedDraft,
               draft.appGeneration == appGeneration,
               draft.elementGeneration == elementGeneration,
               draft.target.matchesInputElement(target),
               (clock() - draft.insertedAt) <= draftReturnWindowSeconds {
                stagedDraft = nil
                lastCommittedDraftToken = draft.token
                return PolicyResult(effects: [
                    .sendReturn(target: target),
                    .updateHUD
                ])
            }
            guard verifiedAnyLocalAppTarget() != nil else { return PolicyResult() }
            return PolicyResult(effects: [.showToast(message: "长按 OK ≥0.8s 直接批准；按 ←/→ 或 Netflix 选选项后短按 OK 确认")])

        default:
            return PolicyResult()
        }
    }

    private func handleLongPressTriggered(button: RemoteButton, threshold: TimeInterval, source: InputSourceKind, generation: UInt64) -> PolicyResult {
        if button == .mute && threshold >= 0.75 {
            boundMuteVoiceStop = nil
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
                let perm = remoteApprovalPermission(for: req)
                if perm.allowed {
                    boundApprovalDown = (bound.requestID, bound.source, bound.gestureGen, true)
                    return PolicyResult(effects: [.showToast(message: "✓ 已达长按阈值，松开 OK 即批准（\(req.toolName)）"), .updateHUD])
                }
                boundApprovalDown = nil
                return PolicyResult(effects: [.showToast(message: perm.rejectToast), .updateHUD])
            }
            return PolicyResult()

        case .appSwitcher, .cannedPrompts, .homeQuickActions, .cheatsheet:
            return PolicyResult()

        case .none:
            break
        }

        guard isLayerBAllowed(source: source) else { return PolicyResult() }

        if button == .power && threshold >= 0.75 {
            guard activeControlTarget == .localMac,
                  workMode != .codingOnly,
                  deviceControlAvailable,
                  powerButtonControlsDevice,
                  consumePowerDeviceCooldown() else {
                return PolicyResult()
            }
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .deviceControl(command: "tv:power", title: "电视电源开关")
            ])
        }

        if button == .ok && threshold >= elevatedHoldRequiredSeconds {
            guard let current = verifiedAnyLocalAppTarget() else {
                boundDirectConfirmDown = nil
                return PolicyResult(effects: [.showToast(message: "未检测到可确认的应用窗口（或处于安全输入中）"), .updateHUD])
            }
            guard accessibilityTrusted else {
                boundDirectConfirmDown = nil
                return PolicyResult(effects: [.showToast(message: "⚠️ 需先授权辅助功能权限才能向终端发回车批准（点顶部菜单栏 🎙 授权）"), .updateHUD])
            }
            guard let bound = boundDirectConfirmDown,
                  bound.source == source,
                  bound.gestureGen == generation,
                  bound.appGen == appGeneration,
                  bound.target.matchesSameBoundControl(current) else {
                return PolicyResult(effects: [.showToast(message: "请重新长按 OK ≥0.8s 确认"), .updateHUD])
            }
            guard unclassifiedConfirmAllowed else {
                return PolicyResult(effects: [.showToast(message: "安全模式下不遥控确认无审批浮层的提示，请回键盘确认"), .updateHUD])
            }
            boundDirectConfirmDown = (bound.target, bound.source, bound.gestureGen, bound.appGen, true)
            return PolicyResult(effects: [.showToast(message: "✓ 已达长按阈值，松开 OK 即向 \(displayName(current)) 发送确认/批准"), .updateHUD])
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
            guard target.focusResolved else {
                return PolicyResult(effects: [.showToast(message: "⚠️ 终端焦点未解析，已取消发送 Ctrl+C"), .updateHUD])
            }
            setTuiArrowMode(false)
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
            let perm = remoteApprovalPermission(for: req)
            guard qualificationTier == .native,
                  source == .iohid,
                  armed, !secureInputActive, currentTarget?.isSecureField != true,
                  perm.allowed,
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
                .updateHUD
            ])
        }
        if case .none = overlay, button == .ok, activeControlTarget == .localMac {
            let bound = boundDirectConfirmDown
            boundDirectConfirmDown = nil
            // Direct terminal confirm cannot verify the prompt's risk, so it obeys the same
            // switches that block remote approval of high-risk requests.
            guard armed, !secureInputActive,
                  unclassifiedConfirmAllowed,
                  accessibilityTrusted,
                  isLayerBAllowed(source: source),
                  let current = verifiedAnyLocalAppTarget(),
                  let bound,
                  bound.thresholdMet,
                  bound.source == source,
                  bound.gestureGen == generation,
                  bound.appGen == appGeneration,
                  bound.target.matchesSameBoundControl(current),
                  holdDuration >= elevatedHoldRequiredSeconds else {
                return PolicyResult()
            }
            setTuiArrowMode(false)
            stagedDraft = nil
            lastCommittedDraftToken = nil
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .sendConfirmReturn(target: bound.target),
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
        if tuiArrowMode, let target = verifiedAnyLocalAppTarget() {
            guard matchesTuiBoundTarget(target) else {
                setTuiArrowMode(false)
                return PolicyResult(effects: [.showToast(message: "⚠️ 窗口已切换，已退出选项模式"), .updateHUD])
            }
            tuiArrowExpiresAt = clock() + tuiArrowTimeoutSeconds
            return PolicyResult(effects: [.arrowKey(direction: direction, target: target)])
        }
        guard let target = verifiedAnyLocalAppTarget() else { return PolicyResult() }
        let isTerminal = (catalog[target.bundleID]?.isTerminal == true) || target.isTerminalInput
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
            let perm = remoteApprovalPermission(for: request)
            guard perm.allowed else {
                if request.hookMode == "pre_tool_use" && !preToolUseApprovalEnabled {
                    boundApprovalBackDown = nil
                    overlay = .none
                    _ = promoteNextApprovalIfNeeded(now: now)
                    return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: perm.rejectToast), .updateHUD])
                }
                return PolicyResult(effects: [.showToast(message: perm.rejectToast)])
            }
            guard !perm.requiresHold else {
                return PolicyResult(effects: [.showToast(message: perm.rejectToast)])
            }
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .resolveApproval(requestID: request.requestID, decision: .allow),
                .updateHUD
            ])
        case .up, .down, .left, .right:
            let perm = remoteApprovalPermission(for: request)
            guard perm.allowed, !perm.requiresHold else {
                let denyReason = perm.rejectToast.isEmpty ? "受安全限制不可遥控交还终端，请回键盘或按要求确认" : "受安全限制不可交还终端：\(perm.rejectToast)"
                return PolicyResult(effects: [.showToast(message: denyReason), .updateHUD])
            }
            boundApprovalDown = nil
            boundApprovalBackDown = nil
            overlay = .none
            _ = promoteNextApprovalIfNeeded(now: now)
            setTuiArrowMode(false)
            return PolicyResult(effects: [
                .invalidateActiveGestures,
                .passthroughApproval(requestID: request.requestID),
                .updateHUD
            ])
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
                displayName: profile.displayName,
                appGeneration: appGeneration,
                elementGeneration: elementGeneration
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
            if workMode == .codingOnly && chosen.text != "__stand_down__" {
                return PolicyResult(effects: [.showToast(message: "按 Back 关闭面板，再短按 Input 切到「问答／控机」"), .updateHUD])
            }
            overlay = .none
            guard homeVoiceAvailable else {
                return PolicyResult(effects: [.invalidateActiveGestures, .showToast(message: "家庭语音助理未运行"), .updateHUD])
            }
            if chosen.text == "__stand_down__" {
                return PolicyResult(effects: [.invalidateActiveGestures, .homeVoiceStandDown, .showToast(message: "🤫 正在抑制远场唤醒…"), .updateHUD])
            }
            return PolicyResult(effects: [.invalidateActiveGestures, .homeVoiceAsk(text: chosen.text), .showToast(message: "🏠 \(chosen.title)"), .updateHUD])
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

    /// Collapse only the ASR gap in an explicit bilingual wake prefix.
    public static func normalizedWakePrefix(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
            of: #"(?i)^([问让])\h+(?=(?:codex|ai)(?:[\h,，:：!！?？、]|$))"#,
            with: "$1", options: .regularExpression)
    }

    public static func extractHomeVoiceWakeCommand(from raw: String) -> String? {
        let trimmed = normalizedWakePrefix(raw)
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
            // A trailing question mark is part of the command, including for Home Voice.
            let body = String(rest.drop { $0.unicodeScalars.allSatisfy(trimSet.contains) })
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

        // A colon right after the verb explicitly marks literal content. With
        // no colon, never guess what an unfamiliar input-method request means.
        for prefix in ["帮我输入", "输入"] where trimmed.hasPrefix(prefix) {
            let payload = trimmed.dropFirst(prefix.count).drop {
                $0.isWhitespace || "，,、。；;！？!?".contains($0)
            }
            if payload.hasPrefix("法") {
                let words = ["法治", "法律", "法庭", "法官", "法式", "法学", "法国", "法语", "法规",
                             "法条", "法人", "法院", "法医", "法师", "法则", "法制", "法理", "法典",
                             "法案", "法定", "法务", "法网", "法拉", "法宝", "法子", "法源", "法门",
                             "法币", "法事", "法令", "法老", "法兰", "法甲", "法西斯"]
                guard words.contains(where: { payload.hasPrefix($0) }) else { return nil }
            }
        }
        for directPrefix in ["输入文字", "打字输入", "帮我输入"] {
            if trimmed.hasPrefix(directPrefix) {
                let after = trimmed.dropFirst(directPrefix.count)
                let body = String(after.drop { ($0.unicodeScalars.first.map { delimiters.contains($0) } == true) || $0.isWhitespace })
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    return body
                }
            }
        }
        for delimitedPrefix in ["输入", "打字"] {
            guard trimmed.hasPrefix(delimitedPrefix) else { continue }
            let rest = trimmed.dropFirst(delimitedPrefix.count)
            guard let firstScalar = rest.unicodeScalars.first, delimiters.contains(firstScalar) else {
                continue
            }
            let body = String(rest.drop { ($0.unicodeScalars.first.map { delimiters.contains($0) } == true) || $0.isWhitespace })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                return body
            }
        }
        return nil
    }

    private static func containsQuestionMarker(_ raw: String) -> Bool {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[\\s。.!！~～]+$", with: "", options: .regularExpression)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("?") || trimmed.contains("？") {
            return true
        }
        let noSpace = trimmed
            .replacingOccurrences(of: "[\\s，,。.!！~～:：、]+", with: "", options: .regularExpression)
            .lowercased()
        if noSpace.hasSuffix("吗") || noSpace.hasSuffix("么") || noSpace.hasSuffix("呢") {
            return true
        }
        if noSpace.contains("还是") {
            return true
        }
        if noSpace.range(of: "(?:行不行|好不好|要不要|可不可以|能不能|是不是|对不对|准不准|批不批|同不同意|允不允许|通不通过)", options: .regularExpression) != nil {
            return true
        }
        if noSpace.range(of: "^(?:为什么|为啥|怎么|如何|是不是|能不能|可不可以|要不要|什么|哪里|哪个|几个)", options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func extractExplicitReplyBody(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let colonDelimiters = CharacterSet(charactersIn: ":：")
        let softDelimiters = CharacterSet(charactersIn: " \t,，、")
        let allowedStartDelimiters = colonDelimiters.union(softDelimiters)
        for prefix in ["自定义决策", "其他决策", "其他意见", "告诉它", "决策", "回复"] {
            guard lower.hasPrefix(prefix) else { continue }
            let restStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
            let rest = trimmed[restStart...]
            guard let firstScalar = rest.unicodeScalars.first, allowedStartDelimiters.contains(firstScalar) else {
                continue
            }
            let isColon = colonDelimiters.contains(firstScalar)
            let afterLeading = rest.drop { allowedStartDelimiters.contains($0.unicodeScalars.first!) || $0.isWhitespace }
            let body = String(afterLeading).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            if !isColon && (containsQuestionMarker(trimmed) || containsQuestionMarker(body)) {
                return nil
            }
            return body
        }
        return nil
    }

    public static func parseApprovalVoiceIntent(from raw: String) -> ApprovalVoiceIntent? {
        if let explicitBody = extractExplicitReplyBody(from: raw) {
            let cleanedExplicit = TextSanitizer.sanitizeForTerminal(explicitBody)
            return cleanedExplicit.isEmpty ? nil : .customDecision(cleanedExplicit)
        }
        guard !containsQuestionMarker(raw) else { return nil }
        let cleaned = TextSanitizer.sanitizeForTerminal(raw)
        guard !cleaned.isEmpty, !containsQuestionMarker(cleaned) else { return nil }
        let stripped = cleaned
            .replacingOccurrences(of: "[\\s，,。.!！?？、~～:：]+", with: "", options: .regularExpression)
            .lowercased()
        guard !stripped.isEmpty else { return nil }

        let trimmedAction = stripped.replacingOccurrences(
            of: "^(?:请|帮我|直接|点一下|点|点击)+",
            with: "",
            options: .regularExpression
        )
        let approveWords: Set<String> = [
            "批准", "同意", "允许", "通过", "确认", "可以", "好的", "好", "执行", "继续",
            "ok", "yes", "approve", "allow", "confirm"
        ]
        if approveWords.contains(trimmedAction) {
            return .approve
        }
        let denyWords: Set<String> = [
            "拒绝", "不同意", "取消", "不要", "不行", "算了", "阻止", "禁止",
            "no", "deny", "reject", "cancel"
        ]
        if denyWords.contains(trimmedAction) {
            return .deny
        }
        let switchOptionWords: Set<String> = [
            "换个选项", "选其他", "其他选项", "看选项", "切到选项", "选择其他选项",
            "交回终端", "交还终端", "回终端选", "回终端", "交回终端选选项", "交还终端选选项", "转回终端选选项"
        ]
        if switchOptionWords.contains(trimmedAction) {
            return .switchToOptions
        }
        if let optionNum = parseOptionDigit(fromNormalized: stripped) {
            return .selectOption(optionNum)
        }
        return nil
    }

    public static func parseStandaloneApprovalOrOptionCommand(from raw: String) -> StandaloneVoiceControlCommand? {
        if let explicitBody = extractExplicitReplyBody(from: raw) {
            return .reply(explicitBody)
        }
        guard !containsQuestionMarker(raw) else { return nil }
        let cleaned = TextSanitizer.sanitizeForTerminal(raw)
        guard !cleaned.isEmpty, !containsQuestionMarker(cleaned) else { return nil }
        let stripped = cleaned
            .replacingOccurrences(of: "[\\s，,。.!！?？、~～:：]+", with: "", options: .regularExpression)
            .lowercased()
        guard !stripped.isEmpty else { return nil }

        let confirmWords: Set<String> = [
            "批准", "同意批准", "确认批准", "允许执行", "点批准", "点允许", "点确认", "点同意"
        ]
        if confirmWords.contains(stripped) {
            return .confirm
        }
        let cancelWords: Set<String> = [
            "拒绝", "点拒绝", "取消操作", "不同意"
        ]
        if cancelWords.contains(stripped) {
            return .cancel
        }
        if let optionNum = parseOptionDigit(fromNormalized: stripped) {
            return .selectOption(optionNum)
        }
        if ["上一个", "上一个选项", "往上", "往上选", "向上", "向上选"].contains(stripped) {
            return .arrow(.up)
        }
        if ["下一个", "下一个选项", "往下", "往下选", "向下", "向下选"].contains(stripped) {
            return .arrow(.down)
        }
        return nil
    }

    private static func parseOptionDigit(fromNormalized stripped: String) -> Int? {
        let zhDigits: [String: Int] = [
            "1": 1, "一": 1,
            "2": 2, "二": 2, "两": 2,
            "3": 3, "三": 3,
            "4": 4, "四": 4,
            "5": 5, "五": 5,
            "6": 6, "六": 6,
            "7": 7, "七": 7,
            "8": 8, "八": 8,
            "9": 9, "九": 9,
        ]
        let patterns = [
            "^(?:选|选择|点)?第([1-9一二两三四五六七八九])(?:个|项|个选项)?$",
            "^(?:选项|选)([1-9一二两三四五六七八九])(?:个|项)?$"
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat),
               let match = regex.firstMatch(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: stripped) {
                return zhDigits[String(stripped[range])]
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

    public var canInterruptVoice: Bool {
        hasInFlightRemoteVoice || isRecording || !pendingTranscriptionSessions.isEmpty
    }

    public var voiceStopHint: String {
        (isLayerBAllowed(source: .iohid) || isLayerBAllowed(source: .btleServerLog))
            ? "短按静音键停止" : "菜单栏「停止当前语音」"
    }

    /// Used by a qualified remote and by the local menu, but never routes another key or approval.
    public func interruptVoice() -> PolicyResult {
        guard canInterruptVoice else { return PolicyResult() }
        let resetASR = !pendingTranscriptionSessions.isEmpty
        var effects: [PolicyEffect] = [.invalidateActiveGestures]
        _ = cancelAllVoiceSessions(into: &effects)
        effects += [.interruptRemoteVoice(resetASR: resetASR), .updateHUD]
        return PolicyResult(effects: effects)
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
              (target.isEditableTextFocus || target.isTerminalInput),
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

    private func verifiedAnyLocalAppTarget() -> TargetSnapshot? {
        guard let target = currentTarget,
              !secureInputActive,
              !target.isSecureField else {
            return nil
        }
        return target
    }

    private func verifiedAnyEditableTextTarget() -> TargetSnapshot? {
        guard let target = currentTarget,
              !secureInputActive,
              target.focusResolved,
              target.isEditableTextFocus,
              !target.isSecureField else {
            return nil
        }
        return target
    }

    private func verifiedAnyResolvedLocalAppTarget() -> TargetSnapshot? {
        guard let target = currentTarget,
              !secureInputActive,
              target.focusResolved,
              !target.isSecureField else {
            return nil
        }
        return target
    }

    private func displayName(_ target: TargetSnapshot) -> String {
        if let known = catalog[target.bundleID]?.displayName {
            return known
        }
        let appName = target.appDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return appName.isEmpty ? target.bundleID : appName
    }
}
