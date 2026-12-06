# VibeRemote

Turn an inexpensive **Google TV / Chromecast Voice Remote (G9N9N, VID `0x18D1` / PID `0x9450`)** into a **macOS hands-free AI coding controller, tool-approval remote, and voice-command bridge**.

用一根成本极低的 **Google TV / Chromecast 语音遥控器（G9N9N）**，在苹果芯片 Mac 上**单手语音输入写代码、远程审批 AI 工具调用、切换编辑器窗口**，并可选择直连本地家庭语音服务实现随时语音控机。

---

## English Overview

- **Direct BLE ATVV Audio + Offline Local ASR**: Connects to the remote's Android TV Voice (ATVV) GATT service over CoreBluetooth, decodes 16 kHz IMA-ADPCM audio in-process, and sends PCM directly to a local offline MLX Qwen3-ASR Python worker (`worker/asr_worker.py`) — **no virtual audio drivers (no BlackHole) and no changes to your system microphone/speaker defaults**.
- **Two-Layer AI Coding Approval & Safe Control**:
  - **Layer A (Full-Terminal AI Approval Hooks)**: `scripts/install-ai-hooks.py` installs `integrations/claude-hook.py` across **Claude Code**, **Codex CLI / ChatGPT Desktop**, **Antigravity (`agy`)**, **Cursor**, and sessions running inside **Orca** or any macOS terminal via an owner-only Unix domain socket (`~/.cache/vibe-remote/ipc.sock`, 45–50s default timeout / up to 90s TTL). `LOW`-risk reads approve with a single `OK` tap (or hold); `ELEVATED` edits/dev commands/MCP tools and `HIGH RISK` / `UNKNOWN` requests approve by holding `OK >= 0.8s` until the green release banner appears; `Back` denies immediately. An optional menu bar toggle or `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` restores strict keyboard-only mode for high-risk/unknown actions.
  - **Layer B (16 Allowlisted Terminals & IDEs + Anytime Hold-OK Confirm)**: Supports Ghostty, Terminal, iTerm2, Warp, WezTerm, Kitty, Cursor, Antigravity, Claude, ChatGPT / Codex, Gemini, Orca, Claudepot, VS Code, Zed, and Xcode. Voice transcripts paste safely as drafts (never auto-submitting `Enter`), `TUI Arrow Mode` (`Netflix`) lets you pick interactive terminal options, holding `OK >= 0.8s` in idle state directly sends `Return` to the focused allowlisted terminal/IDE (via `.cghidEventTap` for Electron/Orca compatibility, surviving terminal title spinner updates), and long-press `Mute >= 0.8s` locks the remote immediately.
- **Optional 4-Tab Home Device Control (`long-press Input` + Voice)**: Long-pressing `Input` opens a 4-tab control panel (`📺 TV / 🖥 Displays / ❄️ AC / 🏠 Quick Actions`) backed by `worker/home_devices.py` and `~/.local/share/vibe-remote/devices.json`, supporting smart TVs (Wi-Fi ADB + optional USB Android `ConsumerIrManager` bridge in `android/home-remote-ir/`), BetterDisplay monitors & BatchMode SSH remote Mac screens, and AUX/Panasonic ACs (Android IR bridge or optional Mi Home cloud `mijia-login`).
- **Persistent Background Daemon + Stable Local Code Signing**: `scripts/ensure-local-signing-cert.sh` preserves a stable 10-year local certificate (`VibeRemote Local Signing`) to reduce repeated macOS Bluetooth & Accessibility prompts across rebuilds, and `scripts/install-launchagent.sh` registers a `LaunchAgent` for auto-start on login.
- **Smart Auto Mode (`auto` by default) & Optional Home Voice Bridge**: Launches in `auto` mode by default—dictating coding drafts when an allowlisted coding input is focused and Accessibility is granted, while seamlessly falling back to any compatible owner-only Unix socket (`VIBE_REMOTE_HOME_VOICE_SOCK`) with configurable wake-word prefixes (`VIBE_REMOTE_WAKE_PREFIXES`) in non-coding windows or whenever coding input is not ready. Remote voice commands also execute transparently even when far-field listening is paused (automatically restoring the prior pause state afterward).

---

## 核心特性（简体中文）

