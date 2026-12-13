# VibeRemote

Turn an inexpensive **Google TV / Chromecast Voice Remote (G9N9N, VID `0x18D1` / PID `0x9450`)** into a **macOS hands-free AI coding controller, phone & Mac fleet remote, tool-approval remote, and voice-command bridge**.

用一根成本极低的 **Google TV / Chromecast 语音遥控器（G9N9N）**，在苹果芯片 Mac 上**单手操控多台手机（Android ADB / iPhone 镜像）、本机与远程 Mac、智能电视/空调**，同时支持语音输入写代码与远程审批 AI 工具调用。

---

## English Overview

- **Direct BLE ATVV Audio + Unlimited Hold-to-Talk + Offline Local ASR & Smart Dictation Polish**: Connects to the remote's Android TV Voice (ATVV) GATT service over CoreBluetooth, decodes 16 kHz IMA-ADPCM audio in-process, and sends audio directly to a local offline MLX Qwen3-ASR Python worker (`worker/asr_worker.py`) — **no virtual audio drivers (no BlackHole) and no changes to your system microphone/speaker defaults**.
  - **No 60-Second Cutoff**: Enables periodic ATVV v1.0 `MIC_EXTEND` (`0x0E`) keepalive plus automatic seamless stream reopen on hardware `AUDIO_STOP reason=8` while the Mic button remains held, removes downstream 310s caps, chunks long recordings at silence boundaries (35s windows), transfers long audio (>30s) via private `0600` temp WAV files with duration-scaled timeouts, and starts recognition as soon as you release `Mic`.
  - **Cleaner Dictation & Accurate Technical Terms (`worker/text_postprocess.py` + optional Codex Terra Polish)**: Runs zero-latency offline filler/stutter cleanup and technical terminology normalization (preserving literal commands, URLs, backtick code, and file paths verbatim) with a hot-reloaded user glossary (`~/.local/share/vibe-remote/glossary.json`, see [docs/glossary.example.json](docs/glossary.example.json)); for longer dictations (≥16 chars), optional Menu Bar toggle `✨ 听写智能润色` refines phrasing and self-corrections via read-only lean Codex Terra with strict non-answering/literal-preservation guardrails and automatic fail-open fallback.
- **Two-Layer AI Coding Approval & Safe Control**:
  - **Layer A (Frictionless by Default + Any-App Approval / Option Select / Voice Decision)**: `scripts/install-ai-hooks.py` installs `integrations/claude-hook.py` across **Claude Code**, **Codex CLI / ChatGPT Desktop**, **Antigravity (`agy`)**, **Cursor**, and sessions running inside **Orca** or any macOS terminal via an owner-only Unix domain socket (`~/.cache/vibe-remote/ipc.sock`, 45–50s default timeout / up to 90s TTL). Designed for home single-operator convenience: single-tap `OK` approves, `Back` denies, `↑↓←→` hands off to select other terminal options manually, and holding `Mic` records a voice decision (`"批准"`, `"拒绝"`, `"交回终端选选项"`, or `"回复：..."` / `"告诉它：..."` guidance returned to the AI hook; once manually in terminal option mode, `"选第N个"`, `"上一个"`, `"下一个"`, `"批准"`, `"拒绝"` sends direct keys). Separately from Layer A approval overlays, in **any** non-secure foreground app with Accessibility permission and an allowed Layer B input source, holding `OK >= 0.8s` activates a verifiable focused/default button or otherwise sends `Return` (not gated by Safety Mode), and `←/→` or `Netflix` enters option-navigation mode. Need stricter Layer A approval gates? Enable **Optional Safety Mode** (`VIBE_REMOTE_STRICT_SAFETY=1`, `VIBE_REMOTE_ENABLE_LOCK_GESTURE=1`, `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1`, or Menu Bar toggle).
  - **Layer B (Universal Editable-Cursor Voice Dictation + 16 Coding Windows)**: Automatically enables `AXManualAccessibility` for Electron/Chromium/Orca apps to resolve terminal/input focus, allows voice dictation directly at the cursor in any editable text field across macOS (surviving window title updates), and supports voice-directed cross-app input (e.g., `"去备忘录输入..."`, `"去 Chrome 地址栏输入..."`). Safe defaults remain enforced: voice transcripts paste without blind Return, and empty-state `OK` does not trigger blind Return.
