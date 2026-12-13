# VibeRemote 技术方案与安全边界

## 1. 目标与架构总览

将 **Google Chromecast Voice Remote（型号 G9N9N，VID `0x18D1` / PID `0x9450`）** 改造为 Apple Silicon macOS（macOS 14+）上的 **Vibe Coding 语音与审批控制器**。

- **纯原生 Swift 菜单栏控制面（`VibeRemoteApp`）+ 本地常驻 MLX ASR Worker（`worker/asr_worker.py`）**：
  - 通过 CoreBluetooth 直连 G9N9N 的 ATVV（Android TV Voice）GATT 服务，开启 `MIC_EXTEND`（`0x0E`）每 10 秒续期并在硬件超时 `AUDIO_STOP reason=8` 时无缝重开续录，解码 IMA-ADPCM 16kHz 单声道音频，短音频经私有 `stdin/stdout` JSONL 管道、长音频（>30s）经私有 `0600` 临时 WAV 传入本地离线 Qwen3-ASR 0.6B（35 秒静音边界切块、无时长上限，默认路径 `~/.local/share/vibe-remote-asr/qwen-0.6b`，可用环境变量覆盖），再经 `worker/text_postprocess.py` 离线去口语词与术语纠错（支持 `~/.local/share/vibe-remote/glossary.json` 热加载）及可选只读 Codex Terra 表达精修。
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
4. 日志恢复通道禁止直接授予 Layer A 结构化审批；仅在新探针通过 14 键验收且显式开启 opt-in 后允许驱动 Layer B。日志验机先暂停会自动拉起应用的 LaunchAgent（对安装脚本中使用的服务标签运行 `launchctl bootout`），并退出 VibeRemote，验机结束后再启动。新探针全程持有与原生独占共用的锁，并检查旧版进程未运行。日志模式要求整个试验（含结束缓冲）有连续的系统键观察，期间出现任何系统键事件均拒绝补发。旧日志报告、系统或遥控器固件变更均须重新验机；未读到实时固件不补发，已有原生 HID 验机不受影响。

## 3. 双层批准/发送与 15 键人体工学布局

### Layer A — 全终端多 AI 客户端结构化审批（Unix Socket `~/.cache/vibe-remote/ipc.sock`）
- 目录 `0700`，Socket `0600`，校验对端 `UID == getuid()`；IPC 默认超时 45s、上限 90s（`claude`/`codex` Hook 默认 50s，`agy`/`cursor` 默认 45s），HUD 审批卡片右上角实时显示剩余秒数倒计时（≤ 5s 变红）。
- `integrations/claude-hook.py` 接入 Claude Code / Codex CLI / ChatGPT / Antigravity（含 `call_mcp_tool`） / Cursor / Orca 及各类 macOS 终端内运行的会话，按 4 级风险分类并要求原生 HID 独占 + **新请求展示后重新按下 `OK`/`Back`** 绑定校验：
  - `low`（内置只读工具与只读 Shell/Git 命令）：短按 `OK` 批准（长按 ≥ 0.8s 松开亦可）；`Back` 拒绝。
  - `elevated`（文件编辑、常规构建测试命令、非敏感路径 MCP 工具）：家庭免锁默认短按 `OK` 批准；开启「安全限制模式」后需长按 `OK ≥ 0.8s` 看到绿色确认条后松开批准。
  - `destructive` / `unknown`（危险命令、管道/元字符、敏感路径 `.env`/`.ssh`/密钥等、未识别工具）：默认在开启「遥控直接批准全部终端请求」时允许批准（家庭免锁默认短按 `OK`，开启「安全限制模式」后需长按 `OK ≥ 0.8s` 见绿条松开）；关闭菜单开关或设置 `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` 时立即回退为仅键盘确认（`PreToolUse` 通道下 0ms 瞬时放行给原生界面）。
- 永不返回永久通配放行；超时、锁定、Secure Input 或断连直接交还原生弹窗。

### Layer B — 16 款交互式终端/编码窗口控制与显式语音模式
支持 16 款白名单终端与编码应用（Ghostty、Terminal、iTerm2、Warp、WezTerm、Kitty、Cursor、Antigravity、Claude、ChatGPT / Codex、Gemini、Orca、Claudepot、VS Code、Zed、Xcode）及可选本地家庭语音 Socket / 设备桥接（默认「只听写」，非审批浮层且非选项导航状态下，可编辑焦点就绪时只插入文字、不自动发送，焦点不可用时不执行指令；审批浮层或选项导航模式下口令仍可发键/决策；短按 Input 才切换到「问答／控机」）。按键注入与剪贴板粘贴统一采用 `.cghidEventTap`（按前校验前台 `bundleID`、`pid` 与 Secure Input），确保 Electron/Orca 等终端宿主稳定接收，并支持在辅助功能授权变化时自动检测刷新状态。