- **蓝牙直连语音流，不动系统音频设备**：通过 CoreBluetooth 直连 G9N9N 的 ATVV 服务并解码 16 kHz IMA-ADPCM，由本地 `worker/asr_worker.py` 离线转写，不安装虚拟声卡，不影响 Mac 原有麦克风与扬声器。
- **支持主流桌面 AI 编码工具链与全终端直接审批**：一键接入 Claude Code (`PermissionRequest`)、Codex CLI / ChatGPT Desktop (`PermissionRequest`)、Antigravity (`PreToolUse`，含 `call_mcp_tool`)、Cursor (`beforeShellExecution` / `beforeMCPExecution`)，无论运行在 Ghostty、Terminal、iTerm2、Warp、WezTerm、Kitty、Orca 还是 IDE 内置终端，均可直接用遥控器完成审批（默认超时 45–50s，浮窗右上角实时倒计时）。
- **风险分级与防误触审批手势**（保留原生 HID 独占与「新请求出现后重新按下」防重入校验）：
  - **`LOW`（绿色，只读查询/只读 git 命令）**：短按 `OK` 单次批准（长按 ≥ 0.8s 后松开亦可）；
  - **`ELEVATED`（橙色，文件编辑/测试构建命令/MCP 工具）**：长按 `OK ≥ 0.8s` 看到绿色确认条后松开批准；
  - **`HIGH RISK` / `UNKNOWN`（红色，变更命令/敏感路径/未知工具）**：默认支持长按 `OK ≥ 0.8s` 看到绿色确认条后松开批准（短按不误放行）；也可在菜单栏关闭「遥控直接批准全部终端请求」或设置 `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` 回退为仅键盘确认；
  - **拒绝**：任意风险等级短按 `Back` 立即拒绝。
- **16 款白名单终端与编码应用 + 随时长按 `OK` 批准**：支持 Ghostty、Terminal、iTerm2、Warp、WezTerm、Kitty、Cursor、Antigravity、Claude、ChatGPT / Codex、Gemini、Orca、Claudepot、VS Code、Zed、Xcode；空闲态随时长按 `OK ≥ 0.8s` 可直接向当前白名单终端/IDE 发送确认回车（通过 `.cghidEventTap` 兼容 Electron / Orca 等宿主，且在终端标题动态刷新时不中断长按计时）；长按 `Back ≥ 0.8s` 发送 `Ctrl+C`。
- **专注防误触与默认智能联动（`auto`）**：默认启动即处于 `💻+🏠 智能联动` 模式——编码输入框就绪时听写草稿（不自动回车），未授辅助功能或非编码窗口自动转入家庭语音通道，即使远场麦克风处于暂停状态也能通过遥控器透明执行并在完成后恢复原暂停状态。空态短按 `OK` 不发盲目回车；密码/安全输入框（Secure Input）自动静默拦截；切窗或切 Tab 立即作废未完成手势与草稿。
- **可选四分组全屋设备控制（长按 `Input` / 语音直控）**：支持通过 `worker/home_devices.py` 与 `~/.local/share/vibe-remote/devices.json` 控制智能电视（Wi-Fi ADB / 可选 `android/home-remote-ir/` USB 红外桥）、本机 BetterDisplay 副屏/主屏与远程 SSH Mac 屏幕，以及奥克斯/松下空调（Android 红外或可选 `home_devices.py mijia-login` 米家云端绑定）。
- **稳定签名 + 开机自启**：自动复用或生成本地 10 年代码签名证书 `VibeRemote Local Signing`，以减少重建时重复申请蓝牙和辅助功能权限；支持 `LaunchAgent` 登录自启、崩溃拉起与单实例唤醒右上角浮层。
- **区分已记录的 G9N9N 固件类型**：通过能力探针 `vibe-remote-probe` 自动区分原生 `IOHID` 批次与需要按需 `.mobileconfig` 日志恢复的短包批次。

---

## 环境要求 / Requirements

- **Mac**: Apple Silicon macOS 14.0+，Xcode Command Line Tools（Swift 6.0+）
- **遥控器**: Google TV / Chromecast Voice Remote (**G9N9N**，VID `0x18D1` / PID `0x9450`)
- **语音识别（可选）**: Python 3.10+ 与本地离线 MLX Qwen3-ASR 0.6B 环境（ASR 不是导航或审批的前置条件；没有 ASR 时不验证听写，导航和审批仍各自受硬件验收级别、权限和会话状态限制）

---

## 快速开始 / Quick Start

### 1. 无硬件单元测试 / Unit tests without hardware

在 Apple Silicon Mac 上从仓库根目录运行。使用没有配置本地模型的 Python 3 环境即可运行不依赖模型的用例：

```bash
swift test
python3 -m unittest discover -s Tests/PythonTests -v
```

Swift 测试覆盖音频解码、按键解析和权限策略；Python 测试使用本地临时文件和替身配置验证缺模型降级及审批边界。没有本地模型时，真实转写测试会跳过。单测不代表实机、语音模型或签名通过，也不会启动应用或安装宿主 Hook。

