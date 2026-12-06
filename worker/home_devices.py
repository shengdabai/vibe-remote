#!/usr/bin/env python3
"""Unified smart-home device controller for VibeRemote.

Controls without shell=True:
- Local external monitors (BetterDisplay DDC/brightness) & local display sleep/wake
- Remote Mac screen sleep/wake/brightness over BatchMode SSH
- Smart TV via Wi-Fi ADB + optional USB-tethered Android ConsumerIrManager bridge
- Air Conditioners (AUX, Panasonic) via Android IR bridge or optional Mi Home cloud (mijiaAPI)
"""
from __future__ import annotations

import argparse
import concurrent.futures
import copy
import json
import os
import re
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable

try:
    from .ir_protocols import (
        encode_aux_ac_ir,
        encode_panasonic_ac_ir,
        encode_xiaomi_tv_ir,
    )
except ImportError:  # Executed directly as script
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from ir_protocols import (  # type: ignore
        encode_aux_ac_ir,
        encode_panasonic_ac_ir,
        encode_xiaomi_tv_ir,
    )


STATE_DIR = Path.home() / ".local" / "share" / "vibe-remote"
DEFAULT_CONFIG_PATH = STATE_DIR / "devices.json"
DEFAULT_STATE_PATH = STATE_DIR / "device-state.json"
DEFAULT_MIJIA_AUTH_PATH = STATE_DIR / "mijia-auth.json"

ADB_BIN = "/opt/homebrew/bin/adb"
BETTER_DISPLAY_BIN = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
PMSET_BIN = "/usr/bin/pmset"
CAFFEINATE_BIN = "/usr/bin/caffeinate"
SSH_BIN = "/usr/bin/ssh"

IR_PACKAGE = "com.viberemote.ir"
IR_RECEIVER = f"{IR_PACKAGE}/.IrBroadcastReceiver"
IR_PROVIDER_URI = f"content://{IR_PACKAGE}.provider"
IR_STATUS_ACTION = f"{IR_PACKAGE}.STATUS"
IR_TRANSMIT_ACTION = f"{IR_PACKAGE}.TRANSMIT"
MOONLIGHT_TRAMPOLINE = "com.limelight.unofficial/com.limelight.ShortcutTrampoline"

SAFE_HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.-]{0,99}$")
CHINESE_DIGITS = {"零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9}

DEFAULT_CONFIG: dict[str, Any] = {
    "android_ir_serial": "",
    "tv": {
        "subnet": "192.168.1",
        "port": 5555,
        "model": "",
        "streams": {"primary": "DesktopHost", "secondary": "LaptopHost"},
        "stream_app": "Desktop",
        "ir_wake": True,
    },
    "displays": {
        "primary": {
            "name": "Primary Monitor",
            "label": "主屏",
            "off_mode": "dim_blackout",
            "on_input": 17,
            "off_input": 15,
        },
        "secondary": {
            "name": "Secondary Monitor",
            "label": "副屏",
            "off_mode": "ddc_input",
            "on_input": 15,
            "off_input": 17,
        },
        "local_all": {"label": "本机双屏"},
        "remote_mac": {
            "label": "远程 Mac 屏幕",
            "ssh_host": "",
            "host_key_alias": "",
        },
    },
    "air_conditioners": {
        "ac_aux": {
            "name": "奥克斯空调 (AUX)",
            "brand": "aux",
            "backend": "android_ir",
            "mijia_did": "",
            "default_mode": "cool",
            "default_temp": 26,
            "aliases": ["奥克斯", "奥克斯空调", "aux", "aux空调", "客厅空调"],
        },
        "ac_panasonic_1": {
            "name": "松下空调 1",
            "brand": "panasonic",
            "backend": "android_ir",
            "mijia_did": "",
            "default_mode": "cool",
            "default_temp": 26,
            "aliases": ["松下1", "松下一", "松下空调1", "松下一号", "松下1号", "主卧空调", "卧室空调", "松下空调", "松下"],
        },
        "ac_panasonic_2": {
            "name": "松下空调 2",
            "brand": "panasonic",
            "backend": "android_ir",
            "mijia_did": "",
            "default_mode": "cool",
            "default_temp": 26,
            "aliases": ["松下2", "松下二", "松下空调2", "松下二号", "松下2号", "次卧空调", "书房空调"],
        },
    },
    "mijia": {
        "auth_path": str(DEFAULT_MIJIA_AUTH_PATH),
    },
}


def _deep_merge(base: dict[str, Any], incoming: dict[str, Any]) -> dict[str, Any]:
    out = copy.deepcopy(base)
    for k, v in incoming.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _deep_merge(out[k], v)
        else:
            out[k] = v
    return out


def parse_spoken_int(raw: str | None) -> int | None:
    if raw is None:
        return None
    s = str(raw).strip()
    if not s:
        return None
    if re.fullmatch(r"\d{1,3}", s):
        return int(s)
    if s in ("一百", "百"):
        return 100
    m = re.fullmatch(r"([一二两三四五六七八九])?十([一二三四五六七八九])?|([零〇一二两三四五六七八九])", s)
    if not m:
        return None
    if m.group(3):
        return CHINESE_DIGITS[m.group(3)]
    tens = CHINESE_DIGITS[m.group(1)] if m.group(1) else 1
    ones = CHINESE_DIGITS[m.group(2)] if m.group(2) else 0
    return tens * 10 + ones


class DeviceError(Exception):
    def __init__(self, speech: str):
        super().__init__(speech)
        self.speech = speech


def _run_cmd_default(argv: list[str], timeout: float = 10.0) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        timeout=timeout,
    )


