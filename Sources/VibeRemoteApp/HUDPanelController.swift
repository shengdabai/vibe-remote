import AppKit
import SwiftUI
import VibeRemoteCore

public final class HUDStateModel: ObservableObject {
    @Published public var isRecording: Bool = false
    @Published public var isHomeVoiceRecording: Bool = false
    @Published public var isApprovalVoiceRecording: Bool = false
    @Published public var audioRMS: Double = 0
    @Published public var recordingDuration: Double = 0
    @Published public var armed: Bool = true
    @Published public var tuiArrowMode: Bool = false
    @Published public var workMode: RemoteWorkMode = .auto
    @Published public var toastMessage: String?
    @Published public var overlay: OverlayMode = .none
    @Published public var pendingApprovalCount: Int = 0
    @Published public var approvalRemainingSeconds: Int = 0
    @Published public var approvalHoldReady: Bool = false
    @Published public var allowAllRemoteApprovals: Bool = true
    @Published public var strictSafetyMode: Bool = false
    @Published public var controlTarget: RemoteControlTarget = .localMac
    @Published public var targetName: String = "未聚焦编码窗口"
}

struct HUDOverlayView: View {
    @ObservedObject var model: HUDStateModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            if let toast = model.toastMessage, !toast.isEmpty {
                Text(toast)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
            }