[Phase 1 完整验收](scripts/acceptance.sh)（`./scripts/acceptance.sh --phase1`）与上面的单测不同。它会读取 [WAV 基准清单](Tests/Fixtures/asr/manifest.json)，运行真实转写、打包、签名验证和应用冒烟检查。清单引用本机路径，不随仓库提供语音样本。运行前应在隔离副本里确认清单仅指向自己有权使用的测试样本，且不会写入原始资料。真实转写需要兼容的 Apple Silicon Python 环境、`mlx`、`mlx-audio`、NumPy、SciPy、WebRTC VAD 和 OpenCC，以及包含 `config.json` 与 `model.safetensors` 的本地 Qwen3-ASR 目录。不同版本的兼容性没有在仓库锁定。

[打包脚本](scripts/package-app.sh) 不是只读检查。它会复用或创建签名身份，将应用装到 `~/Applications/VibeRemote.app`，并写入 `dist/vibe-remote-probe`。如果不准备改动本机应用或钥匙串，请停在单测层。

### 2. 配对遥控器并运行硬件能力验收（Phase 2）

1. 同时长按遥控器 **返回（Back）+ 主页（Home）** 直到指示灯快闪，在 **系统设置 → 蓝牙** 完成与 **Chromecast Remote (G9N9N)** 的配对。
2. 运行硬件与语音验收脚本（按提示依次按 14 颗按键各 3 次，并按住 `Mic` 说话 ≥ 5 秒）：

```bash
./scripts/run-phase2.sh
```

探针需要系统蓝牙权限。若报告提示无法观察系统按键穿透，请先检查探针的「输入监控」或「辅助功能」授权，再验收，不要把缺少观测数据当作通过。`run-phase2.sh` 会录制测试音频、调用本地 ASR，并在验证后写入本机资格报告。只有按键响应或只有语音转写都不等于完整验收。

使用短包固件时，如果原生通道未覆盖全部 14 个按键，请参考 [短包诊断与日志通道](docs/TECH.md)，不要用原生批次的结果代替。日志描述文件会更改系统蓝牙日志设置，不是单测所需。探针的 `btle-log` 验收仍需按键和语音样本，生成的报告须交给 [验收脚本的 `--qualification` 路径](scripts/acceptance.sh) 校验和保存。日志通道不能批准 Layer A。即使日志验收通过，交互按键也需在应用菜单中另行启用，该选项不会跨应用重启保留。

验收报告保存后，已在运行的应用需要在菜单栏选择「重新读取验收报告」，或在下次启动时重新读取。用菜单显示的验收级别确认是否生效。首次启动是 `auto`；当白名单编码输入未就绪时，只有已配置且可用的家庭语音服务才是回退路径。

### 3. 安装开机自启后台服务与 AI 审批 Hook

```bash
./scripts/install-launchagent.sh
/usr/bin/python3 ./scripts/install-ai-hooks.py
/usr/bin/python3 ./integrations/claude-hook.py --status
```

- 上述命令会分别修改用户级后台服务和支持的客户端 Hook 配置，不用于单测。更新打包产物、用户授权或配置后，分别检查应用、探针和客户端，不把其中一项当作其余项已通过。
- 如果要用编码草稿、滚动或导航，确认运行中的 **应用** 获得辅助功能权限，且蓝牙权限已授予对应进程。自定义 ASR 路径必须对应用进程可见，终端里临时设置的变量不会由默认 LaunchAgent 自动写入。
- 卸载与清理：

```bash
./scripts/uninstall-launchagent.sh --with-hooks
rm -rf ~/Applications/VibeRemote.app ~/.cache/vibe-remote
```

---

## 审批风险分级与手势速查 / Approval Risk Tiers & Gestures

| 风险徽标 / Risk Badge | 典型工具或命令 / Typical Tools & Commands | 批准手势 / Approve Gesture | 拒绝 / Deny |
|---|---|---|---|
| `LOW`（绿） | 内置只读工具（`Read` / `Glob` / `Grep`）、`pwd` / `ls` / `which` / `git status` / `git diff` / `git log` | **短按 `OK`**（或长按 ≥ 0.8s 松开） | 短按 **`Back`** |
| `ELEVATED`（橙） | 文件编辑（`Edit` / `Write` / `apply_patch`）、标准测试构建（`swift test` / `pytest` / `npm` / `cargo` / `go`）、MCP 工具 | **长按 `OK ≥ 0.8s`** 见绿条后松开 | 短按 **`Back`** |
| `HIGH RISK` / `UNKNOWN`（红） | 变更/危险 Shell 命令、管道重定向、敏感路径（`.env` / `.ssh` / 密钥等）、未知工具 | **长按 `OK ≥ 0.8s`** 见绿条后松开（严格模式禁批） | 短按 **`Back`** |

---

## 菜单栏常用开关 / Menu Bar Controls

点击顶部菜单栏图标（`🎙` / `🏠` / `🔴` / `🔒`）可即时切换与诊断：