def _port_open_default(host: str, port: int, timeout: float = 0.25) -> bool:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect((host, port))
        return True
    except OSError:
        return False
    finally:
        sock.close()


class HomeDevicesController:
    def __init__(
        self,
        config_path: Path = DEFAULT_CONFIG_PATH,
        state_path: Path = DEFAULT_STATE_PATH,
        run: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd_default,
        port_open: Callable[[str, int, float], bool] = _port_open_default,
        mijia_runner: Callable[[dict[str, Any], str, dict[str, Any]], dict[str, Any]] | None = None,
        sleep: Callable[[float], None] = time.sleep,
    ):
        self.config_path = config_path
        self.state_path = state_path
        self.run = run
        self.port_open = port_open
        self.mijia_runner = mijia_runner
        self.sleep = sleep
        self.config = self._load_or_init_config()
        self.state = self._load_state()

    def _load_or_init_config(self) -> dict[str, Any]:
        if not self.config_path.exists():
            self.config_path.parent.mkdir(parents=True, exist_ok=True)
            os.chmod(self.config_path.parent, 0o700)
            fd = os.open(self.config_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(DEFAULT_CONFIG, fh, ensure_ascii=False, indent=2)
            return copy.deepcopy(DEFAULT_CONFIG)
        raw = json.loads(self.config_path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return copy.deepcopy(DEFAULT_CONFIG)
        return _deep_merge(DEFAULT_CONFIG, raw)

    def _load_state(self) -> dict[str, Any]:
        if not self.state_path.exists():
            return {"displays": {}, "ac": {}, "tv": {}}
        try:
            data = json.loads(self.state_path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                data.setdefault("displays", {})
                data.setdefault("ac", {})
                data.setdefault("tv", {})
                return data
        except (OSError, ValueError):
            pass
        return {"displays": {}, "ac": {}, "tv": {}}

    def _save_state(self) -> None:
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.state_path.with_suffix(".json.tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(self.state, fh, ensure_ascii=False, indent=2)
        os.replace(tmp, self.state_path)

    def _cmd(self, argv: list[str], timeout: float = 10.0) -> tuple[int, str]:
        try:
            proc = self.run(argv, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise DeviceError(f"命令执行失败：{type(exc).__name__}") from exc
        out = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()
        return proc.returncode, out

    def _android_serial(self) -> str:
        env_serial = os.environ.get("ANDROID_SERIAL", "").strip()
        if env_serial:
            return env_serial
        return str(self.config.get("android_ir_serial") or "").strip()

    # --- Android USB IR Bridge ---

    def android_ir_status(self) -> dict[str, Any]:
        serial = self._android_serial()
        if not serial:
            return {"connected": False, "installed": False, "has_ir": False}
        code, devices_out = self._cmd([ADB_BIN, "devices"], timeout=4.0)
        connected = (code == 0) and any(
            line.split()[0] == serial and len(line.split()) >= 2 and line.split()[1] == "device"
            for line in devices_out.splitlines()
            if line.strip() and not line.startswith("List of")
        )
        if not connected:
            return {"connected": False, "installed": False, "has_ir": False, "serial": serial}
        pkg_code, pkg_out = self._cmd([ADB_BIN, "-s", serial, "shell", "pm", "path", IR_PACKAGE], timeout=4.0)
        if pkg_code != 0 or "package:" not in pkg_out:
            return {"connected": True, "installed": False, "has_ir": False, "serial": serial}
        cc_code, cc_out = self._cmd(
            [ADB_BIN, "-s", serial, "shell", "content", "call", "--uri", IR_PROVIDER_URI, "--method", "status"],
            timeout=5.0,
        )
        parsed = _extract_broadcast_json(cc_out) if cc_code == 0 else None
        if parsed is None:
            bc_code, bc_out = self._cmd(
                [
                    ADB_BIN,
                    "-s",
                    serial,
                    "shell",
                    "am",
                    "broadcast",
                    "--user",
                    "0",
                    "--include-stopped-packages",
                    "-f",
                    "0x10000020",
                    "-n",
                    IR_RECEIVER,
                    "-a",
                    IR_STATUS_ACTION,
                ],
                timeout=5.0,
            )
            parsed = _extract_broadcast_json(bc_out) if bc_code == 0 else None
        has_ir = bool(parsed and parsed.get("ok") and parsed.get("has_ir"))
        return {
            "connected": True,
            "installed": True,
            "has_ir": has_ir,
            "ranges": parsed.get("ranges") if parsed else [],
            "serial": serial,
        }

    def transmit_android_ir(self, freq_hz: int, pattern: list[int], label: str) -> None:
        serial = self._android_serial()
        if not serial:
            raise DeviceError("未配置 Android 红外桥接设备序列号（android_ir_serial 或 ANDROID_SERIAL）")
        csv = ",".join(str(int(x)) for x in pattern)
        code, out = self._cmd(
            [
                ADB_BIN,
                "-s",
                serial,
                "shell",
                "content",
                "call",
                "--uri",
                IR_PROVIDER_URI,
                "--method",
                "transmit",
                "--extra",
                f"freq:i:{int(freq_hz)}",
                "--extra",
                f"pattern_csv:s:{csv}",
            ],
            timeout=6.0,
        )
        parsed = _extract_broadcast_json(out) if code == 0 else None
        if parsed is None:
            code, out = self._cmd(
                [
                    ADB_BIN,
                    "-s",
                    serial,
                    "shell",
                    "am",
                    "broadcast",
                    "--user",
                    "0",
                    "--include-stopped-packages",
                    "-f",
                    "0x10000020",
                    "-n",
                    IR_RECEIVER,
                    "-a",
                    IR_TRANSMIT_ACTION,
                    "--ei",
                    "freq",
                    str(int(freq_hz)),
                    "--es",
                    "pattern_csv",
                    csv,
                ],
                timeout=6.0,
            )
            if code != 0:
                raise DeviceError(f"Android 红外桥未就绪，无法发送 {label} 红外信号")
            parsed = _extract_broadcast_json(out)
        if parsed is None:
            if "Broadcast completed" in out and "result=0" in out:
                raise DeviceError("Android 设备尚未激活 HomeRemoteIR，请先安装并运行安装脚本")
            raise DeviceError(f"{label} 红外发送失败")
        if not parsed.get("ok"):
            err = str(parsed.get("error") or "unknown")
            raise DeviceError(f"{label} 红外发送失败（{err}）")

    # --- Local & Remote Mac Displays ---

    def _bd_get_luminance(self, name: str) -> int | None:
        code, out = self._cmd([BETTER_DISPLAY_BIN, "get", f"-name={name}", "-ddc", "-vcp=luminance"], timeout=5.0)
        if code != 0:
            return None
        m = re.search(r"\b(\d{1,3})\b", out)
        return max(0, min(100, int(m.group(1)))) if m else None

    def _bd_check_ok(self, argv: list[str], fail_speech: str, timeout: float = 6.0) -> None:
        code, out = self._cmd(argv, timeout=timeout)
        if code != 0 or "Failed" in out:
            raise DeviceError(fail_speech)

    def handle_display(self, target: str, op: str, value: int | None = None) -> dict[str, Any]:
        displays = self.config["displays"]
        if target in ("primary", "secondary"):
            cfg = displays[target]
            name = str(cfg["name"])
            label = str(cfg["label"])
            off_mode = str(cfg.get("off_mode") or "dim_blackout")
            if op == "off":
                if off_mode == "ddc_input":
                    off_input = int(cfg.get("off_input", 17))
                    self._bd_check_ok(
                        [BETTER_DISPLAY_BIN, "set", f"-name={name}", "-ddc", "-vcp=inputSelect", f"-value={off_input}"],
                        f"{label} 切口待机失败",
                    )
                    return {"ok": True, "speech": f"🖥 {label} 已切到空输入待机"}
                if off_mode == "hardware_power_off":
                    self._bd_check_ok(
                        [BETTER_DISPLAY_BIN, "perform", f"-name={name}", "-hardwarePowerOff"],
                        f"{label} 关屏失败",
                    )
                    return {"ok": True, "speech": f"🖥 {label} 已关闭电源"}
                cur = self._bd_get_luminance(name)
                if cur is not None and cur > 5:
                    self.state["displays"][f"{target}_saved_luminance"] = cur
                    self._save_state()
                self._cmd([BETTER_DISPLAY_BIN, "set", f"-name={name}", "-ddc", "-vcp=luminance", "-value=0"], timeout=5.0)
                self._bd_check_ok(
                    [BETTER_DISPLAY_BIN, "set", f"-name={name}", "-brightness=0.00"],
                    f"{label} 暗屏失败",
                )
                return {"ok": True, "speech": f"🖥 {label} 已暗屏待机"}
            if op == "on":
                if off_mode == "ddc_input":
                    on_input = int(cfg.get("on_input", 15))
                    self._bd_check_ok(
                        [BETTER_DISPLAY_BIN, "set", f"-name={name}", "-ddc", "-vcp=inputSelect", f"-value={on_input}"],
                        f"{label} 恢复信号失败",
                    )
                    return {"ok": True, "speech": f"🖥 {label} 已恢复亮屏"}
                saved = int(self.state["displays"].get(f"{target}_saved_luminance", 100))
                saved = max(20, min(100, saved))
                self._cmd([BETTER_DISPLAY_BIN, "set", f"-name={name}", "-ddc", "-vcp=luminance", "-value={saved}".format(saved=saved)], timeout=5.0)
                self._bd_check_ok(
                    [BETTER_DISPLAY_BIN, "set", f"-name={name}", "-brightness=1.00"],
                    f"{label} 恢复亮度失败",
                )
                return {"ok": True, "speech": f"🖥 {label} 已恢复亮屏（亮度 {saved}%）"}
            if op == "brightness" and value is not None:
                lvl = max(0, min(100, int(value)))
                self._bd_check_ok(
                    [BETTER_DISPLAY_BIN, "set", f"-name={name}", "-ddc", "-vcp=luminance", f"-value={lvl}"],
                    f"{label} 亮度设置失败",
                )
                return {"ok": True, "speech": f"🖥 {label} 亮度已调到 {lvl}%"}
            raise DeviceError(f"不支持屏幕操作：{op}")

        if target == "local_all":
            if op == "off":
                code, _ = self._cmd([PMSET_BIN, "displaysleepnow"], timeout=5.0)
                if code != 0:
                    raise DeviceError("本机双屏息屏失败")
                return {"ok": True, "speech": "🖥 本机双屏已息屏"}
            if op == "on":
                code, _ = self._cmd([CAFFEINATE_BIN, "-u", "-t", "2"], timeout=5.0)
                if code != 0:
                    raise DeviceError("本机双屏唤醒失败")
                return {"ok": True, "speech": "🖥 本机双屏已唤醒"}
            raise DeviceError(f"不支持本机屏幕操作：{op}")

        if target == "remote_mac":
            remote_cfg = displays["remote_mac"]
            host = str(remote_cfg.get("ssh_host") or "").strip()
            alias = str(remote_cfg.get("host_key_alias") or host).strip()
            if not host or not SAFE_HOST_RE.fullmatch(host) or not SAFE_HOST_RE.fullmatch(alias):
                raise DeviceError("未配置或异常的远程 Mac SSH 主机（displays.remote_mac.ssh_host）")
            ssh_prefix = [
                SSH_BIN, "-4",
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=5",
                "-o", f"HostKeyAlias={alias}",
                host,
            ]
            if op == "off":
                code, _ = self._cmd([*ssh_prefix, "/usr/bin/pmset", "displaysleepnow"], timeout=8.0)
                if code != 0:
                    raise DeviceError("远程 Mac 连不上或息屏失败")
                return {"ok": True, "speech": "💻 远程 Mac 已息屏"}
            if op == "on":
                code, _ = self._cmd([*ssh_prefix, "/usr/bin/caffeinate", "-u", "-t", "2"], timeout=8.0)
                if code != 0:
                    raise DeviceError("远程 Mac 连不上或唤醒失败")
                return {"ok": True, "speech": "💻 远程 Mac 屏幕已唤醒"}
            if op == "brightness" and value is not None:
                lvl = max(0, min(100, int(value)))
                code, out = self._cmd(
                    [*ssh_prefix, BETTER_DISPLAY_BIN, "set", "-name=Built-in Display", f"-brightness={lvl / 100:.2f}"],
                    timeout=8.0,
                )
                if code != 0 or "Failed" in out:
                    raise DeviceError("远程 Mac 亮度调节失败")
                return {"ok": True, "speech": f"💻 远程 Mac 亮度已调到 {lvl}%"}
            raise DeviceError(f"不支持远程 Mac 操作：{op}")

        raise DeviceError(f"未知屏幕目标：{target}")

    # --- Smart TV (ADB + Android IR) ---

    def _adb_tv_serial(self, deadline_seconds: float = 3.0) -> str | None:
        tv_cfg = self.config["tv"]
        subnet = str(tv_cfg.get("subnet") or "192.168.1")
        port = int(tv_cfg.get("port") or 5555)
        model = str(tv_cfg.get("model") or "").strip()

        cached = str(self.state["tv"].get("serial") or "")
        candidates: list[str] = []
        if cached and ":" in cached:
            host = cached.split(":", 1)[0]
            if self.port_open(host, port, 0.3):
                candidates.append(host)
        if not candidates:
            hosts = [f"{subnet}.{i}" for i in range(2, 255)]
            with concurrent.futures.ThreadPoolExecutor(max_workers=64) as pool:
                results = pool.map(lambda h: self.port_open(h, port, 0.25), hosts)
                candidates = [h for h, is_open in zip(hosts, results) if is_open]

        deadline = time.monotonic() + deadline_seconds
        for host in candidates:
            if time.monotonic() >= deadline:
                break
            serial = f"{host}:{port}"
            code, out = self._cmd([ADB_BIN, "connect", serial], timeout=2.5)
            if code != 0 or "connected to" not in out:
                continue
            code, m_out = self._cmd([ADB_BIN, "-s", serial, "shell", "getprop", "ro.product.model"], timeout=2.5)
            if code == 0 and m_out.strip() and (not model or m_out.strip() == model):
                self.state["tv"]["serial"] = serial
                self._save_state()
                return serial
        return None

    def _tv_adb_key(self, serial: str, *keycodes: int) -> None:
        code, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", *[str(int(k)) for k in keycodes]], timeout=4.0)
        if code != 0:
            self.state["tv"]["serial"] = ""
            self._save_state()
            raise DeviceError("智能电视 ADB 指令失败")

    def _tv_awake(self, serial: str) -> bool | None:
        code, out = self._cmd([ADB_BIN, "-s", serial, "shell", "dumpsys", "power"], timeout=3.0)
        if code != 0:
            return None
        m = re.search(r"mWakefulness=(\w+)", out)
        return (m.group(1) == "Awake") if m else None

    def handle_tv(self, op: str) -> dict[str, Any]:
        tv_cfg = self.config["tv"]
        if op == "on":
            serial = self._adb_tv_serial(deadline_seconds=2.5)
            if serial:
                awake = self._tv_awake(serial)
                if awake is True:
                    return {"ok": True, "speech": "📺 智能电视已经是开启状态"}
                self._tv_adb_key(serial, 224)
                return {"ok": True, "speech": "📺 已通过 ADB 唤醒智能电视"}
            if tv_cfg.get("ir_wake", True):
                freq, pattern = encode_xiaomi_tv_ir("power")
                self.transmit_android_ir(freq, pattern, "智能电视开机")
                return {"ok": True, "speech": "📺 已通过红外发送电视开机信号"}
            raise DeviceError("智能电视离线且未开启红外开机")

        if op == "off":
            serial = self._adb_tv_serial(deadline_seconds=2.5)
            if serial:
                if self._tv_awake(serial) is False:
                    return {"ok": True, "speech": "📺 智能电视已处于待机"}
                self._tv_adb_key(serial, 223)
                return {"ok": True, "speech": "📺 智能电视已关机"}
            if tv_cfg.get("ir_wake", True):
                freq, pattern = encode_xiaomi_tv_ir("power")
                self.transmit_android_ir(freq, pattern, "智能电视电源键")
                return {"ok": True, "speech": "📺 电视未连 Wi-Fi，已发送红外电源键"}
            raise DeviceError("智能电视未响应，可能已关机")

        serial = self._adb_tv_serial(deadline_seconds=3.0)
        if not serial:
            raise DeviceError("智能电视未响应（请先按开机唤醒电视）")

        if op == "volume_up":
            self._tv_adb_key(serial, 24, 24, 24)
            return {"ok": True, "speech": "📺 电视音量已调大"}
        if op == "volume_down":
            self._tv_adb_key(serial, 25, 25, 25)
            return {"ok": True, "speech": "📺 电视音量已调小"}
        if op == "mute":
            self._tv_adb_key(serial, 164)
            return {"ok": True, "speech": "📺 已切换电视静音"}
        if op == "home":
            self._cmd([ADB_BIN, "-s", serial, "shell", "am", "force-stop", "com.limelight.unofficial"], timeout=4.0)
            self._tv_adb_key(serial, 3)
            return {"ok": True, "speech": "📺 电视已退出投屏回主页"}
        if op in ("stream_primary", "stream_secondary"):
            target = "primary" if op == "stream_primary" else "secondary"
            name = str(tv_cfg["streams"][target])
            app = str(tv_cfg.get("stream_app") or "Desktop")
            self._tv_adb_key(serial, 224)
            self._cmd([ADB_BIN, "-s", serial, "shell", "am", "force-stop", "com.limelight.unofficial"], timeout=4.0)
            code, _ = self._cmd(
                [ADB_BIN, "-s", serial, "shell", "am", "start", "-n", MOONLIGHT_TRAMPOLINE, "--es", "Name", name, "--es", "AppName", app],
                timeout=5.0,
            )
            if code != 0:
                raise DeviceError(f"电视投屏 {name} 启动失败")
            return {"ok": True, "speech": f"📺 智能电视已投屏 {name}"}
        raise DeviceError(f"不支持电视操作：{op}")

    # --- Air Conditioners (AUX & 2x Panasonic) ---

    def _mijia_control_ac(self, ac_cfg: dict[str, Any], op: str, params: dict[str, Any]) -> dict[str, Any]:
        if self.mijia_runner is not None:
            return self.mijia_runner(ac_cfg, op, params)
        auth_path = Path(str(self.config.get("mijia", {}).get("auth_path") or DEFAULT_MIJIA_AUTH_PATH)).expanduser()
        did = str(ac_cfg.get("mijia_did") or "").strip()
        if not did or not auth_path.exists():
            raise DeviceError(f"{ac_cfg['name']} 设为米家云端控制，请先运行 home_devices.py mijia-login 扫码并填写 mijia_did")
        try:
            from mijiaAPI import mijiaAPI  # type: ignore
        except ImportError as exc:
            raise DeviceError("未安装 mijiaAPI（安装后即可绑定跨房间米家设备）") from exc
        auth = json.loads(auth_path.read_text(encoding="utf-8"))
        api = mijiaAPI(auth_data=auth)
        if not api.available:
            raise DeviceError("米家授权已失效，请重新运行 home_devices.py mijia-login 扫码")
        dev_name = str(ac_cfg["name"])
        power = bool(params["power"])
        mode = str(params["mode"])
        temp = int(params["temp"])
        # Most Xiaomi AC companions expose siid=2 piid=1 (power), piid=2 (mode), piid=4 (target temp)
        mode_map = {"cool": 2, "dry": 3, "fan": 4, "heat": 5, "auto": 0}
        props = [{"did": did, "siid": 2, "piid": 1, "value": power}]
        if power:
            props.append({"did": did, "siid": 2, "piid": 2, "value": mode_map.get(mode, 2)})
            props.append({"did": did, "siid": 2, "piid": 4, "value": float(temp)})
        api.set_devices_prop(props)
        if not power:
            return {"ok": True, "speech": f"❄️ {dev_name} 已关机（米家）"}
        return {"ok": True, "speech": f"❄️ {dev_name}：{_mode_label(mode)} {temp}°C（米家）"}

    def handle_ac(self, ac_id: str, op: str, mode: str | None = None, temp: int | None = None) -> dict[str, Any]:
        if ac_id == "ac_all":
            if op != "off" and op != "on":
                raise DeviceError("全部空调暂支持一键开机或一键关机")
            results = []
            for key in ("ac_aux", "ac_panasonic_1", "ac_panasonic_2"):
                if key in self.config["air_conditioners"]:
                    res = self.handle_ac(key, op, mode=mode, temp=temp)
                    results.append(res)
                    self.sleep(0.25)
            verb = "关闭" if op == "off" else "开启"
            return {"ok": True, "speech": f"❄️ 已向 {len(results)} 台空调发送{verb}指令"}

        acs = self.config["air_conditioners"]
        if ac_id not in acs:
            raise DeviceError(f"未找到空调配置：{ac_id}")
        ac_cfg = acs[ac_id]
        brand = str(ac_cfg["brand"]).lower()
        name = str(ac_cfg["name"])
        max_temp = 32 if brand == "aux" else 30

        cur_state = self.state["ac"].get(ac_id, {})
        cur_mode = str(mode or cur_state.get("mode") or ac_cfg.get("default_mode") or "cool")
        cur_temp = int(cur_state.get("temp") or ac_cfg.get("default_temp") or 26)

        if op == "off":
            power = False
        elif op == "on":
            power = True
        elif op in ("cool", "heat", "auto", "dry", "fan"):
            power = True
            cur_mode = op
            if temp is not None:
                cur_temp = temp
        elif op == "temp_up":
            power = True
            cur_temp = min(max_temp, cur_temp + 1)
        elif op == "temp_down":
            power = True
            cur_temp = max(16, cur_temp - 1)
        elif op == "set_temp" and temp is not None:
            power = True
            cur_temp = max(16, min(max_temp, int(temp)))
        else:
            raise DeviceError(f"不支持空调操作：{op}")

        if op != "off" and temp is not None:
            cur_temp = max(16, min(max_temp, int(temp)))

        backend = str(ac_cfg.get("backend") or "android_ir").lower()
        if backend == "mijia":
            res = self._mijia_control_ac(ac_cfg, op, {"power": power, "mode": cur_mode, "temp": cur_temp})
            self.state["ac"][ac_id] = {"power": power, "mode": cur_mode, "temp": cur_temp}
            self._save_state()
            return res

        if brand == "aux":
            freq, pattern = encode_aux_ac_ir(power=power, mode=cur_mode, temp=cur_temp)
        elif brand == "panasonic":
            freq, pattern = encode_panasonic_ac_ir(power=power, mode=cur_mode, temp=cur_temp)
        else:
            raise DeviceError(f"不支持的空调品牌协议：{brand}")

        self.transmit_android_ir(freq, pattern, name)
        self.state["ac"][ac_id] = {"power": power, "mode": cur_mode, "temp": cur_temp}
        self._save_state()
        if not power:
            return {"ok": True, "speech": f"❄️ 已发送红外：{name} 关机"}
        return {"ok": True, "speech": f"❄️ 已发送红外：{name} {_mode_label(cur_mode)} {cur_temp}°C"}

    # --- Unified Action Dispatch & Voice Parser ---

    def execute_action(self, target: str, op: str, mode: str | None = None, temp: int | None = None, value: int | None = None) -> dict[str, Any]:
        if target == "tv":
            return self.handle_tv(op)
        if target in ("primary", "secondary", "local_all", "remote_mac"):
            return self.handle_display(target, op, value=value)
        if target in ("ac_aux", "ac_panasonic_1", "ac_panasonic_2", "ac_all"):
            return self.handle_ac(target, op, mode=mode, temp=temp)
        raise DeviceError(f"未知设备：{target}")

    def parse_voice_command(self, text: str) -> tuple[str, str, dict[str, Any]] | None:
        cleaned = re.sub(r"[\s，,。.!！?？、~～]+", "", (text or "").strip())
        if not cleaned:
            return None
        cleaned = re.sub(r"^(?:家庭语音助手|家庭助手|语音助手|heyassistant|assistant)", "", cleaned, flags=re.I)
        lower = cleaned.lower()

        # 1. Smart TV
        if re.fullmatch(r"(?:请|帮我)?(?:打开|开启|开|唤醒)(?:客厅)?(?:的)?(?:智能)?电视(?:机)?", lower):
            return ("tv", "on", {})
        if re.fullmatch(r"(?:请|帮我)?(?:关闭|关掉|关上|关|待机)(?:客厅)?(?:的)?(?:智能)?电视(?:机)?", lower):
            return ("tv", "off", {})
        if re.fullmatch(r"(?:请|帮我)?(?:智能)?电视(?:机)?(?:投屏到?|切到?|连上?)(?:桌面)?主机", lower):
            return ("tv", "stream_primary", {})
        if re.fullmatch(r"(?:请|帮我)?(?:智能)?电视(?:机)?(?:投屏到?|切到?|连上?)笔记本", lower):
            return ("tv", "stream_secondary", {})
        if re.fullmatch(r"(?:请|帮我)?(?:(?:智能)?电视)?(?:退出|关闭|停止|结束)投屏|(?:请|帮我)?(?:智能)?电视回(?:主页|桌面|首页)", lower):
            return ("tv", "home", {})
        if re.fullmatch(r"(?:请|帮我)?(?:智能)?电视(?:音量|声音)(?:调)?(?:大|高)(?:一点|一些)?", lower):
            return ("tv", "volume_up", {})
        if re.fullmatch(r"(?:请|帮我)?(?:智能)?电视(?:音量|声音)(?:调)?(?:小|低)(?:一点|一些)?", lower):
            return ("tv", "volume_down", {})
        if re.fullmatch(r"(?:请|帮我)?(?:智能)?电视静音", lower):
            return ("tv", "mute", {})

        # 2. Displays (Primary / Secondary / Both / Remote Mac)
        remote_bright = re.fullmatch(r"(?:请|帮我)?把?远程(?:mac|电脑)?(?:屏幕|显示器)?(?:的)?亮度(?:调到|调成|设为|开到)(?P<lvl>\d{1,3}|一百|[一二两三四五六七八九]?十[一二三四五六七八九]?)[%％]?", lower)
        if remote_bright:
            lvl = parse_spoken_int(remote_bright.group("lvl"))
            if lvl is not None and 0 <= lvl <= 100:
                return ("remote_mac", "brightness", {"value": lvl})

        disp_match = re.fullmatch(
            r"(?:请|帮我)?(?:把)?(?P<verb>打开|开启|开|唤醒|亮屏|恢复|关闭|关掉|关上|关|熄屏|息屏|黑屏|待机)(?P<dev>主屏|横屏|副屏|竖屏|本机双屏|双屏|两块屏|远程mac屏幕|远程mac|远程电脑)|"
            r"(?:请|帮我)?(?:把)?(?P<dev2>主屏|横屏|副屏|竖屏|本机双屏|双屏|两块屏|远程mac屏幕|远程mac|远程电脑)(?P<verb2>打开|开启|开|唤醒|亮屏|恢复|关闭|关掉|关上|关|熄屏|息屏|黑屏|待机)",
            lower,
        )
        if disp_match:
            dev_raw = disp_match.group("dev") or disp_match.group("dev2") or ""
            verb = disp_match.group("verb") or disp_match.group("verb2") or ""
            op = "off" if verb in {"关闭", "关掉", "关上", "关", "熄屏", "息屏", "黑屏", "待机"} else "on"
            if any(k in dev_raw for k in ("主屏", "横屏")):
                return ("primary", op, {})
            if any(k in dev_raw for k in ("副屏", "竖屏")):
                return ("secondary", op, {})
            if any(k in dev_raw for k in ("本机", "双屏", "两块屏")):
                return ("local_all", op, {})
            if "远程" in dev_raw:
                return ("remote_mac", op, {})

        # 3. Air Conditioners (AUX / Panasonic 1 & 2 / All)
        if "空调" in lower or re.search(r"aux|奥克斯|松下", lower):
            ac_id = self._resolve_ac_alias(lower)
            if ac_id:
                if any(w in lower for w in ("关闭", "关掉", "关上", "关空调")) or lower.startswith("关"):
                    return (ac_id, "off", {})
                if any(w in lower for w in ("升温", "调高", "高一点", "热一点", "加一度")):
                    return (ac_id, "temp_up", {})
                if any(w in lower for w in ("降温", "调低", "低一点", "冷一点", "减一度")):
                    return (ac_id, "temp_down", {})
                mode = None
                for zh, code in (("制冷", "cool"), ("制热", "heat"), ("暖风", "heat"), ("除湿", "dry"), ("自动", "auto"), ("送风", "fan")):
                    if zh in lower:
                        mode = code
                        break
                temp_match = re.search(r"(?P<t>\d{2}|[一二三][十][零〇一二三四五六七八九]?)(?:度|°c|c)?", lower)
                temp = parse_spoken_int(temp_match.group("t")) if temp_match else None
                if temp is not None and 16 <= temp <= 32:
                    return (ac_id, mode or "set_temp", {"mode": mode, "temp": temp})
                if mode is not None:
                    return (ac_id, mode, {"mode": mode})
                if any(w in lower for w in ("打开", "开启", "开空调")) or lower.startswith("开"):
                    return (ac_id, "on", {})
        return None

    def _resolve_ac_alias(self, lower: str) -> str | None:
        if any(w in lower for w in ("全部空调", "所有空调", "三个空调", "三台空调")):
            return "ac_all"
        if any(w in lower for w in ("aux", "奥克斯", "客厅")):
            return "ac_aux"
        if any(w in lower for w in ("松下2", "松下二", "松下空调2", "松下二号", "松下2号", "次卧", "书房")):
            return "ac_panasonic_2"
        if any(w in lower for w in ("松下", "主卧", "卧室")):
            return "ac_panasonic_1"
        if "空调" in lower:
            return "ac_aux"
        return None

    def handle_voice(self, text: str) -> dict[str, Any]:
        parsed = self.parse_voice_command(text)
        if parsed is None:
            return {"matched": False}
        target, op, kwargs = parsed
        try:
            res = self.execute_action(target, op, **kwargs)
            return {"matched": True, **res}
        except DeviceError as exc:
            return {"matched": True, "ok": False, "speech": exc.speech}

    def status(self) -> dict[str, Any]:
        android_ir = self.android_ir_status()
        primary_lum = self._bd_get_luminance(str(self.config["displays"]["primary"]["name"]))
        secondary_lum = self._bd_get_luminance(str(self.config["displays"]["secondary"]["name"]))

        remote_cfg = self.config["displays"]["remote_mac"]
        host = str(remote_cfg.get("ssh_host") or "").strip()
        alias = str(remote_cfg.get("host_key_alias") or host).strip()
        remote_ok = False
        if host and SAFE_HOST_RE.fullmatch(host) and SAFE_HOST_RE.fullmatch(alias):
            code, out = self._cmd(
                [SSH_BIN, "-4", "-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "-o", f"HostKeyAlias={alias}", host, "echo", "ok"],
                timeout=4.0,
            )
            remote_ok = (code == 0 and "ok" in out)

        mijia_auth_exists = Path(str(self.config.get("mijia", {}).get("auth_path") or DEFAULT_MIJIA_AUTH_PATH)).expanduser().exists()
        acs_summary = {
            k: {
                "name": v["name"],
                "brand": v["brand"],
                "backend": v["backend"],
                "mijia_did_set": bool(v.get("mijia_did")),
            }
            for k, v in self.config["air_conditioners"].items()
        }
        return {
            "ok": True,
            "android_ir": android_ir,
            "displays": {
                "primary_luminance": primary_lum,
                "secondary_luminance": secondary_lum,
                "remote_ssh_reachable": remote_ok,
            },
            "tv": {
                "cached_serial": self.state["tv"].get("serial") or None,
                "ir_wake": bool(self.config["tv"].get("ir_wake", True)),
            },
            "air_conditioners": acs_summary,
            "mijia_auth_present": mijia_auth_exists,
        }


def _extract_broadcast_json(output: str) -> dict[str, Any] | None:
    decoder = json.JSONDecoder()
    for pat in (r'data="(\{.*\})"', r"json=(\{.*?\})\s*(?:\}|\]|$)"):
        m = re.search(pat, output, flags=re.DOTALL)
        if m:
            try:
                parsed, _ = decoder.raw_decode(m.group(1))
                if isinstance(parsed, dict):
                    return parsed
            except ValueError:
                pass
    idx = 0
    while True:
        idx = output.find("{", idx)
        if idx == -1:
            return None
        try:
            parsed, _ = decoder.raw_decode(output, idx)
            if isinstance(parsed, dict):
                return parsed
        except ValueError:
            pass
        idx += 1


def _mode_label(mode: str) -> str:
    return {
        "cool": "制冷",
        "heat": "制热",
        "auto": "自动",
        "dry": "除湿",
        "fan": "送风",
    }.get(mode, mode)


def run_mijia_login(auth_path: Path) -> int:
    try:
        from mijiaAPI import mijiaLogin  # type: ignore
    except ImportError:
        print(
            json.dumps(
                {
                    "ok": False,
                    "speech": "请先安装 mijiaAPI（例如：pip3 install mijiaAPI），再运行扫码登录",
                },
                ensure_ascii=False,
            )
        )
        return 1
    api = mijiaLogin()
    auth_data = api.QRlogin()
    auth_path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(auth_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(auth_data, fh, ensure_ascii=False, indent=2)
    print(json.dumps({"ok": True, "auth_path": str(auth_path)}, ensure_ascii=False))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="VibeRemote smart-home device bridge")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("status", help="Read device bridge status")

    p_act = sub.add_parser("action", help="Execute explicit device action")
    p_act.add_argument("target")
    p_act.add_argument("op")
    p_act.add_argument("--mode", default=None)
    p_act.add_argument("--temp", type=int, default=None)
    p_act.add_argument("--value", type=int, default=None)

    p_voice = sub.add_parser("voice", help="Match and execute deterministic voice device command")
    p_voice.add_argument("text")

    sub.add_parser("mijia-login", help="Interactive Mi Home QR login for cross-room devices")

    args = parser.parse_args(argv)
    ctrl = HomeDevicesController()

    if args.cmd == "status":
        print(json.dumps(ctrl.status(), ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "voice":
        print(json.dumps(ctrl.handle_voice(args.text), ensure_ascii=False))
        return 0
    if args.cmd == "action":
        try:
            res = ctrl.execute_action(args.target, args.op, mode=args.mode, temp=args.temp, value=args.value)
            print(json.dumps(res, ensure_ascii=False))
            return 0
        except DeviceError as exc:
            print(json.dumps({"ok": False, "speech": exc.speech}, ensure_ascii=False))
            return 1
    if args.cmd == "mijia-login":
        return run_mijia_login(Path(str(ctrl.config.get("mijia", {}).get("auth_path") or DEFAULT_MIJIA_AUTH_PATH)).expanduser())
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