| 按键 | 短按 / 默认 | 长按 / 说明 |
|---|---|---|
| **Mic** | 非审批浮层、非选项导航状态下按住说话，松开自动转写并插入草稿（不自动发送）；审批浮层或选项导航模式下口令可发键/决策 | 无时长限制（ATVV `MIC_EXTEND` + `reason=8` 无缝续录 + 35s 静音切块）；离线口语词/术语清洗（保护字面量路径与命令）+ 菜单栏可选 Codex Terra 智能润色（润色稿锁定 `allowCommandRouting=false` 防误触发指令） |
| **Up / Down** | 滚动视图（终端应用发 `Shift+PageUp`/`Shift+PageDown` 防误入备用屏历史；可连发） | HUD 打开或进入 TUI 模式时改为上下方向键（不连发） |
| **Left / Right** | 设备面板切分组 / HUD 内部切换 / 家庭语音模式下切歌 | 不向未打开浮层的前台编码窗口泄漏 |
| **OK** | 浮层/审批确认（家庭免锁默认短按即批准，安全限制模式下 `elevated`/`high-risk` 需长按 `>=0.8s`）；「只听写」草稿后或 TUI 选项模式下发单次 `Return`；本机「问答／控机」无浮层时播放／暂停；外部设备目标下发设备确认 | 审批浮层内：安全限制模式下 `elevated`/`high-risk` 需长按 `>=0.8s` 见绿条松开批准。无审批浮层时：在已授辅助功能权限、非安全焦点且 Layer B 获准的本机窗口内长按 `>=0.8s` 见绿条松开，优先激活可验证的焦点/默认按钮，否则发送 `Return`（该通用前台确认不随安全限制模式关闭；只听写空闲态短按拦截防误触） |
| **Back** | 拒绝审批 / 取消录音 / 关闭 HUD / 退出 TUI / 本机「问答／控机」退回「只听写」；否则发 `Esc` | 仅「只听写」模式下在白名单终端内长按 `>=0.8s` 发 `Ctrl+C`；外部设备目标下长按退回本机 Mac |
| **Home** | 打开运行中编码应用切换浮层（外部设备目标下发设备主页） | — |
| **YouTube** | 打开预设草稿菜单（`继续` / `跑测试并验证` 等，仅插入草稿） | — |
| **Netflix** | 切换临时 `↑↓ TUI · OK ↵` 模式（OK/Back/15s 空闲/切窗自动退出） | 长按显示快捷键速查浮窗 |
| **Input** | 切换「✍️ 只听写」与「🗣 问答／控机」 | 长按 `>=0.8s` 打开设备与快捷指令面板 |
| **Vol+ / Vol-** | 本机发送 macOS 系统音量键（当前音频输出不可写、唯一精确匹配本机 `volume_display`/别名且可读当前音量时走 BetterDisplay；未匹配或读取失败时报错不猜测写入）；外部设备目标下调节设备音量（iPhone 镜像拒绝音量键） | 原生 IOHID 独占拦截，不泄漏重复系统按键 |
| **Mute** | 语音活跃时停止本机语音录音/转写/Codex 执行（按下即记录停止意图，不误切静音；已交由外部 Home Voice 守护进程接手的请求仅丢弃本机回复）；空闲时本机切换 macOS 系统静音（当前音频输出不可写、唯一精确匹配本机 `volume_display`/别名且可读当前静音态时走 BetterDisplay）；外部设备目标下静音（iPhone 镜像拒绝静音键） | 安全模式下长按 `>=0.8s` 一键锁定/暂停遥控器（`🔒 已锁定`） |
| **Power** | 本机短按派发 `power:toggle`（使用已配置的 `power_target`，未指定时默认选择首台空调）；外部设备目标下发设备电源 | 当前默认手势表不配置 `Power` 长按阈值 |

- **安全模式对比（默认家庭顺滑模式 vs 可选安全限制模式 `VIBE_REMOTE_STRICT_SAFETY=1`）**：
  - 默认家庭单人使用时：禁用长按 `Mute` 锁屏，短按 `OK` 即批准各风险审批（仍要求请求出现后重新按下 `OK` 的 Layer A 绑定校验），`Power` 短按派发 `power:toggle`（使用已配置的 `power_target`，未指定时默认首台空调；当前默认手势表不配置 `Power` 长按阈值），语音可独立直控电视/屏幕/空调/`custom_devices`。
  - 开启菜单「安全限制模式」或设置 `VIBE_REMOTE_STRICT_SAFETY=1` 后：`ELEVATED`/`HIGH RISK` 需长按 `OK ≥ 0.8s` 确认，允许长按 `Mute ≥ 0.8s` 锁屏，配合 `VIBE_REMOTE_STRICT_KEYBOARD_ONLY=1` 可禁止高危遥控审批。

