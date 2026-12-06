# VibeRemote 技术方案与安全边界

## 1. 目标与架构总览

将 **Google Chromecast Voice Remote（型号 G9N9N，VID `0x18D1` / PID `0x9450`）** 改造为 Apple Silicon macOS（macOS 14+）上的 **Vibe Coding 语音与审批控制器**。

- **纯原生 Swift 菜单栏控制面（`VibeRemoteApp`）+ 本地常驻 MLX ASR Worker（`worker/asr_worker.py`）**：
  - 通过 CoreBluetooth 直连 G9N9N 的 ATVV（Android TV Voice）GATT 服务，解码 IMA-ADPCM 16kHz 单声道音频，直接经私有 `stdin/stdout` JSONL 管道送入本地离线 Qwen3-ASR 0.6B（默认路径 `~/.local/share/vibe-remote-asr/qwen-0.6b`，可用环境变量覆盖）。
  - **零虚拟声卡驱动**：不安装 BlackHole，不修改系统默认麦克风与音频输出设置。
  - **5 分钟空闲自动卸载**：Worker 在空闲 300s 后卸载模型并清理 MLX cache；若本地 ASR 模型目录缺失，立即返回 `model-not-found` 并完整保留遥控器导航、AI 审批与按键功能。

```text
G9N9N 语音键 ──(CoreBluetooth ATVV)──▶ IMA-ADPCM 解码 (16kHz PCM16) ──▶ asr_worker.py (MLX Qwen3-ASR 0.6B)
                                                                                 │
G9N9N 14 键  ──(IOHID 或 opt-in BTLEServer log)──▶ GestureStateMachine ──▶ ActionPolicy (Layer A + Layer B)
                                                                                 │
AI 工具审批 Hook ──(Unix Socket 0600, UID 校验)───────────────────────────────────┘
```

## 2. G9N9N 硬件批次兼容与能力探针

| 批次特征 | 按键 HID 格式 | macOS 原生 IOHID 表现 | 接入策略 |
|---|---|---|---|
| `HID 0x0110 / FW 26.2` | Report ID `1`（2 字节索引） | 完整到达 | `native`：原生 `IOHIDManager` |
| `DIS A0 / FW 26.7` | Report ID `1`（单键 1 字节短包） | 单键被 `BTLEServer` 丢弃 | `logCompatibility`：按需安装最小 `.mobileconfig` 从 `com.apple.bluetooth` 日志 100ms 归因恢复 |
| `HID 0x0110 / FW 26.0` | Report ID `1`（单键未进公开 IOHID） | 单键丢弃 | `logCompatibility`：同上 |
| `HID 0x011B`（兼容批次） | Report ID `2`（2 字节 LE usage） | 全键丢弃；语音约 60s 断流 | `logCompatibility`（按键）+ 语音 60s 安全停麦保稿 |

**安全原则**：
1. 不按固件号硬编码路由，以 `vibe-remote-probe qualify` 实测能力为准。
2. `.mobileconfig` 默认关闭，仅针对 `com.apple.bluetooth` 开启 `Enable-Private-Data` + `Level=Debug`（不持久化写盘）。
3. 100ms 关联窗口内若出现多外设并发派发、`redacted`（`<private>`）或目标外设未登记，严格 Fail-Closed 丢弃事件。
4. 日志恢复通道禁止直接授予 Layer A 结构化审批；仅在通过 14 键验收且显式开启 opt-in 后允许驱动 Layer B。

## 3. 双层批准/发送与 15 键人体工学布局