- **Unified Phone & Mac Fleet Remote (`worker/device_fleet.py` + `docs/devices.example.json`)**: Switch active remote targets via Menu Bar (`🎯 遥控目标`), `long-press Input` (`📱 手机` / `💻 电脑` tabs), or voice (`"控制主力手机"` / `"控制 iPhone"` / `"切回本机电脑"` — long-press `Back ≥ 0.8s` anytime to return to local Mac).
  - **Android Phones (`android_adb`)**: USB or Wi-Fi ADB with strict `ro.product.model` verification, swipe/D-pad dual navigation (`Netflix` toggles), app launching by alias/package, battery, screenshot, and ASCII text input.
  - **iPhone (`iphone_mirroring`)**: Native macOS `iPhone Mirroring` (`com.apple.ScreenContinuity`) gestures/shortcuts (`⌘1` Home, `⌘2` App Switcher, `⌘3` Spotlight, `Esc` Back, scroll/swipe, app launch via Spotlight + clipboard paste) and macOS `Shortcuts`.
  - **Local & Remote Macs (`local` / `ssh`)**: Volume & mute (auto-falling back to BetterDisplay when HDMI/external audio returns `missing value`), media playback, window placement, display sleep/wake/brightness, `BatchMode=yes` SSH with `ControlMaster`, and safe `pbcopy`/base64 text input.
- **Universal Voice-First Home Control (`Mic` from anywhere + `Power` quick toggle + `long-press Input`)**: Control ANY configured phone, computer, or home appliance hands-free by voice or single button clicks—backed by `worker/home_devices.py` and `~/.local/share/vibe-remote/devices.json` (see [docs/devices.example.json](docs/devices.example.json)):
  - **`Power` button & direct HVAC voice**: On the local Mac target (with device control enabled), short-pressing `Power` dispatches `power:toggle` for the configured `power_target` (or the default AC when unset); when controlling an external device target (phone or remote Mac), short-pressing `Power` sends the power command to that active target; in Ask / Control mode, hold `Mic` (standalone without needing an external Home Voice daemon) and speak natural commands like `制冷 26 度` / `高风` / `打开扫风` / `调风向` / `打开电视` / `关主屏`, or compound multi-device commands like `关闭主屏、副屏和远程 Mac`.
  - **Plug-in Multi-Backend Registry (`custom_devices` & `air_conditioners`)**: Supports Wi-Fi ADB (`adb_tv`), USB Android `ConsumerIrManager` (`android/home-remote-ir/`, `raw_ir`), Android Mi Remote UI automation (`android_miremote` via `com.duokan.phone.remotecontroller` for TVs & ACs calibrated in the phone app), BetterDisplay monitors (`display_ddc`), BatchMode SSH remote Macs (`ssh_mac`), **Zero-Phone Multi-Room IR** via local LAN `broadlink` hubs (BroadLink RM4 Mini / `pip3 install broadlink`) or `mijia` cloud (`mijia-login`), and arbitrary HTTP webhooks / Home Assistant (`http_webhook`).