- **辅助功能权限**：授权后解锁 16 款编码窗口的听写插稿与滚动/按键控制。
- **锁定 / 解锁遥控器**：长按 `Mute ≥ 0.8s` 可一键锁定防误触；锁定后在此点击解锁。
- **联动模式**：在 `💻+🏠 智能联动（auto）` → `🏠 随时控机（homeVoice）` → `💻 仅编程（codingOnly）` 间切换。
- **语音模式**：在「按住说话」与「点按免提」间切换。
- **拦截 Antigravity / Cursor 工具前审批（PreToolUse）**：控制是否将 `PreToolUse` 钩子接入遥控器审批。
- **遥控直接批准全部终端请求（高危长按 OK）**：控制是否允许长按 `OK` 批准 `HIGH RISK` / `UNKNOWN` 请求。

---

## 按键映射一览 / Remote Button Map

| 按键 / Button | 短按 / Short Press | 长按 / Long Press |
|---|---|---|
| **Mic** | 按住说话，松开插入草稿（或免提点按） | 最长 310s（兼容批次 60s）安全停麦 |
| **OK** | 批准 `LOW` 审批 / HUD 确认 / 草稿后发回车 / 家庭模式暂停继续 | ≥ 0.8s 见绿色确认条后松开，批准全部审批或直接向当前白名单终端发确认回车 |
| **Back** | 拒绝审批 / 取消录音 / 关闭浮层 / `Esc` / 家庭模式退回智能联动 | ≥ 0.8s 在任意白名单终端内发 `Ctrl+C` |
| **Up / Down** | 页面滚动（HUD/TUI 下为方向键，家庭模式调音量） | 连续滚动（编码滚动模式） |
| **Left / Right** | 设备面板切分组 / HUD 左右切换 / 家庭模式切歌 | — |
| **Home** | 打开白名单应用切换浮层 | — |
| **YouTube** | 打开预设编程短语草稿菜单 | — |
| **Netflix** | 切换临时 `TUI 方向键` 模式（15s 自动退出） | ≥ 0.55s 打开按键速查卡片 |
| **Input** | 切换 `智能联动（默认）` / `随时控机` 模式 | ≥ 0.8s 打开四分组设备与快捷指令面板（`📺 电视 / 🖥 屏幕 / ❄️ 空调 / 🏠 快捷`） |
| **Vol+ / Vol- / Mute / Power** | 家庭语音 Socket 调音量 / 智能打断播控 / 远场开关 | 长按 `Mute ≥ 0.8s` 一键锁定遥控器 |

---

## 环境变量配置 / Environment Variables

| 变量名 | 用途 | 默认值 |
|---|---|---|
| `VIBE_REMOTE_BUNDLE_ID` | 自定义 macOS App Bundle ID | `com.viberemote.app` |
| `VIBE_REMOTE_LABEL` | 自定义 LaunchAgent Label | `com.viberemote.app` |
| `VIBE_REMOTE_ASR_PYTHON` | 本地离线 ASR Python 解释器路径 | `~/.local/share/vibe-remote-asr/venv/bin/python` |
| `VIBE_REMOTE_ASR_MODEL_DIR` | 本地 Qwen3-ASR 模型目录 | `~/.local/share/vibe-remote-asr/qwen-0.6b` |
| `VIBE_REMOTE_ASR_SCRIPT` | 自定义 `asr_worker.py` 脚本路径 | 自动探测 App Bundle / 当前目录 |
| `VIBE_REMOTE_HOME_VOICE_SOCK` | 可选家庭语音助理 Unix Socket 路径 | `~/.local/share/home-voice/run/assistant.sock` |
| `VIBE_REMOTE_WAKE_PREFIXES` | 逗号分隔的语音直达唤醒前缀 | `家庭语音助手,家庭助手,语音助手,hey assistant,assistant` |
| `VIBE_REMOTE_IPC_SOCKET` | AI 审批 Hook 通信 Socket 路径 | `~/.cache/vibe-remote/ipc.sock` |
| `VIBE_REMOTE_HOOK_TIMEOUT` | 自定义审批 Hook 等待秒数 | `45`（PreToolUse）/ `50`（PermissionRequest） |
| `VIBE_REMOTE_STRICT_KEYBOARD_ONLY` | 设为 `1` 时禁止遥控批准高危/未知请求（强制回键盘） | 未设置（默认允许长按 `OK` 批准） |
| `VIBE_REMOTE_DISABLE_PRETOOL` | 设为 `1` 时跳过 `PreToolUse` 远程审批拦截 | 未设置 |

---

## 更多技术细节 / Documentation

完整协议分析、状态机与安全设计见 [docs/TECH.md](docs/TECH.md)。Swift 入口和最低版本见 [Package.swift](Package.swift)，两套测试在 [Swift 核心测试](Tests/VibeRemoteCoreTests/) 和 [Python 测试](Tests/PythonTests/)。仓库采用 [MIT 许可证](LICENSE)。