### Layer A — 全终端多 AI 客户端结构化审批（Unix Socket `~/.cache/vibe-remote/ipc.sock`）
- 目录 `0700`，Socket `0600`，校验对端 `UID == getuid()`；IPC 默认超时 45s、上限 90s（`claude`/`codex` Hook 默认 50s，`agy`/`cursor` 默认 45s），HUD 审批卡片右上角实时显示剩余秒数倒计时（≤ 5s 变红）。
- `integrations/claude-hook.py` 接入 Claude Code / Codex CLI / ChatGPT / Antigravity（含 `call_mcp_tool`） / Cursor / Orca 及各类 macOS 终端内运行的会话，按 4 级风险分类并要求原生 HID 独占 + **新请求展示后重新按下 `OK`/`Back`** 绑定校验：
  - `low`（内置只读工具与只读 Shell/Git 命令）：短按 `OK` 批准（长按 ≥ 0.8s 松开亦可）；`Back` 拒绝。
  - `elevated`（文件编辑、常规构建测试命令、非敏感路径 MCP 工具）：长按 `OK ≥ 0.8s` 看到绿色确认条后松开批准。
  - `destructive` / `unknown`（危险命令、管道/元字符、敏感路径 `.env`/`.ssh`/密钥等、未识别工具）：默认在开启「遥控直接批准全部终端请求」时允许长按 `OK ≥ 0.8s` 看到绿色确认条后松开批准（短按不误放行）；关闭菜单开关或设置 `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` 时立即回退为仅键盘确认（`PreToolUse` 通道下 0ms 瞬时放行给原生界面）。
- 永不返回永久通配放行；超时、锁定、Secure Input 或断连直接交还原生弹窗。

### Layer B — 16 款交互式终端/编码窗口控制与智能联动语音
支持 16 款白名单终端与编码应用（Ghostty、Terminal、iTerm2、Warp、WezTerm、Kitty、Cursor、Antigravity、Claude、ChatGPT / Codex、Gemini、Orca、Claudepot、VS Code、Zed、Xcode）及可选本地家庭语音 Socket / 设备桥接（默认 `auto` 智能联动模式：焦点与辅助功能就绪时听写编码草稿，否则无缝降级至设备指令或家庭语音，且远场暂停时透明执行后自动恢复原暂停状态）。按键注入与剪贴板粘贴统一采用 `.cghidEventTap`（按前校验前台 `bundleID`、`pid` 与 Secure Input），确保 Electron/Orca 等终端宿主稳定接收，并支持在辅助功能授权变化时自动检测刷新状态。

| 按键 | 短按 / 默认 | 长按 / 说明 |
|---|---|---|
| **Mic** | 按住说话，松开转写并插入草稿（永不自动发送） | 可在菜单栏切为点按免提切换；兼容批次 60s 安全停麦保留草稿 |
| **Up / Down** | 滚动视图（终端应用发 `Shift+PageUp`/`Shift+PageDown` 防误入备用屏历史；可连发） | HUD 打开或进入 TUI 模式时改为上下方向键（不连发） |
| **Left / Right** | 设备面板切分组 / HUD 内部切换 / 家庭语音模式下切歌 | 不向未打开浮层的前台编码窗口泄漏 |
| **OK** | HUD 确认；审批 `low` 单按批准；草稿后 / TUI 模式下发单次 `Return` | Layer A 审批或空闲态任意白名单终端内长按 `>=0.8s` 见绿条松开批准/发回车（短按空闲态仍拦截防误触） |
| **Back** | 拒绝审批 / 取消录音 / 关闭 HUD / 退出 TUI / 家庭模式退回 `auto`；否则发 `Esc` | 长按 `>=0.8s` 在白名单终端内发 `Ctrl+C`（动态提示当前终端名称） |
| **Home** | 打开运行中编码应用切换浮层 | — |
| **YouTube** | 打开预设草稿菜单（`继续` / `跑测试并验证` 等，仅插入草稿） | — |
| **Netflix** | 切换临时 `↑↓ TUI · OK ↵` 模式（OK/Back/15s 空闲/切窗自动退出） | 长按显示快捷键速查浮窗 |
| **Input** | 切换 `🏠 随时控机（homeVoice）` 与 `💻+🏠 智能联动（auto）` | 长按 `>=0.8s` 打开四分组设备与快捷指令面板（`📺 电视 / 🖥 屏幕 / ❄️ 空调 / 🏠 快捷`） |
| **Vol+ / Vol-** | 通过可选家庭语音 Socket 调节音量 | 默认被 IOHID 独占拦截，不泄漏系统按键 |
| **Mute** | 智能打断播报或暂停/继续播放 | 长按 `>=0.8s` 一键锁定/暂停遥控器（`🔒 已锁定`） |
| **Power** | 切换远场唤醒静音状态 | — |