- **Persistent Background Daemon + Stable Local Code Signing**: `scripts/ensure-local-signing-cert.sh` preserves a stable 10-year local certificate (`VibeRemote Local Signing`) to reduce repeated macOS Bluetooth & Accessibility prompts across rebuilds, and `scripts/install-launchagent.sh` registers a `LaunchAgent` for auto-start on login.
- **Two explicit voice modes**: Tap `Input` to switch between **Dictation Only** (outside approval overlays and option-navigation mode, hold `Mic` and release to insert without sending; inside an approval overlay or active option-navigation mode, spoken commands still act as approval/option controls) and **Ask / Control** (hold `Mic`, then release to run the request). Dictation does not turn into a command when focus is lost. Ask / Control uses local device rules first, then the configured local Codex CLI. The optional Home Voice socket remains supported via explicit `VIBE_REMOTE_AI_BACKEND=homevoice`. A request never reopens a paused far-field microphone; resume it manually if needed. On a qualified remote, tap `Mute` to stop an active local voice recording, transcription, Codex run, or spoken reply (if a request has already been handed off to the external Home Voice daemon, tapping `Mute` discards the local reply but cannot abort execution already accepted by that daemon). The menu bar also has Stop Current Voice. Physical `Vol+` / `Vol-` and idle `Mute` are independent of the voice mode and send macOS system media keys on local Mac (automatically falling back to BetterDisplay when the active HDMI/external output has no settable system volume, uniquely matches a configured local `volume_display` or `volume_output_aliases` in `devices.json`, and its current volume/mute state can be read; unmatched outputs or unreadable states fail cleanly without guessing). `Power` is also independent of the voice mode: on the local Mac target with device control enabled by default, pressing `Power` dispatches `power:toggle` (using configured `power_target`, or the default AC if unset); when controlling an external device target, `Power` sends that external device's power command. In local Mac Ask / Control mode with no overlay open, `OK` plays/pauses, `←/→` switch tracks, and `↑/↓` adjust volume; in Dictation Only mode, short-pressing `OK` only sends `Return` for a staged draft or active option mode (with no approval overlay, holding `OK ≥ 0.8s` activates a verifiable focused/default button or otherwise sends `Return` whenever Accessibility, non-secure focus, and an allowed Layer B source are active — independent of Safety Mode — and long-pressing `Back ≥ 0.8s` sends `Ctrl+C` in allowlisted terminals); when controlling an external device, keys route to that device (iPhone Mirroring rejects volume/mute keys, and long-pressing `Back ≥ 0.8s` returns to local Mac).

---

## 核心特性（简体中文）

- **蓝牙直连无限时长语音 + 离线本地转写与双层精修**：通过 CoreBluetooth 直连 G9N9N 的 ATVV 服务并解码 16 kHz IMA-ADPCM，由本地 `worker/asr_worker.py` 离线转写，不安装虚拟声卡，不影响 Mac 原有麦克风与扬声器。
  - **取消 1 分钟时长限制**：默认开启 ATVV v1.0 `MIC_EXTEND`（每 10 秒续期）与硬件 `AUDIO_STOP reason=8` 超时无缝续录（按住 `Mic` 持续拼接录音，松开后自动识别），移除 310 秒截断，长音频自动按 35 秒静音边界切块并以 `0600` 私有临时 WAV 传输与动态超时兜底。
  - **口语词清洗 + 专业术语纠错 + 可选表达精修**：离线瞬时去除口语停顿词与结巴重复、精准修正中英文专业术语（完整保护命令行、路径、URL 与反引号字面量），支持热加载自定义术语表 `~/.local/share/vibe-remote/glossary.json`（参考 [docs/glossary.example.json](docs/glossary.example.json)）；较长听写（≥16 字）默认走精简只读 Codex Terra 做表达精修与口误消解（带防回答/防改路径护栏与失败自动回退，菜单栏可一键开关，短口令与审批指令零额外延迟）。