            overlayContent
        }
        .padding(14)
        .frame(width: 340)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(model.isRecording ? Color.red : (model.armed ? Color.green : Color.orange))
                .frame(width: 9, height: 9)

            if model.isRecording {
                Text(
                    model.isApprovalVoiceRecording
                        ? String(format: "选项／审批 %.1fs", model.recordingDuration)
                        : (model.isHomeVoiceRecording
                            ? String(format: "问答／控机 %.1fs", model.recordingDuration)
                            : String(format: "只听写 %.1fs · 不发送", model.recordingDuration))
                )
                .font(.system(size: 12, weight: .semibold))
            } else if !model.armed {
                Text("🔒 已锁定")
                    .font(.system(size: 12, weight: .semibold))
            } else if model.tuiArrowMode {
                Text("🎯 选项/审批 · OK ↵")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.22), in: Capsule())
            } else if case .device(_, let devName, let devKind) = model.controlTarget {
                let icon = (devKind == "mac") ? "💻" : "📱"
                Text("\(icon) \(devName)")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.22), in: Capsule())
            } else if model.workMode == .homeVoice {
                Text("🗣 问答／控机")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.22), in: Capsule())
            } else {
                Text("✍️ 只听写")
                    .font(.system(size: 12, weight: .semibold))
            }

            Spacer()

            Text(model.targetName)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var overlayContent: some View {
        switch model.overlay {
        case .none:
            EmptyView()

        case .approval(let req):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("\(sourceDisplayName(req.source)) · \(req.toolName)")
                        .font(.system(size: 12, weight: .bold))
                    Spacer()
                    if model.pendingApprovalCount > 0 {
                        Text("+\(model.pendingApprovalCount) 排队")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                    }
                    if model.approvalRemainingSeconds > 0 {
                        Text("\(model.approvalRemainingSeconds)s")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(model.approvalRemainingSeconds <= 5 ? .red : .secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Text(riskBadge(req.risk))
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(riskColor(req.risk).opacity(0.22), in: Capsule())
                }
                Text("📁 \(req.workspace?.isEmpty == false ? req.workspace! : "未知工作区")")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(req.summary)
                    .font(.system(size: 11, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                if model.approvalHoldReady {
                    Text("✓ 已达长按阈值，松开 OK 即批准")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Text(approvalHint(req.risk))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

        case .appSwitcher(let selectedIndex, let apps):
            VStack(alignment: .leading, spacing: 4) {
                Text("切换编码窗口（↑↓ 选择 · OK 切换）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(apps.enumerated()), id: \.offset) { idx, app in
                    Text(app.displayName)
                        .font(.system(size: 12, weight: idx == selectedIndex ? .bold : .regular))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(idx == selectedIndex ? Color.accentColor.opacity(0.25) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                }
            }

        case .cannedPrompts(let selectedIndex, let prompts):
            VStack(alignment: .leading, spacing: 4) {
                Text("预设草稿（↑↓ 选择 · OK 插入不自动发送）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(prompts.enumerated()), id: \.offset) { idx, item in
                    Text("\(item.title)：\(item.text)")
                        .font(.system(size: 12, weight: idx == selectedIndex ? .bold : .regular))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(idx == selectedIndex ? Color.accentColor.opacity(0.25) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                }
            }

        case .homeQuickActions(let selectedIndex, let actions):
            quickActionsView(selectedIndex: selectedIndex, actions: actions)

        case .cheatsheet:
            VStack(alignment: .leading, spacing: 3) {
                Text("G9N9N 按键速查（按任意确认/返回关闭）")
                    .font(.system(size: 11, weight: .bold))
                Text("审批：OK 批准 · Back 拒绝 · ↑↓←→ 选其他选项 · Mic 语音决策")
                    .font(.system(size: 11))
                Text("终端/弹窗：长按 OK ≥0.8s 随时批准 · ←/→ 或 Netflix 切选项模式")
                    .font(.system(size: 11))
                Text("语音输入：光标在任意输入框即可听写；或说「去备忘录输入…」直达")
                    .font(.system(size: 11))
                Text("短按 Input：切换语音模式 · 菜单栏可停止语音")
                    .font(.system(size: 11))
                Text("Power：短按开关空调/主设备 · 长按开关电视 · 长按 Input：全屋设备面板")
                    .font(.system(size: 11))
                Text("跨设备：Input→📱手机/💻电脑 接管手机或远程 Mac · 长按 Back 退回")
                    .font(.system(size: 11))
            }
        }
    }

    @ViewBuilder
    private func quickActionsView(selectedIndex: Int, actions: [HomeQuickActionItem]) -> some View {
        let clamped = actions.isEmpty ? 0 : max(0, min(selectedIndex, actions.count - 1))
        let categories = HomeQuickActionItem.orderedCategories(in: actions)
        let activeCat = categories.first(where: { $0.indices.contains(clamped) }) ?? ("🏠 快捷", [])
        let indices = activeCat.indices
        let pos = indices.firstIndex(of: clamped) ?? 0
        let windowSize = 7
        let start = max(0, min(pos - windowSize / 2, max(0, indices.count - windowSize)))
        let end = min(indices.count, start + windowSize)
        let visibleIndices = Array(indices[start..<end])

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach(Array(categories.enumerated()), id: \.offset) { _, cat in
                    let isSelected = (cat.category == activeCat.category)
                    Text(cat.category)
                        .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.28) : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                }
            }
            if start > 0 {
                Text("▲")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            ForEach(visibleIndices, id: \.self) { idx in
                Text(actions[idx].title)
                    .font(.system(size: 12, weight: idx == clamped ? .bold : .regular))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(idx == clamped ? Color.accentColor.opacity(0.25) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            }
            if end < indices.count {
                Text("▼")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            Text("←→ 切设备 · ↑↓ 选操作 · OK 执行 · Back 关闭")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
    }

    private func riskBadge(_ risk: ApprovalRiskLevel) -> String {
        switch risk {
        case .low: return "LOW"
        case .elevated: return "ELEVATED"
        case .destructive: return "HIGH RISK"
        case .unknown: return "UNKNOWN"
        }
    }

    private func riskColor(_ risk: ApprovalRiskLevel) -> Color {
        switch risk {
        case .low: return .green
        case .elevated: return .orange
        case .destructive, .unknown: return .red
        }
    }

    private func sourceDisplayName(_ source: String) -> String {
        switch source {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "agy": return "Antigravity"
        case "cursor": return "Cursor"
        default: return source
        }
    }

    private func approvalHint(_ risk: ApprovalRiskLevel) -> String {
        if !model.strictSafetyMode && (risk == .low || (model.allowAllRemoteApprovals && (risk == .elevated || risk == .destructive || risk == .unknown))) {
            return "短按 OK 批准 · Back 拒绝 · ↑↓←→ 选其他选项 · Mic 语音决策"
        }
        switch risk {
        case .low: return "短按 OK 批准 · Back 拒绝 · ↑↓←→ 选选项 · Mic 语音决策"
        case .elevated: return "长按 OK ≥0.8s 松开批准 · Back 拒绝 · ↑↓←→ 选选项 · Mic 语音决策"
        case .destructive, .unknown:
            return model.allowAllRemoteApprovals
                ? "高危确认：长按 OK ≥0.8s 松开批准 · Back 拒绝 · ↑↓←→ 选选项 · Mic 语音决策"
                : "禁止遥控批准，请回键盘确认 · Back 可拒绝 · ↑↓ 选选项"
        }
    }
}

public final class HUDPanelController {
    private let panel: NSPanel
    public let model = HUDStateModel()
    private var hideWorkItem: DispatchWorkItem?
    private var toastClearWorkItem: DispatchWorkItem?

    public init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 120),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: HUDOverlayView(model: model))
    }

    public func refresh(policy: ActionPolicyEngine, toast: String? = nil) {
        model.isRecording = policy.isRecording
        let dest = policy.activeVoiceSession?.destination
        model.isHomeVoiceRecording = (dest == .homeVoice)
        model.isApprovalVoiceRecording = (dest == .approvalDecision || dest == .tuiOptionDecision
            || policy.activeVoiceSession?.tuiArrowModeAtStart == true)
        model.armed = policy.armed
        model.tuiArrowMode = policy.tuiArrowMode
        model.workMode = policy.workMode
        model.overlay = policy.overlay
        model.pendingApprovalCount = policy.pendingApprovalQueue.count
        model.approvalHoldReady = policy.isApprovalHoldReady
        model.allowAllRemoteApprovals = policy.allowAllRemoteApprovals
        model.strictSafetyMode = policy.strictSafetyMode
        model.controlTarget = policy.activeControlTarget
        if case .approval(let req) = policy.overlay {
            model.approvalRemainingSeconds = max(0, Int(ceil(req.expiresAt - ProcessInfo.processInfo.systemUptime)))
        } else {
            model.approvalRemainingSeconds = 0
        }
        if let toast {
            model.toastMessage = toast
            toastClearWorkItem?.cancel()
            let clearItem = DispatchWorkItem { [weak self] in
                self?.model.toastMessage = nil
            }
            toastClearWorkItem = clearItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: clearItem)
        }
        if case .device(_, let devName, _) = policy.activeControlTarget {
            model.targetName = "遥控：\(devName)"
        } else {
            switch policy.workMode {
            case .homeVoice:
                model.targetName = "家庭语音助理"
            case .auto:
                if policy.accessibilityTrusted,
                   let target = policy.currentTarget,
                   target.focusResolved,
                   !target.isSecureField {
                    if let profile = policy.catalog[target.bundleID], profile.allowInteractiveLayerB {
                        model.targetName = profile.displayName
                    } else if target.isEditableTextFocus {
                        let appName = target.appDisplayName.isEmpty ? target.bundleID : target.appDisplayName
                        model.targetName = "\(appName) · 可听写"
                    } else if policy.homeVoiceAvailable {
                        model.targetName = "自动 → 家庭语音"
                    } else {
                        model.targetName = target.appDisplayName.isEmpty ? "未聚焦编码窗口" : target.appDisplayName
                    }
                } else if policy.homeVoiceAvailable {
                    model.targetName = "自动 → 家庭语音"
                } else {
                    model.targetName = "未聚焦编码窗口"
                }
            case .codingOnly:
                if let target = policy.currentTarget {
                    model.targetName = policy.catalog[target.bundleID]?.displayName
                        ?? (target.appDisplayName.isEmpty ? target.bundleID : target.appDisplayName)
                } else {
                    model.targetName = "请先点进输入框"
                }
            }
        }

        let shouldStayVisible = policy.isRecording || policy.overlay != .none || policy.tuiArrowMode || !policy.armed || (toast != nil)
        if shouldStayVisible {
            positionTopRight()
            panel.orderFront(nil)
            hideWorkItem?.cancel()
            if !policy.isRecording && policy.overlay == .none && !policy.tuiArrowMode && policy.armed {
                let item = DispatchWorkItem { [weak self] in
                    self?.model.toastMessage = nil
                    self?.panel.orderOut(nil)
                }
                hideWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
            }
        } else {
            panel.orderOut(nil)
        }
    }

    private func positionTopRight() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = screen.visibleFrame
        let size = panel.contentView?.fittingSize ?? NSSize(width: 340, height: 110)
        panel.setFrame(
            NSRect(
                x: frame.maxX - size.width - 20,
                y: frame.maxY - size.height - 20,
                width: size.width,
                height: size.height
            ),
            display: true
        )
    }
}