- **安全模式对比（默认家庭顺滑模式 vs 可选安全限制模式 `VIBE_REMOTE_STRICT_SAFETY=1`）**：
  - 默认家庭单人使用时：禁用长按 `Mute` 锁屏，短按 `OK` 即批准各风险审批（仍要求请求出现后重新按下 `OK` 的 Layer A 绑定校验），`Power` 短按切换 `power_target` 设备（长按切换电视电源），语音可独立直控电视/屏幕/空调/`custom_devices`。
  - 开启菜单「安全限制模式」或设置 `VIBE_REMOTE_STRICT_SAFETY=1` 后：`ELEVATED`/`HIGH RISK` 需长按 `OK ≥ 0.8s` 确认，允许长按 `Mute ≥ 0.8s` 锁屏，配合 `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` 可禁止高危遥控审批。

### 通用全屋设备与多后端控制（`worker/home_devices.py`）
- **配置与状态隔离**：默认配置文件 `~/.local/share/vibe-remote/devices.json` 与状态文件 `device-state.json` 均以 `0600` 权限创建；所有子进程调用使用固定 `argv` 列表（禁止 `shell=True`），SSH 与 Webhook URL 均经过严格校验（HTTP/HTTPS 仅限安全方案）。
- **电视 / 屏幕 / 空调 / `custom_devices` 后端**：
  - 本地与远程屏幕通过 BetterDisplay CLI（DDC/亮度）及 `BatchMode=yes` SSH 控制；
  - 智能电视优先走多网段局域网 Wi-Fi ADB，待机不可达时回退至 `android_miremote`（Android 万能遥控 UI 闭环）或 Android USB 红外桥；
  - 红外桥接（`android/home-remote-ir/`）通过 `adb shell content call` 调用同步 `IrContentProvider`（兼容 Android O+ 后台限制，保留 `IrBroadcastReceiver` 兜底与 `WakeActivity` 解除安装停止态）；支持 `probe-panasonic` 遍历松下多机型码库；
  - 空调与通用设备支持 `android_miremote` 闭环读取并调节开关、模式（制冷/制热/除湿/送风/自动）、温度、风速（高/中/低/自动）与风向/扫风，支持 `custom_devices` 接入任意 `raw_ir`、`android_miremote`、`mijia` 或 `http_webhook`（Home Assistant 等）。

## 4. 信任边界与安全保护
- Secure Input（`IsSecureEventInputEnabled`）或 `AXSecureTextField` 激活时立即锁定并拦截文本注入。
- 剪贴板粘贴路径先剥离控制字符和尾部换行，检查 `NSPasteboard.changeCount` 确认所有权后才还原剪贴板。
- 焦点变化（切窗或切 Tab）立即取消在途草稿写入与 TUI 模式；同应用内的终端窗口标题刷新（如 CLI 状态旋转动画）通过 `appGeneration` 保持长按 `OK` 审批/确认连贯，跨应用或跨 `pid` 切换则立即作废。物理长按跨模式切换时通过 `generation` 抑制二次触发。

## 5. 两阶段验收标准
- **Phase 1（配对前离线验证）**：`swift test` 单元测试（ADPCM 黄金向量、HID/BTLEServer 解析与 100ms 歧义丢弃、假时钟手势与跨模式防重入、双层策略）、本地 ASR 静音与缺模型降级测试、AI Hook 集成测试、`package-app.sh` 签名校验与 `--smoke-test` 无聚焦冒烟。
- **Phase 2（遥控器物理配对后）**：`vibe-remote-probe qualify --no-output` 真机按键与语音验收 + `scripts/acceptance.sh` 真机闭环。