- **家中免锁 · 顺滑语音优先体验（可选安全限制模式）**：
- **默认直连本机 Codex CLI 问答/操作 + 任意窗口语音打字**：
  - 默认「只听写」，短按 `Input` 切换到「问答／控机」。非审批浮层且非选项导航状态下，只听写松开后插入文字但不发送，光标失焦不会变成指令（AI 审批浮层或主动开启终端选项导航模式时，口令仍可发键/决策）；问答／控机才运行语音请求。
  - 在「只听写」模式下，聚焦浏览器、备忘录、聊天框等任意可编辑输入框时，**光标所在位置可直接按住 `Mic` 语音听写**。切到「问答／控机」后，也可说出「`去备忘录输入…` / `打开备忘录新建一条输入…` / `去 Chrome 地址栏输入…`」自动打开并填入文字，或用「`输入：…` / `打字：…`」向当前目标输入；说出家电指令直控全屋设备；其他自然语言提问或操作指令默认直连本机已登录配置的 `codex` CLI（`worker/codex_voice.py`，沿用 `~/.codex/config.toml` 与现有登录；确认 `config.toml`（设置了 `$CODEX_HOME` 时读取其中的）使用内置 OpenAI 服务商，或开启精简模式时默认 GPT-6.1 Terra，其余情况（含自定义 `model_provider`）沿用你配置的模型，除非设置 `VIBE_REMOTE_CODEX_MODEL`；关键词示例「为什么 / 怎么 / 总结 / 翻译」走 GPT-6.2 Sol、「排查 / 报错 / 写代码 / 方案」走 GPT-6.2 Astra，超过 120 字走 Astra，整句只是设备操作（打开微信 / 调一下亮度怎么弄 / 播放音乐）时留在 Terra，附带其他任务（打开终端并重构这个模块）时按关键词分级，句首「用 sol，…」可指定；使用默认 ChatGPT 登录时可设 `VIBE_REMOTE_CODEX_LEAN=1` 跳过 config.toml、AGENTS.md、技能、MCP 与插件，启动快约 4 倍），并以 HUD 浮层 + 可选系统语音播报简洁结论。
  - **可选安全限制模式（Safety Mode）**：若在办公/多人环境需要严格防护，可在菜单栏开启「安全限制模式」，或设置 `VIBE_REMOTE_STRICT_SAFETY=1`、`VIBE_REMOTE_ENABLE_LOCK_GESTURE=1`、`VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` 恢复高危长按 ≥0.8s 确认、长按 `Mute` 锁定与高危仅键盘确认。
- **支持主流桌面 AI 编码工具链与任意界面随时批准/选选项/语音决策**：一键接入 Claude Code (`PermissionRequest`)、Codex CLI / ChatGPT Desktop (`PermissionRequest`)、Antigravity (`PreToolUse`，含 `call_mcp_tool`)、Cursor (`beforeShellExecution` / `beforeMCPExecution`)；浮层支持 `OK` 批准、`Back` 拒绝、`↑↓←→` 交还终端手动选择其他选项，或按住 `Mic` 语音决策（支持「批准」「拒绝」「交回终端选选项」，或用「回复：… / 告诉它：…」把自定义指示传回 AI）；自动开启 Orca/Electron `AXManualAccessibility`；与 Layer A 审批浮层分开，无浮层时在已授辅助功能权限、非安全焦点且 Layer B 输入源获准的任意本机前台界面，长按 `OK ≥ 0.8s` 优先激活可验证的焦点/默认按钮，不适用时再发 `Return`（不受安全限制模式关闭）；按 `←/→` 或 `Netflix` 进入选项导航模式；「只听写」模式下在白名单终端长按 `Back ≥ 0.8s` 发送 `Ctrl+C`（外部设备模式下长按 `Back ≥ 0.8s` 退回本机电脑）。
- **通用手机、电脑与全屋设备控制（`worker/device_fleet.py` + `worker/home_devices.py` + [配置模板](docs/devices.example.json)）**：通过菜单栏「🎯 遥控目标」、长按 `Input`（6 分组面板：`📺 电视 / 🖥 屏幕 / ❄️ 空调 / 🏠 快捷 / 📱 手机 / 💻 电脑`）或语音口令（`「控制主力手机 / iPhone / 远程 Mac」`、`「切回本机电脑」`，随时**长按 `Back ≥ 0.8s`** 一键退回本机电脑）实现跨设备接管与一句直控：
  - **Android 手机（`android_adb`）**：支持 USB / Wi-Fi ADB 与严格 `ro.product.model` 型号校验，滑动翻页与方向键双模式切换（`Netflix` 键切换）、中英文应用名启动、电量查询、截屏与电源/音量控制；
  - **iPhone（`iphone_mirroring`）**：基于 macOS 原生 **iPhone 镜像**（`com.apple.ScreenContinuity`）低延迟滚动/左右滑/`⌘1` 主屏幕/`⌘2` 多任务/`⌘3` 搜索打开 App/无痕剪贴板粘贴输入与快捷指令；
  - **本机与远程 Mac（`local` / `ssh`）**：支持系统及 BetterDisplay HDMI 音量/静音回退、媒体播放、屏幕息屏/唤醒/亮度、窗口分屏与 `BatchMode=yes` SSH `ControlMaster` 远程控制；
  - **智能家居**：智能电视（Wi-Fi ADB / Android 红外 / 万能遥控 `android_miremote`）、空调（多型号松下/奥克斯红外、`android_miremote`、`broadlink` RM4 Mini 或可选 `mijia-login` 米家云端）及 `custom_devices` HTTP Webhook。本机目标下短按 `Power` 一键开关 `power_target`（未配置时默认首台空调）；外部设备目标下短按 `Power` 发送当前外部设备的电源命令。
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