### 通用手机、电脑与全屋设备多后端控制（`worker/device_fleet.py` + `worker/home_devices.py`）
- **配置与状态隔离**：默认配置文件 `~/.local/share/vibe-remote/devices.json`（参考 [devices.example.json](devices.example.json)）与状态文件 `device-state.json`、`captures/` 目录均以 `0600`/`0700` 权限创建，并在读写前校验非软链接、属主 `UID` 与权限掩码（状态落盘加 `fcntl.flock` 与独立临时文件）；所有子进程调用使用固定 `argv` 列表（禁止 `shell=True`），Release 构建仅加载 Bundle 内置 Worker，SSH 主机/别名、`android` 包名、`open -a` 应用名、快捷指令名与 Webhook URL 均经过严格正则/Scheme 校验。
- **跨设备调度与安全护栏**：
  - `AndroidPhoneBackend`：USB 优先、Wi-Fi 回退探测（要求非空 `model` 并强制校验 `getprop ro.product.model` 一致才下发指令，常规 `status` 不回显原始 `serial`）；支持 `swipe` 与 `dpad` 模式持久化切换；ADB 文本输入拒绝控制字符并通过 stdin 管道经 `IFS= read -r` 传入 `input text`（不在宿主机进程参数暴露文本）。
  - `MacComputerBackend`：显式拒绝未知 `backend`，支持本机与 `BatchMode=yes` SSH（带 `HostKeyAlias` 与 `~/.cache/vr/s-%C` 复用套接字）；当 `osascript` 对 HDMI 外接音频返回 `missing value` 时自动回退 BetterDisplay CLI 音量与静音控制；本机粘贴通过 JXA `NSPasteboard` 多格式全量快照、专属 UTI 标记与 `changeCount` 归属校验安全写入并恢复（若 `clearContents` 后写入失败则按清空态计数判定安全恢复或显式告警），SSH 远程粘贴则由单次自包含远端 JXA 脚本在目标机原地快照、校验、粘贴与恢复（远端剪贴板内容绝不跨 SSH 回传）。
  - `IPhoneMirrorBackend` & Swift `CGEvent`：严格校验前沿进程 Bundle Identifier 为 `com.apple.ScreenContinuity` 且具备可见窗口、且窗口中心未被其他前序窗口遮挡时，通过 `postToPid` 定向快捷键（`⌘1`/`⌘2`/`⌘3`/`Esc`/`Return`）与前序校验滚动执行低延迟手势（拒绝仅靠进程显示名匹配；未聚焦或被遮挡则 Fail-Closed 取消）；应用启动与输入复用同一套带 `changeCount`/UTI 归属校验的临时剪贴板恢复逻辑。
  - **状态机与异步代次隔离**：Layer A AI 审批弹窗、`setArmed(false)` 与 Secure Input 在任意 `activeControlTarget` 下保持最高优先级，切目标/锁定/切入审批时递增 `targetGeneration` 并立即中止在途 Worker 进程；切入 `codingOnly` 时自动复位为本机控制；设备模式下 `Mic` 与 `输入：...` 直达对应设备而不会误触发本机词法路由；长按 `Back ≥ 0.8s` 随时强制退出设备模式回到本机电脑（锁定/审批态下 `Power` 与长按 `Back` 均不越权触发）。
- **电视 / 屏幕 / 空调 / `custom_devices` 后端**：
  - 本地与远程屏幕通过 BetterDisplay CLI（DDC/亮度）及 `BatchMode=yes` SSH 控制，支持自然口语与全显示器亮度语音调节；
  - 智能电视支持显式配置网段后按需探测 Wi-Fi ADB（默认模板关闭主动子网扫描）及独立端口回退，待机不可达时回退至 `android_miremote`（Android 万能遥控 UI 闭环 + `fcntl` 并发锁 + 坐标缓存）或 Android USB 红外桥；
  - **免手机跨房间方案**：由于 G9N9N 遥控器自带红外 LED 为封闭固件查表仅限基础电视电源/音量、无法通过 BLE GATT 发送任意空调长帧，多房间红外空调推荐使用本地局域网 `broadlink`（如 BroadLink RM4 Mini，`pip3 install broadlink`，通过 `pulses_to_broadlink_packet` 直发 `0x26` 帧）、`mijia`（米家空调伴侣）或 Home Assistant `http_webhook`。

## 4. 信任边界与安全保护
- Secure Input（`IsSecureEventInputEnabled`）或 `AXSecureTextField` 激活时立即锁定并拦截文本注入。
- 剪贴板粘贴路径先剥离控制字符和尾部换行，检查 `NSPasteboard.changeCount` 确认所有权后才还原剪贴板。
- 焦点变化（切窗或切 Tab）立即取消在途草稿写入与 TUI 模式；同应用内的终端窗口标题刷新（如 CLI 状态旋转动画）通过 `appGeneration` 保持长按 `OK` 审批/确认连贯，跨应用或跨 `pid` 切换则立即作废。物理长按跨模式切换时通过 `generation` 抑制二次触发。

## 5. 两阶段验收标准
- **Phase 1（配对前离线验证）**：`swift test` 单元测试（ADPCM 黄金向量、HID/BTLEServer 解析与 100ms 歧义丢弃、假时钟手势与跨模式防重入、双层策略）、本地 ASR 静音与缺模型降级测试、AI Hook 集成测试、`package-app.sh` 签名校验与 `--smoke-test` 无聚焦冒烟。
- **Phase 2（遥控器物理配对后）**：`vibe-remote-probe qualify --no-output` 真机按键与语音验收 + `scripts/acceptance.sh` 真机闭环。