如果已安装常驻服务，先停用它，并退出手动启动的 VibeRemote 和其他验机探针，确认旧进程已全部结束：

```bash
launchctl bootout "gui/$(id -u)/${VIBE_REMOTE_LABEL:-com.viberemote.app}"
pgrep -x VibeRemoteApp
```

`pgrep` 应无输出。未安装 LaunchAgent 时跳过 `bootout`。

确认旧进程结束后，从包含 v4 资格报告格式的当前提交运行 [打包脚本](scripts/package-app.sh)（`./scripts/package-app.sh`），同时成对更新 `~/Applications/VibeRemote.app` 和 `dist/vibe-remote-probe`，不要在旧进程运行期间原地替换或混用旧产物。旧日志报告（v3 及更早）须重新验机，原生 HID 报告不受影响。验机时不要操作其他键盘或遥控器。每次使用独立的临时报告，成功后才保存资格报告：

```bash
(
  set -e
  trial_dir="$(mktemp -d)"
  ./dist/vibe-remote-probe qualify --no-output --source btle-log --button-trials 3 --voice-seconds 5 --json "$trial_dir/qualification.json"
  ./scripts/acceptance.sh --app ~/Applications/VibeRemote.app --qualification "$trial_dir/qualification.json"
)
```

结束验机（包括放弃重试）后，若原先使用 LaunchAgent，运行 `./scripts/install-launchagent.sh` 恢复后台服务。恢复服务并启动应用后，点击菜单栏 `🎙` → 勾选「允许日志恢复批次控制交互按键」（该开关每次重启应用后须重新开启），再实按一颗普通实体键（如 `Vol+` 或方向键）确认响应正常。

验收报告保存后，已在运行的应用需要在菜单栏选择「重新读取验收报告」，或在下次启动时重新读取。用菜单显示的验收级别确认是否生效。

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
| `LOW` / 默认审批 | 家庭免锁模式下所有工具请求 | **短按 `OK`** 直接批准（或长按 ≥ 0.8s） | 短按 **`Back`** |
| `ELEVATED`（安全模式） | 开启「安全限制模式」时的编辑/构建/MCP 工具 | **长按 `OK ≥ 0.8s`** 见绿条后松开 | 短按 **`Back`** |
| `HIGH RISK` / `UNKNOWN`（安全模式） | 开启「安全限制模式」时的变更命令或敏感路径 | **长按 `OK ≥ 0.8s`**（或 `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` 禁批） | 短按 **`Back`** |

---

## 菜单栏常用开关 / Menu Bar Controls

点击顶部菜单栏图标（`🎙` / `🏠` / `🔴` / `🔒`）可即时切换与诊断：

- **辅助功能权限**：授权后解锁 16 款编码窗口的听写插稿与滚动/按键控制。
- **锁定 / 解锁遥控器**：长按 `Mute ≥ 0.8s` 可一键锁定防误触；锁定后在此点击解锁。
- **语音模式**：在「只听写」和「问答／控机」之间切换。
- **听写智能润色（删口语/修术语/优化表达）**：开启时对 ≥16 字的听写草稿调用只读精简模式 Codex Terra 精修表达与口误（失败或超时自动回退离线清洗结果）；关闭时仅走零延迟离线清洗与术语纠错。
- **语音模式**：在「按住说话」与「点按免提」间切换。
- **拦截 Antigravity / Cursor 工具前审批（PreToolUse）**：控制是否将 `PreToolUse` 钩子接入遥控器审批。
- **遥控直接批准全部终端请求（高危长按 OK）**：控制是否允许遥控批准 `HIGH RISK` / `UNKNOWN` 请求（家庭免锁默认短按 `OK` 批准，开启「安全限制模式」后需长按 `OK ≥ 0.8s`）。

---

## 按键映射一览 / Remote Button Map

| 按键 / Button | 短按 / Short Press | 长按 / Long Press |
|---|---|---|
| **Mic** | 按住说话，松开自动转写并插入草稿（或免提点按） | 无时长限制（ATVV `MIC_EXTEND` + 硬件超时无缝续录 + 35s 静音切块；自定义术语表 `~/.local/share/vibe-remote/glossary.json`） |
| **OK** | 批准审批（家庭免锁默认短按，安全限制模式仅 `LOW` 短按）/ HUD 确认 / 「只听写」草稿后或选项模式发 `Return` / 「问答／控机」本机播放暂停 / 外部设备确认 | 审批浮层打开且启用安全模式时，长按 `>= 0.8s` 批准 `ELEVATED` 与高危审批；无审批浮层时，在已授辅助功能权限、非安全焦点且 Layer B 获准的本机前景窗口长按 `>= 0.8s` 见绿条松开，优先激活可验证的焦点/默认按钮，否则发 `Return`（通用前台确认不受安全模式禁用） |
| **Back** | 拒绝审批 / 取消录音 / 关闭浮层 / `Esc` / 问答／控机退回只听写 / 设备模式下返回 | ≥ 0.8s 在设备模式下**退回本机电脑**；本机终端内发 `Ctrl+C` |
| **Up / Down** | 页面滚动（HUD/TUI 下为方向键，家庭模式调音量，设备模式下翻页/上下） | 连续滚动（编码滚动模式 / 设备遥控模式） |
| **Left / Right** | 设备面板切分组 / HUD 左右切换 / 家庭模式切歌 / 设备模式左右滑 | — |
| **Home** | 打开白名单应用切换浮层 / 设备模式下回设备主屏幕 | — |
| **YouTube** | 打开预设编程短语草稿菜单 / 设备模式下切多任务视图 | — |
| **Netflix** | 切换临时 `TUI 方向键` 模式（15s 自动退出）/ 设备模式切滑动与方向键或聚焦搜索 | ≥ 0.55s 打开按键速查卡片 |
| **Input** | 切换 「只听写（默认）」／「问答／控机」 模式（设备模式下切回本机） | ≥ 0.8s 打开六分组设备与快捷指令面板（`📺 电视 / 🖥 屏幕 / ❄️ 空调 / 🏠 快捷 / 📱 手机 / 💻 电脑`） |
| **Vol+ / Vol- / Mute / Power** | Mac 系统音量 / 通过按键验机后短按 Mute 停止本机语音任务（也可用菜单栏停止）；本机目标下短按 **`Power`** 派发 `power:toggle`（`power_target` 或默认首台空调），外部设备目标下发送对应设备电源命令 | 当前默认手势表不配置 `Power` 长按阈值；开启安全模式后长按 `Mute ≥ 0.8s` 可锁定 |

---

## 可选安全模式与环境变量 / Optional Safety Mode & Environment Variables

默认开箱即用，无锁屏与长按门槛；如需启用严格确认与锁屏保护，可在菜单栏打开「安全限制模式」，或按需设置以下变量：

| 变量名 | 用途 | 默认值 |
|---|---|---|
| `VIBE_REMOTE_STRICT_SAFETY` | 设为 `1` 时启用可选安全限制模式（中高危审批需长按 `OK ≥ 0.8s`、允许 `Mute` 锁定） | 未设置（默认无锁直批） |
| `VIBE_REMOTE_ENABLE_LOCK_GESTURE` | 设为 `1` 时单独恢复长按 `Mute ≥ 0.8s` 锁定手势 | 未设置（禁用防误锁） |
| `VIBE_REMOTE_STRICT_KEYBOARD_ONLY` | 设为 `1` 时禁止遥控批准高危/未知请求（强制回键盘） | 未设置 |
| `VIBE_REMOTE_BUNDLE_ID` | 自定义 macOS App Bundle ID | `com.viberemote.app` |
| `VIBE_REMOTE_LABEL` | 自定义 LaunchAgent Label | `com.viberemote.app` |
| `VIBE_REMOTE_ASR_PYTHON` | 本地离线 ASR Python 解释器路径 | `~/.local/share/vibe-remote-asr/venv/bin/python` |
| `VIBE_REMOTE_ASR_MODEL_DIR` | 本地 Qwen3-ASR 模型目录 | `~/.local/share/vibe-remote-asr/qwen-0.6b` |
| `VIBE_REMOTE_ASR_SCRIPT` | 自定义 `asr_worker.py` 脚本路径 | 自动探测 App Bundle / 当前目录 |
| `VIBE_REMOTE_AI_BACKEND` | AI 语音后端路由（设为 `homevoice` 可回退外部语音守护进程） | 自动优先直连本机 `codex` CLI |
| `VIBE_REMOTE_CODEX_BIN` | 自定义 `codex` 可执行文件路径 | 自动探测 `~/.local/bin/codex` / Homebrew |
| `VIBE_REMOTE_CODEX_MODEL` | 固定语音问答使用的 Codex 模型（覆盖分级） | 未设置（确认内置服务商或精简模式时默认 Terra，按关键词、长度和句首口令切 Sol / Astra；其余沿用配置模型） |
| `VIBE_REMOTE_CODEX_SANDBOX` | 语音调用 `codex exec` 沙箱权限 | `workspace-write` |
| `VIBE_REMOTE_CODEX_WORKDIR` | `codex exec` 默认工作目录 | 当前用户主目录 `~` |
| `VIBE_REMOTE_CODEX_EFFORT` | 覆盖语音调用推理强度（`low` / `medium` / `high`） | Terra/Sol `low`，Astra `medium` |
| `VIBE_REMOTE_CODEX_WEB_SEARCH` | 覆盖语音调用的联网搜索（`live` / `cached` / `disabled`，不区分大小写；空值和无法识别的值按 `disabled`），与模型分级无关 | 未设置时沿用 `config.toml`（精简模式下为 `disabled`） |
| `VIBE_REMOTE_CODEX_LEAN` | 设为 `1` 时跳过 `config.toml`（含模型服务商、MCP、hooks）、AGENTS.md、技能与插件以加快启动；仅适合默认 ChatGPT 登录，需较新的 Codex CLI | 关闭 |
| `VIBE_REMOTE_CODEX_TTS` | 设为 `0` 时关闭 Codex 回复的 `/usr/bin/say` 语音播报 | 开启 |
| `VIBE_REMOTE_HOME_VOICE_SOCK` | 可选家庭语音助理 Unix Socket 路径 | `~/.local/share/home-voice/run/assistant.sock` |
| `VIBE_REMOTE_WAKE_PREFIXES` | 逗号分隔的语音直达唤醒前缀 | `问codex,让codex,codex,问ai,让ai,家庭语音助手,家庭助手,语音助手,hey assistant,assistant` |
| `VIBE_REMOTE_IPC_SOCKET` | AI 审批 Hook 通信 Socket 路径 | `~/.cache/vibe-remote/ipc.sock` |
| `VIBE_REMOTE_HOOK_TIMEOUT` | 自定义审批 Hook 等待秒数 | `45`（PreToolUse）/ `50`（PermissionRequest） |
| `VIBE_REMOTE_DISABLE_PRETOOL` | 设为 `1` 时跳过 `PreToolUse` 远程审批拦截 | 未设置 |

---

## 更多技术细节 / Documentation

完整协议分析、状态机与安全设计见 [docs/TECH.md](docs/TECH.md)。Swift 入口和最低版本见 [Package.swift](Package.swift)，两套测试在 [Swift 核心测试](Tests/VibeRemoteCoreTests/) 和 [Python 测试](Tests/PythonTests/)。仓库采用 [MIT 许可证](LICENSE)。
