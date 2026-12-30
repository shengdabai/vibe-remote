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
import base64
import concurrent.futures
import contextlib
import copy
import fcntl
import ipaddress
import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator

try:
    from .device_fleet import (
        MAC_APP_ALIASES,
        MAC_BROWSER_APPS,
        AndroidPhoneBackend,
        FleetError,
        IPhoneMirrorBackend,
        MacComputerBackend,
        _default_run as _run_cmd_default,
        bind_shutdown_token,
        current_shutdown_token,
        is_shutting_down,
        worker_sigterm_guard,
    )
    from .ir_protocols import (
        PANASONIC_MODELS,
        encode_aux_ac_ir,
        encode_panasonic_ac_ir,
        encode_xiaomi_tv_ir,
    )
except ImportError:  # Executed directly as script
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from device_fleet import (  # type: ignore
        MAC_APP_ALIASES,
        MAC_BROWSER_APPS,
        AndroidPhoneBackend,
        FleetError,
        IPhoneMirrorBackend,
        MacComputerBackend,
        _default_run as _run_cmd_default,
        bind_shutdown_token,
        current_shutdown_token,
        is_shutting_down,
        worker_sigterm_guard,
    )
    from ir_protocols import (  # type: ignore
        PANASONIC_MODELS,
        encode_aux_ac_ir,
        encode_panasonic_ac_ir,
        encode_xiaomi_tv_ir,
    )


def _run_with_shutdown_token(token: Any, fn: Callable[..., Any], *args: Any) -> Any:
    with bind_shutdown_token(token):
        if is_shutting_down():
            raise SystemExit(143)
        return fn(*args)


def _shutdown_pool(pool: concurrent.futures.ThreadPoolExecutor, *, cancel_futures: bool = False) -> None:
    if cancel_futures:
        try:
            pool.shutdown(wait=True, cancel_futures=True)
            return
        except TypeError:
            pass
    pool.shutdown(wait=True)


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
    "power_target": "ac_aux",
    "tv": {
        "subnet": "",
        "subnets": [],
        "port": 5555,
        "model": "",
        "miremote_name": "智能电视",
        "ir_backend": "",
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
            "ir_model": "dke",
            "backend": "android_ir",
            "miremote_name": "松下空调 1",
            "mijia_did": "",
            "default_mode": "cool",
            "default_temp": 26,
            "aliases": ["松下空调1", "松下一号", "松下1号", "松下1", "松下一", "房间a空调", "房间 a 空调", "卧室空调", "松下空调", "松下"],
        },
        "ac_panasonic_2": {
            "name": "松下空调 2",
            "brand": "panasonic",
            "ir_model": "dke",
            "backend": "android_ir",
            "miremote_name": "松下空调 2",
            "mijia_did": "",
            "default_mode": "cool",
            "default_temp": 26,
            "aliases": ["松下空调2", "松下二号", "松下2号", "松下2", "松下二", "房间b空调", "房间 b 空调", "书房空调"],
        },
    },
    "custom_devices": {},
    "phones": {
        "android_primary": {
            "name": "主力 Android",
            "backend": "android_adb",
            "serial": "",
            "wifi_hosts": [],
            "model": "",
            "screen_size": [1080, 2340],
            "nav_mode": "swipe",
            "apps": {},
            "aliases": ["android 1", "android_primary", "主力手机", "安卓手机", "手机1", "手机"],
        },
        "android_secondary": {
            "name": "备用 Android",
            "backend": "android_adb",
            "serial": "",
            "wifi_hosts": [],
            "model": "",
            "screen_size": [1080, 1920],
            "nav_mode": "swipe",
            "apps": {},
            "aliases": ["android 2", "android_secondary", "备用手机", "手机2"],
        },
        "iphone": {
            "name": "iPhone",
            "backend": "iphone_mirroring",
            "app_name": "iPhone Mirroring",
            "bundle_id": "com.apple.ScreenContinuity",
            "aliases": ["iphone", "苹果手机", "iphone镜像", "手机镜像"],
        },
    },
    "computers": {
        "local_mac": {
            "name": "本机 Mac",
            "backend": "local",
            "volume_display": "",
            "aliases": ["local mac", "local_mac", "本机电脑", "本机mac", "本机"],
        },
        "remote_mac": {
            "name": "远程 Mac",
            "backend": "ssh",
            "ssh_host": "",
            "host_key_alias": "",
            "brightness_display": "Built-in Display",
            "aliases": ["remote mac", "remote_mac", "远程电脑", "远程mac", "笔记本"],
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


def pulses_to_broadlink_packet(pulses_us: list[int], repeat: int = 0) -> bytes:
    """Encode microsecond IR pulse/space durations into a BroadLink 0x26 packet."""
    body = bytearray()
    for us in pulses_us:
        ticks = max(1, round(int(us) * 269 / 8192))
        if ticks > 255:
            body.extend((0x00, (ticks >> 8) & 0xFF, ticks & 0xFF))
        else:
            body.append(ticks)
    body.extend((0x0D, 0x05))
    header = bytearray([0x26, repeat & 0xFF]) + len(body).to_bytes(2, "little")
    return bytes(header + body)


class DeviceError(Exception):
    def __init__(self, speech: str):
        super().__init__(speech)
        self.speech = speech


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


_VoiceCommand = tuple[str, str, dict[str, Any]]


@dataclass
class _VoiceParseState:
    strict: bool
    unmatched: list[str] = field(default_factory=list)
    questions: int = 0
    declined: int = 0
    unresolved_refusal: bool = False
    display_fragment: bool = False
    rejection: str | None = None
    previous_device: str | None = None

    def needs_device_name(self, target: str) -> bool:
        return bool(self.previous_device and self.previous_device != target)


class HomeDevicesController:
    def __init__(
        self,
        config_path: Path = DEFAULT_CONFIG_PATH,
        state_path: Path = DEFAULT_STATE_PATH,
        run: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd_default,
        port_open: Callable[[str, int, float], bool] = _port_open_default,
        mijia_runner: Callable[[dict[str, Any], str, dict[str, Any]], dict[str, Any]] | None = None,
        broadlink_runner: Callable[[dict[str, Any], list[int], str], dict[str, Any]] | None = None,
        sleep: Callable[[float], None] = time.sleep,
        captures_dir: Path | None = None,
    ):
        self.config_path = config_path
        self.state_path = state_path
        self._loaded_state_snapshot: dict[str, Any] = {"displays": {}, "ac": {}, "tv": {}, "phone_nav_mode": {}}
        self.run = run
        self.port_open = port_open
        self.mijia_runner = mijia_runner
        self.broadlink_runner = broadlink_runner
        self.sleep = sleep
        self.config = self._load_or_init_config()
        self.state = self._load_state()
        self.android_backend = AndroidPhoneBackend(
            run=run,
            port_open=port_open,
            sleep=sleep,
            captures_dir=captures_dir or (state_path.parent / "captures"),
        )
        self.mac_backend = MacComputerBackend(
            run=run,
            sleep=sleep,
            captures_dir=captures_dir or (state_path.parent / "captures"),
        )
        self.iphone_backend = IPhoneMirrorBackend(run=run, sleep=sleep)

    @staticmethod
    def _validate_private_path(path: Path, *, is_dir: bool, label: str) -> None:
        if path.is_symlink():
            raise DeviceError(f"{label}不能是软链接")
        if not path.exists():
            return
        st = path.lstat()
        if stat.S_ISLNK(st.st_mode):
            raise DeviceError(f"{label}不能是软链接")
        if is_dir and not stat.S_ISDIR(st.st_mode):
            raise DeviceError(f"{label}必须是目录")
        if not is_dir and not stat.S_ISREG(st.st_mode):
            raise DeviceError(f"{label}必须是普通文件")
        if st.st_uid != os.getuid():
            raise DeviceError(f"{label}归属权限异常")
        if (st.st_mode & 0o077) != 0:
            raise DeviceError(f"{label}权限过宽，请设为仅本人可读写（0600/0700）")

    def _load_or_init_config(self) -> dict[str, Any]:
        parent = self.config_path.parent
        self._validate_private_path(parent, is_dir=True, label="设备配置目录")
        if self.config_path.is_symlink():
            raise DeviceError("设备配置文件不能是软链接")
        if not self.config_path.exists():
            parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            os.chmod(parent, 0o700)
            fd = os.open(self.config_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(DEFAULT_CONFIG, fh, ensure_ascii=False, indent=2)
            return copy.deepcopy(DEFAULT_CONFIG)
        self._validate_private_path(self.config_path, is_dir=False, label="设备配置文件")
        raw = json.loads(self.config_path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return copy.deepcopy(DEFAULT_CONFIG)
        merged = _deep_merge(DEFAULT_CONFIG, raw)
        # Keep displays.remote_mac and computers.remote_mac SSH host/alias synchronized when either is customized, and reject conflicts.
        raw_disp_remote = (raw.get("displays") or {}).get("remote_mac") if isinstance(raw.get("displays"), dict) else None
        raw_comp_remote = (raw.get("computers") or {}).get("remote_mac") if isinstance(raw.get("computers"), dict) else None
        disp_remote = (merged.get("displays") or {}).get("remote_mac")
        comp_remote = (merged.get("computers") or {}).get("remote_mac")
        if isinstance(disp_remote, dict) and isinstance(comp_remote, dict):
            for field in ("ssh_host", "host_key_alias"):
                val_comp = str(raw_comp_remote.get(field) or "").strip() if isinstance(raw_comp_remote, dict) else ""
                val_disp = str(raw_disp_remote.get(field) or "").strip() if isinstance(raw_disp_remote, dict) else ""
                if val_comp and val_disp and val_comp != val_disp:
                    raise DeviceError("远程 Mac SSH 配置存在冲突，请保持 displays.remote_mac 与 computers.remote_mac 一致")
                if val_comp and not val_disp:
                    disp_remote[field] = val_comp
                elif val_disp and not val_comp:
                    comp_remote[field] = val_disp
        return merged

    def _load_state(self) -> dict[str, Any]:
        default_state: dict[str, Any] = {"displays": {}, "ac": {}, "tv": {}, "phone_nav_mode": {}}
        self._validate_private_path(self.state_path.parent, is_dir=True, label="状态目录")
        self._validate_private_path(self.state_path, is_dir=False, label="状态文件")
        if not self.state_path.exists():
            self._loaded_state_snapshot = copy.deepcopy(default_state)
            return default_state
        try:
            data = json.loads(self.state_path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                data.setdefault("displays", {})
                data.setdefault("ac", {})
                data.setdefault("tv", {})
                data.setdefault("phone_nav_mode", {})
                self._loaded_state_snapshot = copy.deepcopy(data)
                return data
        except (OSError, ValueError):
            pass
        self._loaded_state_snapshot = copy.deepcopy(default_state)
        return default_state

    def _save_state(self) -> None:
        self.state_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self._validate_private_path(self.state_path.parent, is_dir=True, label="状态目录")
        if self.state_path.is_symlink():
            raise DeviceError("状态文件不能是软链接")
        lock_path = self.state_path.with_suffix(".state.lock")
        if lock_path.is_symlink():
            raise DeviceError("状态锁文件不能是软链接")
        lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            self._validate_private_path(self.state_path, is_dir=False, label="状态文件")
            merged: dict[str, Any] = {"displays": {}, "ac": {}, "tv": {}, "phone_nav_mode": {}}
            if self.state_path.exists():
                try:
                    on_disk = json.loads(self.state_path.read_text(encoding="utf-8"))
                    if isinstance(on_disk, dict):
                        merged.update(on_disk)
                except (OSError, ValueError):
                    pass
            snap = self._loaded_state_snapshot or {}
            for k, val in self.state.items():
                old_val = snap.get(k)
                if val == old_val:
                    if k not in merged:
                        merged[k] = copy.deepcopy(val)
                    continue
                if isinstance(val, dict) and isinstance(merged.get(k), dict):
                    old_dict = old_val if isinstance(old_val, dict) else {}
                    for sk, sv in val.items():
                        if sv != old_dict.get(sk):
                            merged[k][sk] = copy.deepcopy(sv)
                    for removed_k in set(old_dict) - set(val):
                        merged[k].pop(removed_k, None)
                else:
                    merged[k] = copy.deepcopy(val)
            tmp_path: str | None = None
            try:
                with tempfile.NamedTemporaryFile(
                    mode="w",
                    encoding="utf-8",
                    dir=self.state_path.parent,
                    prefix=f".{self.state_path.stem}-",
                    suffix=".tmp",
                    delete=False,
                ) as fh:
                    tmp_path = fh.name
                    json.dump(merged, fh, ensure_ascii=False, indent=2)
                os.chmod(tmp_path, 0o600)
                os.replace(tmp_path, self.state_path)
            except BaseException:
                if tmp_path:
                    try:
                        os.unlink(tmp_path)
                    except OSError:
                        pass
                raise
            self.state = merged
            self._loaded_state_snapshot = copy.deepcopy(merged)
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)

    @contextlib.contextmanager
    def _adb_lock(self):
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        lock_path = self.state_path.with_suffix(".adb.lock")
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            finally:
                os.close(fd)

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
            return {"connected": False, "installed": False, "has_ir": False}
        pkg_code, pkg_out = self._cmd([ADB_BIN, "-s", serial, "shell", "pm", "path", IR_PACKAGE], timeout=4.0)
        if pkg_code != 0 or "package:" not in pkg_out:
            return {"connected": True, "installed": False, "has_ir": False}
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
        res = self._handle_display_impl(target, op, value=value)
        if res.get("ok") and op in ("on", "off"):
            self.state["last_display_op"] = {"op": op, "ts": time.time()}
            self._save_state()
        return res

    def _handle_display_impl(self, target: str, op: str, value: int | None = None) -> dict[str, Any]:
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

    # --- Android Mi Remote UI Bridge (com.duokan.phone.remotecontroller) ---

    MIREMOTE_LIST_ACTIVITY = (
        "com.duokan.phone.remotecontroller/com.xiaomi.mitv.phone.remotecontroller.HoriWidgetMainActivityV2"
    )
    MIREMOTE_RES_PREFIX = "com.duokan.phone.remotecontroller:id/"

    def _android_serial_required(self) -> str:
        serial = str(self.config.get("android_ir_serial") or "").strip()
        if not serial:
            raise DeviceError("未配置 Android 设备 ADB 序列号（devices.json -> android_ir_serial）")
        return serial

    def _adb_miremote_dump(self, serial: str) -> ET.Element:
        dump_cmd = (
            "uiautomator dump /sdcard/vr_ui_tmp.xml >/dev/null 2>&1 && "
            "cat /sdcard/vr_ui_tmp.xml; rm -f /sdcard/vr_ui_tmp.xml"
        )
        code, out = self._cmd([ADB_BIN, "-s", serial, "shell", dump_cmd], timeout=8.0)
        m = re.search(r"(<\?xml.*?</hierarchy>)", out, flags=re.DOTALL)
        if not m:
            raise DeviceError("手机万能遥控界面读取失败，请确认手机已解锁并保持 USB 连接")
        try:
            return ET.fromstring(m.group(1))
        except ET.ParseError as exc:
            raise DeviceError("手机界面结构解析失败") from exc

    @staticmethod
    def _parse_bounds_center(bounds: str) -> tuple[int, int] | None:
        m = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", bounds.strip())
        if not m:
            return None
        x1, y1, x2, y2 = (int(m.group(i)) for i in range(1, 5))
        return ((x1 + x2) // 2, (y1 + y2) // 2)

    @classmethod
    def _find_ui_node(
        cls,
        root: ET.Element,
        *,
        resource_id: str | None = None,
        text: str | None = None,
        desc: str | None = None,
    ) -> ET.Element | None:
        target_id = f"{cls.MIREMOTE_RES_PREFIX}{resource_id}" if (resource_id and ":" not in resource_id) else resource_id
        for node in root.iter("node"):
            if target_id and node.attrib.get("resource-id") != target_id:
                continue
            if text is not None and node.attrib.get("text", "") != text:
                continue
            if desc is not None and node.attrib.get("content-desc", "") != desc:
                continue
            return node
        if text is not None:
            for node in root.iter("node"):
                if text in node.attrib.get("text", ""):
                    return node
        return None

    def _tap_ui_node(
        self,
        serial: str,
        root: ET.Element,
        *,
        resource_id: str | None = None,
        text: str | None = None,
        desc: str | None = None,
        wait_after: float = 0.25,
    ) -> bool:
        node = self._find_ui_node(root, resource_id=resource_id, text=text, desc=desc)
        if node is None:
            return False
        center = self._parse_bounds_center(node.attrib.get("bounds", ""))
        if center is None:
            return False
        code, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "tap", str(center[0]), str(center[1])], timeout=4.0)
        if code != 0:
            raise DeviceError("手机模拟点击失败")
        if wait_after > 0:
            self.sleep(wait_after)
        return True

    def _cache_miremote_panel_buttons(self, remote_name: str, root: ET.Element) -> None:
        cache = self.state.setdefault("miremote_buttons", {})
        entry: dict[str, list[int]] = {}
        for node in root.iter("node"):
            rid = node.attrib.get("resource-id", "")
            if not rid.startswith(self.MIREMOTE_RES_PREFIX):
                continue
            center = self._parse_bounds_center(node.attrib.get("bounds", ""))
            if center is not None:
                entry[rid.removeprefix(self.MIREMOTE_RES_PREFIX)] = [center[0], center[1]]
        if entry:
            cache[remote_name] = entry
        self.state["last_miremote_panel"] = remote_name

    def _fast_tap_cached_miremote(self, remote_name: str, *, button_id: str, activity_hint: str) -> bool:
        if self.state.get("last_miremote_panel") != remote_name:
            return False
        coords = (self.state.get("miremote_buttons") or {}).get(remote_name, {}).get(button_id)
        if not isinstance(coords, list) or len(coords) != 2:
            return False
        serial = self._android_serial_required()
        self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"], timeout=4.0)
        code, act_out = self._cmd([ADB_BIN, "-s", serial, "shell", "dumpsys", "activity", "activities"], timeout=4.0)
        resumed = next((line for line in act_out.splitlines() if "ResumedActivity" in line), "") if code == 0 else ""
        if "com.duokan.phone.remotecontroller" not in resumed or activity_hint not in resumed:
            return False
        tap_code, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "tap", str(int(coords[0])), str(int(coords[1]))], timeout=4.0)
        return tap_code == 0

    def _open_miremote_panel(self, remote_name: str, *, expected_button_id: str) -> tuple[str, ET.Element]:
        serial = self._android_serial_required()
        self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"], timeout=4.0)

        code, act_out = self._cmd(
            [ADB_BIN, "-s", serial, "shell", "dumpsys", "activity", "activities"],
            timeout=5.0,
        )
        resumed = ""
        for line in act_out.splitlines():
            if "ResumedActivity" in line:
                resumed = line
                break

        if "com.duokan.phone.remotecontroller" in resumed and "HoriWidgetMainActivityV2" not in resumed:
            root = self._adb_miremote_dump(serial)
            title_node = self._find_ui_node(root, resource_id="tv_title")
            btn_node = self._find_ui_node(root, resource_id=expected_button_id)
            if title_node is not None and btn_node is not None and remote_name in title_node.attrib.get("text", ""):
                self._cache_miremote_panel_buttons(remote_name, root)
                return serial, root

        launch_code, _ = self._cmd(
            [ADB_BIN, "-s", serial, "shell", "am", "start", "-W", "-n", self.MIREMOTE_LIST_ACTIVITY],
            timeout=6.0,
        )
        if launch_code != 0:
            raise DeviceError("无法打开手机上的万能遥控 App")
        self.sleep(0.5)
        list_root = self._adb_miremote_dump(serial)
        if not self._tap_ui_node(serial, list_root, text=remote_name, wait_after=0.75):
            raise DeviceError(f"在手机万能遥控里未找到「{remote_name}」")
        panel_root = self._adb_miremote_dump(serial)
        if self._find_ui_node(panel_root, resource_id=expected_button_id) is None:
            raise DeviceError(f"打开「{remote_name}」面板失败，请检查手机屏幕是否已解锁")
        self._cache_miremote_panel_buttons(remote_name, panel_root)
        return serial, panel_root

    @classmethod
    def _read_ac_ui_state(cls, root: ET.Element) -> dict[str, Any]:
        pwr_node = cls._find_ui_node(root, resource_id="ac_command_power")
        pwr_desc = pwr_node.attrib.get("content-desc", "") if pwr_node is not None else ""
        deg_node = cls._find_ui_node(root, resource_id="ac_state_degree")
        mode_node = cls._find_ui_node(root, resource_id="ac_state_model")
        fan_node = cls._find_ui_node(root, resource_id="ac_state_wind_speed")
        sweep_node = cls._find_ui_node(root, resource_id="ac_state_sweep_wind")
        if "打开" in pwr_desc:
            is_on = True
        elif "关闭" in pwr_desc:
            is_on = False
        else:
            is_on = deg_node is not None and bool(deg_node.attrib.get("text", "").strip())
        deg_txt = deg_node.attrib.get("text", "").strip() if deg_node is not None else ""
        temp_val = int(deg_txt) if deg_txt.isdigit() else None
        return {
            "power": is_on,
            "mode_text": mode_node.attrib.get("text", "").strip() if mode_node is not None else "",
            "temp": temp_val,
            "fan_text": fan_node.attrib.get("text", "").strip() if fan_node is not None else "",
            "sweep_text": sweep_node.attrib.get("text", "").strip() if sweep_node is not None else "",
        }

    def _capture_ir_bridge_foreground_component(self, serial: str) -> str | None:
        code, act_out = self._cmd([ADB_BIN, "-s", serial, "shell", "dumpsys", "activity", "activities"], timeout=4.0)
        if code != 0:
            return None
        m = re.search(r"ResumedActivity:.*?u\d+\s+([A-Za-z0-9._]+)/([A-Za-z0-9._$]+)", act_out)
        if not m:
            return None
        pkg, act = m.group(1), m.group(2)
        if pkg in ("com.duokan.phone.remotecontroller", "com.huawei.android.launcher", "com.android.systemui"):
            return None
        return f"{pkg}/{act}"

    def _restore_ir_bridge_foreground_component(self, serial: str, component: str | None) -> bool:
        if not component:
            return False
        try:
            self.sleep(0.25)
            code, _ = self._cmd(
                [ADB_BIN, "-s", serial, "shell", "am", "start", "-f", "0x10020000", "-n", component],
                timeout=4.0,
            )
            return code == 0
        except DeviceError:
            return False

    def _miremote_control_ac(
        self,
        ac_cfg: dict[str, Any],
        op: str,
        *,
        mode: str | None = None,
        temp: int | None = None,
        fan: str | None = None,
        swing: str | None = None,
    ) -> dict[str, Any]:
        remote_name = str(ac_cfg.get("miremote_name") or ac_cfg["name"])
        dev_name = str(ac_cfg["name"])
        with self._adb_lock():
            if op in ("temp_up", "temp_down") and fan is None and swing is None and mode is None:
                fast_btn = "ac_command_heat_up" if op == "temp_up" else "ac_command_heat_down"
                if self._fast_tap_cached_miremote(remote_name, button_id=fast_btn, activity_hint="ACRCActivity"):
                    verb = "升温 +1°C" if op == "temp_up" else "降温 -1°C"
                    return {"ok": True, "speech": f"❄️ {dev_name}：{verb}", "state": {"power": True}}
            prev_serial = self._android_serial_required()
            prev_component = self._capture_ir_bridge_foreground_component(prev_serial)
            try:
                serial, root = self._open_miremote_panel(remote_name, expected_button_id="ac_command_power")
                ui = self._read_ac_ui_state(root)

                if op == "toggle":
                    if not self._tap_ui_node(serial, root, resource_id="ac_command_power", wait_after=0.45):
                        raise DeviceError(f"{dev_name} 电源按钮未响应")
                    root = self._adb_miremote_dump(serial)
                    ui = self._read_ac_ui_state(root)
                    if not ui["power"]:
                        return {"ok": True, "speech": f"❄️ {dev_name}：已关机", "state": ui}
                    return {
                        "ok": True,
                        "speech": f"❄️ {dev_name}：已开机（{ui['mode_text'] or '制冷'} {ui['temp'] or 26}°C）",
                        "state": ui,
                    }

                if op == "off":
                    if ui["power"]:
                        self._tap_ui_node(serial, root, resource_id="ac_command_power", wait_after=0.35)
                    else:
                        self._tap_ui_node(serial, root, resource_id="ac_command_power", wait_after=0.35)
                        self._tap_ui_node(serial, root, resource_id="ac_command_power", wait_after=0.35)
                    return {"ok": True, "speech": f"❄️ {dev_name}：已关机", "state": {"power": False}}

                if not ui["power"]:
                    if not self._tap_ui_node(serial, root, resource_id="ac_command_power", wait_after=0.45):
                        raise DeviceError(f"{dev_name} 开机失败")
                    root = self._adb_miremote_dump(serial)
                    ui = self._read_ac_ui_state(root)

                if mode is not None:
                    want_label = _mode_label(mode)
                    for _ in range(5):
                        if ui["mode_text"] == want_label:
                            break
                        if not self._tap_ui_node(serial, root, resource_id="ac_command_model", wait_after=0.30):
                            break
                        root = self._adb_miremote_dump(serial)
                        ui = self._read_ac_ui_state(root)

                if op == "temp_up":
                    self._tap_ui_node(serial, root, resource_id="ac_command_heat_up", wait_after=0.25)
                    root = self._adb_miremote_dump(serial)
                    ui = self._read_ac_ui_state(root)
                elif op == "temp_down":
                    self._tap_ui_node(serial, root, resource_id="ac_command_heat_down", wait_after=0.25)
                    root = self._adb_miremote_dump(serial)
                    ui = self._read_ac_ui_state(root)
                elif temp is not None:
                    cur_t = ui["temp"]
                    if cur_t is not None:
                        delta = max(-16, min(16, int(temp) - cur_t))
                        btn_id = "ac_command_heat_up" if delta > 0 else "ac_command_heat_down"
                        for _ in range(abs(delta)):
                            self._tap_ui_node(serial, root, resource_id=btn_id, wait_after=0.14)
                        if delta != 0:
                            self.sleep(0.20)
                            root = self._adb_miremote_dump(serial)
                            ui = self._read_ac_ui_state(root)

                if fan is not None:
                    fan_map = {"auto": "自动", "low": "低", "medium": "中", "high": "高"}
                    if fan == "cycle" or fan not in fan_map:
                        self._tap_ui_node(serial, root, resource_id="ac_command_wind_speed", wait_after=0.30)
                        root = self._adb_miremote_dump(serial)
                        ui = self._read_ac_ui_state(root)
                    else:
                        want_fan = fan_map[fan]
                        for _ in range(4):
                            if want_fan in ui["fan_text"]:
                                break
                            if not self._tap_ui_node(serial, root, resource_id="ac_command_wind_speed", wait_after=0.30):
                                break
                            root = self._adb_miremote_dump(serial)
                            ui = self._read_ac_ui_state(root)

                if swing is not None:
                    if swing == "direct":
                        self._tap_ui_node(serial, root, resource_id="ac_command_wind_direct", wait_after=0.30)
                    elif swing == "off":
                        if any(k in ui["sweep_text"] for k in ("扫风", "上下", "左右")):
                            self._tap_ui_node(serial, root, resource_id="ac_command_sweep_wind", wait_after=0.30)
                    else:
                        self._tap_ui_node(serial, root, resource_id="ac_command_sweep_wind", wait_after=0.30)
                    root = self._adb_miremote_dump(serial)
                    ui = self._read_ac_ui_state(root)

                parts = [p for p in [ui["mode_text"], f"{ui['temp']}°C" if ui["temp"] else "", ui["fan_text"], ui["sweep_text"]] if p]
                summary = " · ".join(parts) if parts else "已调节"
                return {"ok": True, "speech": f"❄️ {dev_name}：{summary}", "state": ui}
            finally:
                self._restore_ir_bridge_foreground_component(prev_serial, prev_component)

    def _miremote_control_tv(self, remote_name: str, op: str) -> dict[str, Any]:
        btn_map = {
            "on": ("btn_power", 1, "已发送电视开机信号"),
            "off": ("btn_power", 1, "已发送电视关机信号"),
            "power": ("btn_power", 1, "已切换电视电源"),
            "volume_up": ("btn_volume_up", 3, "电视音量已调大"),
            "volume_down": ("btn_volume_down", 3, "电视音量已调小"),
            "mute": ("btn_mute", 1, "已切换电视静音"),
            "unmute": ("btn_volume_up", 1, "已恢复电视声音"),
            "home": ("btn_home", 1, "电视已返回主页"),
            "back": ("btn_back", 1, "电视已返回"),
            "menu": ("btn_menu", 1, "已打开电视菜单"),
            "source": ("btn_source", 1, "已切换电视输入源"),
            "ok": ("btn_ok", 1, "已确认"),
            "up": ("btn_dpad_up", 1, "上"),
            "down": ("btn_dpad_down", 1, "下"),
            "left": ("btn_dpad_left", 1, "左"),
            "right": ("btn_dpad_right", 1, "右"),
        }
        if op not in btn_map:
            raise DeviceError(f"电视遥控暂不支持：{op}")
        btn_id, repeat, speech = btn_map[op]
        with self._adb_lock():
            if repeat == 1 and self._fast_tap_cached_miremote(remote_name, button_id=btn_id, activity_hint="TVStbActivity"):
                return {"ok": True, "speech": f"📺 {speech}（万能遥控）"}
            prev_serial = self._android_serial_required()
            prev_component = self._capture_ir_bridge_foreground_component(prev_serial)
            try:
                serial, root = self._open_miremote_panel(remote_name, expected_button_id="btn_power")
                for _ in range(repeat):
                    if not self._tap_ui_node(serial, root, resource_id=btn_id, wait_after=0.18):
                        raise DeviceError(f"电视遥控未找到按钮：{btn_id}")
                return {"ok": True, "speech": f"📺 {speech}（万能遥控）"}
            finally:
                self._restore_ir_bridge_foreground_component(prev_serial, prev_component)

    # --- Smart TV (ADB + Android Mi Remote + Android IR) ---

    def _adb_tv_serial(self, deadline_seconds: float = 3.0) -> str | None:
        tv_cfg = self.config["tv"]
        primary_subnet = str(tv_cfg.get("subnet") or "").strip()
        raw_subnets = tv_cfg.get("subnets")
        subnets: list[str] = []
        for s in ([primary_subnet] + (list(raw_subnets) if isinstance(raw_subnets, list) else [])):
            ss = str(s or "").strip()
            if ss and ss not in subnets:
                subnets.append(ss)
        port = int(tv_cfg.get("port") or 5555)
        model = str(tv_cfg.get("model") or "").strip()
        if not model or not subnets:
            return None

        cached = str(self.state["tv"].get("serial") or "")
        candidates: list[str] = []
        if cached and ":" in cached:
            host = cached.split(":", 1)[0]
            try:
                addr = ipaddress.IPv4Address(host)
                in_subnet = addr.exploded.rsplit(".", 1)[0] in subnets
            except ValueError:
                in_subnet = False
            if in_subnet and self.port_open(host, port, 0.3):
                candidates.append(host)
        if not candidates:
            hosts = [f"{sub}.{i}" for sub in subnets for i in range(2, 255)]
            shutdown_token = current_shutdown_token()
            pool = concurrent.futures.ThreadPoolExecutor(max_workers=64)
            try:
                futs = [pool.submit(_run_with_shutdown_token, shutdown_token, self.port_open, h, port, 0.25) for h in hosts]
                candidates = [h for h, fut in zip(hosts, futs) if fut.result()]
            except BaseException:
                _shutdown_pool(pool, cancel_futures=True)
                raise
            else:
                _shutdown_pool(pool)
        if not candidates:
            return None

        deadline = time.monotonic() + deadline_seconds
        adb_ports: list[int | None] = [self.state["tv"].get("adb_port") or None, 5039]
        for host in candidates:
            if time.monotonic() >= deadline:
                break
            serial = f"{host}:{port}"
            for adb_port in adb_ports:
                prefix = [ADB_BIN] if adb_port is None else [ADB_BIN, "-P", str(int(adb_port))]
                code, out = self._cmd([*prefix, "connect", serial], timeout=2.5)
                if code != 0 or "connected to" not in out:
                    continue
                code, m_out = self._cmd([*prefix, "-s", serial, "shell", "getprop", "ro.product.model"], timeout=2.5)
                if code == 0 and m_out.strip() == model:
                    self.state["tv"]["serial"] = serial
                    self.state["tv"]["adb_port"] = adb_port
                    self._save_state()
                    return serial
        return None

    def _tv_adb_prefix(self) -> list[str]:
        adb_port = self.state["tv"].get("adb_port")
        return [ADB_BIN] if not adb_port else [ADB_BIN, "-P", str(int(adb_port))]

    def _tv_adb_key(self, serial: str, *keycodes: int) -> None:
        code, _ = self._cmd([*self._tv_adb_prefix(), "-s", serial, "shell", "input", "keyevent", *[str(int(k)) for k in keycodes]], timeout=4.0)
        if code != 0:
            self.state["tv"]["serial"] = ""
            self._save_state()
            raise DeviceError("智能电视 ADB 指令失败")

    def _tv_awake(self, serial: str) -> bool | None:
        code, out = self._cmd([*self._tv_adb_prefix(), "-s", serial, "shell", "dumpsys", "power"], timeout=3.0)
        if code != 0:
            return None
        m = re.search(r"mWakefulness=(\w+)", out)
        return (m.group(1) == "Awake") if m else None

    def handle_tv(self, op: str) -> dict[str, Any]:
        tv_cfg = self.config["tv"]
        miremote_name = str(tv_cfg.get("miremote_name") or "").strip()
        ir_backend = str(tv_cfg.get("ir_backend") or "").lower()

        if op == "power":
            serial = self._adb_tv_serial(deadline_seconds=1.5)
            if serial:
                awake = self._tv_awake(serial)
                self._tv_adb_key(serial, 223 if awake else 224)
                return {"ok": True, "speech": "📺 智能电视已关机" if awake else "📺 已唤醒智能电视"}
            if ir_backend == "android_miremote" and miremote_name and self.config.get("android_ir_serial"):
                return self._miremote_control_tv(miremote_name, "power")
            if tv_cfg.get("ir_wake", True):
                freq, pattern = encode_xiaomi_tv_ir("power")
                self.transmit_android_ir(freq, pattern, "智能电视电源键")
                return {"ok": True, "speech": "📺 已发送电视电源红外信号"}
            if miremote_name and self.config.get("android_ir_serial"):
                return self._miremote_control_tv(miremote_name, "power")
            raise DeviceError("智能电视未响应且未配置红外唤醒")

        if op == "on":
            serial = self._adb_tv_serial(deadline_seconds=2.5)
            if serial:
                awake = self._tv_awake(serial)
                if awake is True:
                    return {"ok": True, "speech": "📺 智能电视已经是开启状态"}
                self._tv_adb_key(serial, 224)
                return {"ok": True, "speech": "📺 已通过 ADB 唤醒智能电视"}
            if ir_backend == "android_miremote" and miremote_name and self.config.get("android_ir_serial"):
                return self._miremote_control_tv(miremote_name, "on")
            if tv_cfg.get("ir_wake", True):
                freq, pattern = encode_xiaomi_tv_ir("power")
                self.transmit_android_ir(freq, pattern, "智能电视开机")
                return {"ok": True, "speech": "📺 已通过红外发送电视开机信号"}
            if miremote_name and self.config.get("android_ir_serial"):
                return self._miremote_control_tv(miremote_name, "on")
            raise DeviceError("智能电视离线且未开启红外开机")

        if op == "off":
            serial = self._adb_tv_serial(deadline_seconds=2.5)
            if serial:
                if self._tv_awake(serial) is False:
                    return {"ok": True, "speech": "📺 智能电视已处于待机"}
                self._tv_adb_key(serial, 223)
                return {"ok": True, "speech": "📺 智能电视已关机"}
            if ir_backend == "android_miremote" and miremote_name and self.config.get("android_ir_serial"):
                return self._miremote_control_tv(miremote_name, "off")
            if tv_cfg.get("ir_wake", True):
                freq, pattern = encode_xiaomi_tv_ir("power")
                self.transmit_android_ir(freq, pattern, "智能电视电源键")
                return {"ok": True, "speech": "📺 电视未连 Wi-Fi，已发送红外电源键"}
            if miremote_name and self.config.get("android_ir_serial"):
                return self._miremote_control_tv(miremote_name, "off")
            raise DeviceError("智能电视未响应，可能已关机")

        serial = self._adb_tv_serial(deadline_seconds=2.5)
        if not serial:
            if miremote_name and op in ("volume_up", "volume_down", "mute", "unmute", "home", "back", "menu", "source", "ok", "up", "down", "left", "right"):
                return self._miremote_control_tv(miremote_name, op)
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
        if op == "unmute":
            self._tv_adb_key(serial, 24)
            return {"ok": True, "speech": "📺 电视已恢复声音"}
        if op == "home":
            self._cmd([*self._tv_adb_prefix(), "-s", serial, "shell", "am", "force-stop", "com.limelight.unofficial"], timeout=4.0)
            self._tv_adb_key(serial, 3)
            return {"ok": True, "speech": "📺 电视已退出投屏回主页"}
        if op == "source":
            self._tv_adb_key(serial, 178)
            return {"ok": True, "speech": "📺 已切换电视输入源"}
        if op == "menu":
            self._tv_adb_key(serial, 82)
            return {"ok": True, "speech": "📺 已打开电视菜单"}
        if op in ("stream_primary", "stream_secondary"):
            target = "primary" if op == "stream_primary" else "secondary"
            name = str(tv_cfg["streams"][target])
            app = str(tv_cfg.get("stream_app") or "Desktop")
            self._tv_adb_key(serial, 224)
            self._cmd([*self._tv_adb_prefix(), "-s", serial, "shell", "am", "force-stop", "com.limelight.unofficial"], timeout=4.0)
            code, _ = self._cmd(
                [*self._tv_adb_prefix(), "-s", serial, "shell", "am", "start", "-n", MOONLIGHT_TRAMPOLINE, "--es", "Name", name, "--es", "AppName", app],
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

    def handle_ac(
        self,
        ac_id: str,
        op: str,
        mode: str | None = None,
        temp: int | None = None,
        fan: str | None = None,
        swing: str | None = None,
    ) -> dict[str, Any]:
        if ac_id == "ac_all":
            if op != "off" and op != "on":
                raise DeviceError("全部空调暂支持一键开机或一键关机")
            results = []
            for key in self.config["air_conditioners"]:
                res = self.handle_ac(key, op, mode=mode, temp=temp, fan=fan, swing=swing)
                results.append(res)
                self.sleep(0.25)
            verb = "关闭" if op == "off" else "开启"
            return {"ok": True, "speech": f"❄️ 已向 {len(results)} 台空调发送{verb}指令"}

        acs = self.config["air_conditioners"]
        if ac_id not in acs:
            raise DeviceError(f"未找到空调配置：{ac_id}")
        ac_cfg = acs[ac_id]
        brand = str(ac_cfg.get("brand") or "").lower()
        name = str(ac_cfg["name"])
        max_temp = 32 if brand == "aux" else 30

        cur_state = self.state["ac"].get(ac_id, {})
        cur_mode = str(mode or cur_state.get("mode") or ac_cfg.get("default_mode") or "cool")
        cur_temp = int(cur_state.get("temp") or ac_cfg.get("default_temp") or 26)

        if op == "off":
            power = False
        elif op == "toggle":
            power = not bool(cur_state.get("power", False))
        elif op in ("on", "fan_speed", "swing"):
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

        if op not in ("off", "toggle") and temp is not None:
            cur_temp = max(16, min(max_temp, int(temp)))

        backend = str(ac_cfg.get("backend") or "android_ir").lower()
        requested_mode = mode or (op if op in ("cool", "heat", "auto", "dry", "fan") else None)
        if backend == "android_miremote":
            res = self._miremote_control_ac(ac_cfg, op, mode=requested_mode, temp=temp, fan=fan, swing=swing)
            st = res.get("state") or {}
            self.state["ac"][ac_id] = {
                "power": bool(st.get("power", power)),
                "mode": requested_mode or cur_mode,
                "temp": st.get("temp") or cur_temp,
            }
            self.state["last_ac"] = ac_id
            self._save_state()
            return res

        if backend == "mijia":
            res = self._mijia_control_ac(ac_cfg, op, {"power": power, "mode": cur_mode, "temp": cur_temp})
            self.state["ac"][ac_id] = {"power": power, "mode": cur_mode, "temp": cur_temp}
            self.state["last_ac"] = ac_id
            self._save_state()
            return res

        if brand == "aux":
            freq, pattern = encode_aux_ac_ir(power=power, mode=cur_mode, temp=cur_temp)
        elif brand == "panasonic":
            ir_model = str(ac_cfg.get("ir_model") or "dke")
            freq, pattern = encode_panasonic_ac_ir(power=power, mode=cur_mode, temp=cur_temp, model=ir_model)
        else:
            raise DeviceError(f"不支持的空调品牌协议：{brand}")

        if backend == "broadlink":
            res = self._broadlink_send_ir(
                ac_cfg,
                pattern,
                name,
                speech=(f"❄️ 已通过 Wi-Fi 红外发送：{name} 关机" if not power else f"❄️ 已通过 Wi-Fi 红外发送：{name} {_mode_label(cur_mode)} {cur_temp}°C"),
            )
            self.state["ac"][ac_id] = {"power": power, "mode": cur_mode, "temp": cur_temp}
            self.state["last_ac"] = ac_id
            self._save_state()
            return res

        self.transmit_android_ir(freq, pattern, name)
        self.state["ac"][ac_id] = {"power": power, "mode": cur_mode, "temp": cur_temp}
        self.state["last_ac"] = ac_id
        self._save_state()
        if not power:
            return {"ok": True, "speech": f"❄️ 已发送红外：{name} 关机"}
        return {"ok": True, "speech": f"❄️ 已发送红外：{name} {_mode_label(cur_mode)} {cur_temp}°C"}

    def _broadlink_send_ir(
        self,
        cfg: dict[str, Any],
        pulses: list[int],
        label: str,
        *,
        speech: str | None = None,
        packet: bytes | None = None,
    ) -> dict[str, Any]:
        if self.broadlink_runner is not None:
            res = self.broadlink_runner(cfg, pulses, label)
            if speech and "speech" not in res:
                res = {**res, "speech": speech}
            return res
        host = str(cfg.get("broadlink_host") or cfg.get("host") or "").strip()
        if not host or not SAFE_HOST_RE.fullmatch(host):
            raise DeviceError(f"{label} 未配置有效的 BroadLink 局域网 IP（broadlink_host）")
        try:
            import broadlink  # type: ignore
        except ImportError as exc:
            raise DeviceError("未安装 broadlink（运行 pip3 install broadlink 后即可本地 Wi-Fi 发红外）") from exc
        raw_pkt = packet if packet is not None else pulses_to_broadlink_packet(pulses)
        try:
            dev = broadlink.hello(host, timeout=3)
            dev.auth()
            dev.send_data(raw_pkt)
        except Exception as exc:
            raise DeviceError(f"{label} BroadLink 发送失败：{type(exc).__name__}") from exc
        return {"ok": True, "speech": speech or f"📡 {label} 已通过 BroadLink 发送"}

    # --- Generic Custom Devices Registry (HTTP Webhook / Raw IR / Android Mi Remote / BroadLink) ---

    def handle_custom_device(self, dev_id: str, op: str) -> dict[str, Any]:
        custom = self.config.get("custom_devices") or {}
        if dev_id not in custom:
            raise DeviceError(f"未找到自定义设备：{dev_id}")
        cfg = custom[dev_id]
        name = str(cfg.get("name") or dev_id)
        backend = str(cfg.get("backend") or "http_webhook").lower()
        actions = cfg.get("actions") or {}
        payload = actions.get(op)
        if not isinstance(payload, dict):
            raise DeviceError(f"{name} 未配置操作：{op}")

        if backend == "raw_ir":
            freq = int(payload.get("freq") or 38000)
            pattern = [int(x) for x in (payload.get("pattern") or [])]
            if not pattern:
                raise DeviceError(f"{name} 缺少红外 pattern")
            self.transmit_android_ir(freq, pattern, name)
            return {"ok": True, "speech": f"📡 {name}：{op}"}

        if backend == "android_miremote":
            remote_name = str(payload.get("remote_name") or cfg.get("miremote_name") or name)
            btn_id = payload.get("button_id")
            btn_text = payload.get("button_text")
            btn_desc = payload.get("button_desc")
            expected = str(btn_id or cfg.get("expected_button_id") or "btn_power")
            serial, root = self._open_miremote_panel(remote_name, expected_button_id=expected)
            if not self._tap_ui_node(serial, root, resource_id=btn_id, text=btn_text, desc=btn_desc, wait_after=0.25):
                raise DeviceError(f"{name} 找不到按钮：{btn_id or btn_text or btn_desc}")
            return {"ok": True, "speech": f"📱 {name}：{op}"}

        if backend in ("broadlink", "broadlink_ir"):
            merged_cfg = {**cfg, **payload}
            if payload.get("packet_b64"):
                pkt = base64.b64decode(str(payload["packet_b64"]))
                return self._broadlink_send_ir(merged_cfg, [], name, speech=payload.get("speech"), packet=pkt)
            pattern = [int(x) for x in (payload.get("pattern") or [])]
            if not pattern:
                raise DeviceError(f"{name} 缺少红外 pattern 或 packet_b64")
            return self._broadlink_send_ir(merged_cfg, pattern, name, speech=payload.get("speech"))

        if backend == "http_webhook":
            url = str(payload.get("url") or "").strip()
            parsed = urllib.parse.urlparse(url)
            if parsed.scheme not in ("http", "https") or not parsed.netloc:
                raise DeviceError(f"{name} 的 webhook URL 无效")
            method = str(payload.get("method") or "POST").upper()
            if method not in ("GET", "POST", "PUT"):
                raise DeviceError(f"不支持的 HTTP 方法：{method}")
            headers = {str(k): str(v) for k, v in (payload.get("headers") or {}).items()}
            body = payload.get("body")
            data = None
            if body is not None:
                data = json.dumps(body).encode("utf-8") if isinstance(body, (dict, list)) else str(body).encode("utf-8")
                headers.setdefault("Content-Type", "application/json")
            req = urllib.request.Request(url, data=data, headers=headers, method=method)
            try:
                with urllib.request.urlopen(req, timeout=5.0) as resp:
                    if not (200 <= resp.status < 300):
                        raise DeviceError(f"{name} HTTP 返回状态 {resp.status}")
            except (urllib.error.URLError, TimeoutError, OSError) as exc:
                raise DeviceError(f"{name} 网络请求失败：{type(exc).__name__}") from exc
            speech = str(payload.get("speech") or f"🏠 {name}：{op}")
            return {"ok": True, "speech": speech}

        raise DeviceError(f"{name} 不支持后端类型：{backend}")

    # --- Unified Action Dispatch & Voice Parser ---

    def _resolve_target_meta(self, target_id: str) -> dict[str, str]:
        tid = (target_id or "").strip().lower()
        if tid in ("", "local", "local_mac"):
            return {"id": "local", "name": "本机电脑", "kind": "local"}
        phones = self.config.get("phones") or {}
        if tid in phones:
            cfg = phones[tid]
            kind = "iphone" if str(cfg.get("backend") or "").lower() == "iphone_mirroring" else "android"
            return {"id": tid, "name": str(cfg.get("name") or tid), "kind": kind}
        computers = self.config.get("computers") or {}
        if tid in computers:
            cfg = computers[tid]
            if str(cfg.get("backend") or "local").lower() == "local":
                return {"id": "local", "name": str(cfg.get("name") or tid), "kind": "local"}
            return {"id": tid, "name": str(cfg.get("name") or tid), "kind": "mac"}
        raise DeviceError(f"未知遥控目标：{target_id}")

    def _handle_local_betterdisplay_volume(self, op: str, output_name: str | None = None) -> dict[str, Any]:
        if op not in ("volume_up", "volume_down", "mute", "mute_on", "unmute"):
            raise DeviceError(f"不支持的本机 BetterDisplay 音量操作：{op}")
        hint = (output_name or "").strip().lower()
        if not hint:
            raise DeviceError("无法识别当前音频输出名称，已取消 BetterDisplay 音量调节")
        computers = self.config.get("computers") or {}
        matches: list[tuple[str, str]] = []
        for comp_id, cfg in computers.items():
            if str(cfg.get("backend") or "local").lower() != "local":
                continue
            disp = self.mac_backend._bd_volume_display(cfg)
            if not disp:
                continue
            aliases = [disp.lower()]
            raw_aliases = cfg.get("volume_output_aliases")
            if isinstance(raw_aliases, list):
                for a in raw_aliases:
                    s = str(a or "").strip().lower()
                    if s:
                        aliases.append(s)
            if hint in aliases:
                matches.append((str(cfg.get("name") or comp_id), disp))
        if not matches:
            raise DeviceError(f"当前音频输出「{output_name}」未精确匹配本机配置的 BetterDisplay 显示器（volume_display）")
        if len(matches) > 1:
            raise DeviceError(f"当前音频输出「{output_name}」命中多个本机 BetterDisplay 配置，请检查 devices.json")
        chosen = matches[0]
        try:
            return self.mac_backend.execute_betterdisplay_volume(chosen[0], chosen[1], op)
        except FleetError as exc:
            raise DeviceError(exc.speech) from exc

    def execute_action(
        self,
        target: str,
        op: str,
        mode: str | None = None,
        temp: int | None = None,
        value: int | None = None,
        fan: str | None = None,
        swing: str | None = None,
        app: str | None = None,
        text: str | None = None,
        field: str | None = None,
        submit: bool = False,
    ) -> dict[str, Any]:
        if target == "__local_betterdisplay__":
            return self._handle_local_betterdisplay_volume(op, output_name=text)
        if target == "system" and op == "status":
            st = self.status()
            parts: list[str] = []
            for cid, cinfo in (st.get("computers") or {}).items():
                cname = str(cinfo.get("name") or cid)
                parts.append(f"{cname}{'在线' if cinfo.get('online') else '离线'}")
            for pid, pinfo in (st.get("phones") or {}).items():
                pname = str(pinfo.get("name") or pid)
                if pinfo.get("online"):
                    batt = f" {pinfo['battery']}%" if pinfo.get("battery") is not None else ""
                    parts.append(f"{pname}在线{batt}")
                else:
                    parts.append(f"{pname}离线")
            summary = "，".join(parts) if parts else "暂无已配置设备"
            return {"ok": True, "speech": f"设备状态：{summary}。", "status": st}
        if target == "control_target":
            if op != "switch":
                raise DeviceError(f"不支持目标操作：{op}")
            req_id = (text or app or "local").strip()
            meta = self._resolve_target_meta(req_id)
            if meta["kind"] == "local":
                return {"ok": True, "speech": "💻 已切回本机电脑遥控", "switch_target": meta}
            return {"ok": True, "speech": f"🎯 已切换遥控目标：{meta['name']}（长按 Back 退回电脑）", "switch_target": meta}
        if target == "power":
            default_ac = str(self.config.get("power_target") or next(iter(self.config["air_conditioners"]), "ac_aux"))
            if default_ac in self.config["air_conditioners"]:
                return self.handle_ac(default_ac, op, mode=mode, temp=temp, fan=fan, swing=swing)
            if default_ac == "tv":
                return self.handle_tv(op)
            if default_ac in (self.config.get("custom_devices") or {}):
                return self.handle_custom_device(default_ac, op)
            raise DeviceError(f"未知电源目标：{default_ac}")
        if target == "tv":
            return self.handle_tv(op)
        phones = self.config.get("phones") or {}
        if target in phones:
            cfg = phones[target]
            backend = str(cfg.get("backend") or "").lower()
            try:
                if backend == "iphone_mirroring":
                    return self.iphone_backend.execute(target, cfg, op, app=app, text=text)
                if backend == "android_adb":
                    res = self.android_backend.execute(
                        target, cfg, op, self.state, app=app, text=text, value=value
                    )
                    if res.pop("save_state", False):
                        self._save_state()
                    return res
                raise DeviceError(f"{cfg.get('name') or target} 不支持的手机后端：{backend or '未配置'}")
            except FleetError as exc:
                raise DeviceError(exc.speech) from exc
        if target == "remote_mac" and op in ("on", "off", "brightness"):
            return self.handle_display(target, op, value=value)
        computers = self.config.get("computers") or {}
        if target in computers:
            cfg = computers[target]
            try:
                return self.mac_backend.execute(
                    target,
                    cfg,
                    op,
                    app=app,
                    text=text,
                    value=value,
                    field=field,
                    submit=submit,
                )
            except FleetError as exc:
                raise DeviceError(exc.speech) from exc
        if target in ("primary", "secondary", "local_all", "remote_mac"):
            return self.handle_display(target, op, value=value)
        if target == "ac_all" or target in self.config["air_conditioners"]:
            return self.handle_ac(target, op, mode=mode, temp=temp, fan=fan, swing=swing)
        if target in (self.config.get("custom_devices") or {}):
            return self.handle_custom_device(target, op)
        raise DeviceError(f"未知设备：{target}")

    @staticmethod
    def _strip_zh_filler(text: str) -> str:
        # Preserve "全部" so "关闭全部空调" / "全部关闭" stays intact.
        out = re.sub(r"(?:请|帮我|麻烦|给我|现在|立刻|马上|稍微|一下子|一下|好吗|可以吗|谢谢|吧|呀|啊|呢|的|都)", "", text)
        out = re.sub(r"^(?:再把|把|将)+", "", out)
        return out.strip()

    @staticmethod
    def _power_phrase(text: str) -> str:
        return text.rstrip("哦噢啊呀嘛啦咯哈哟喔呗~～")

    @staticmethod
    def _detect_on_off(lower: str) -> str | None:
        lower = HomeDevicesController._power_phrase(lower)
        if any(w in lower for w in ("没有关", "没关", "还没关", "没息屏", "没熄屏", "没关上", "没关掉")):
            return "off"
        if any(w in lower for w in ("没有开", "没开", "还没开", "没打开", "没亮屏")):
            return "on"
        if (
            any(w in lower for w in ("关闭", "关掉", "关上", "关了", "关机", "熄屏", "息屏", "黑屏", "待机", "睡眠", "锁屏", "全关", "关"))
            and not any(w in lower for w in ("打开", "开启", "开关"))
        ):
            return "off"
        if any(w in lower for w in ("打开", "开启", "唤醒", "亮屏", "恢复", "点亮", "全开")) or lower.startswith("开") or lower.endswith("开"):
            return "on"
        return None

    def _find_display_targets(self, lower: str) -> tuple[list[str], list[str]]:
        if any(w in lower for w in ("截图", "录屏", "共享屏幕", "发我", "发给")):
            return [], []
        groups: list[tuple[str, tuple[str, ...]]] = [
            ("primary", ("主屏", "横屏", "恒屏", "衡屏", "主显示器")),
            ("secondary", ("副屏", "竖屏", "树屏", "书屏", "数屏", "束屏", "副显示器")),
            ("remote_mac", ("远程mac屏幕", "远程mac", "远程电脑", "macbookair", "macair", "air屏幕", "air电脑", "笔记本", "air")),
        ]
        found: list[tuple[int, str]] = []
        matched_aliases: list[str] = []
        for key, aliases in groups:
            if key not in self.config.get("displays", {}):
                continue
            hits = [(lower.find(a), len(a), a) for a in aliases if a in lower]
            if hits:
                # Pick earliest match (tie-break longest alias) so order matches speech.
                hits.sort(key=lambda item: (item[0], -item[1]))
                found.append((hits[0][0], key))
                matched_aliases.append(hits[0][2])
        found.sort(key=lambda item: item[0])
        ordered = [key for _, key in found]
        if any(w in lower for w in ("三个屏幕", "全屋屏幕", "所有屏幕", "全部屏幕")):
            for key in ("primary", "secondary", "remote_mac"):
                if key in self.config.get("displays", {}) and key not in ordered:
                    ordered.append(key)
            for w in ("三个屏幕", "全屋屏幕", "所有屏幕", "全部屏幕"):
                if w in lower:
                    matched_aliases.append(w)
            return ordered, matched_aliases
        if ordered:
            return ordered, matched_aliases
        for alias in ("本机双屏", "双屏", "两块屏", "电脑屏幕", "显示器"):
            if alias in lower:
                return ["local_all"], [alias]
        return [], []

    _LOCAL_DISPLAY_SET = ("primary", "secondary")
    _LOCAL_DISPLAY_GROUP = "local_all"

    def _physical_displays(self, targets: list[str]) -> list[str]:
        return list(dict.fromkeys(
            screen for target in targets
            for screen in (self._LOCAL_DISPLAY_SET if target == self._LOCAL_DISPLAY_GROUP else (target,))
        ))

    _DISPLAY_COUNT = re.compile(r"([一二两三四五六七八九十\d]+)(?:个|块)")
    _DISPLAY_NUMBERED_NOUN = re.compile(r"([一二两三四五六七八九十\d]+)([个块])(?:显示器|屏幕?)")
    _DISPLAY_POWER = re.compile(r"开|打开|开启|唤醒|开机|点亮|亮屏|关|关闭|关掉|关上|关了|熄屏|息屏|关机|待机")
    _DISPLAY_LINK = r"(?:还有|以及|连同|另外|加上|和|与|及|跟)"
    _DISPLAY_JOIN = re.compile(_DISPLAY_LINK + r"$")
    _EXPLICIT_DISPLAY_GROUP = re.compile(
        r"(?:本机|(?:mac)?studio)(?:电脑)?(?:双屏|(?:所有|全部)?(?:显示器|屏幕?))"
        r"|全屋屏幕|所有屏幕|全部屏幕|双屏|电脑屏幕"
    )
    _WHOLE_DISPLAY_GROUPS = {"全屋屏幕", "所有屏幕", "全部屏幕"}

    def _display_parts(
        self, clause: str, *, follows_target: bool = False,
    ) -> tuple[list[str], str, set[int | None], bool]:
        compact = self._power_phrase(self._strip_zh_filler(re.sub(r"[\s。.!！]", "", clause.lower())))

        def independent(prefix: str, *, explicit: bool = False) -> bool:
            return bool(self._DISPLAY_JOIN.search(prefix)) or (
                (explicit or not follows_target) and (not prefix or self._DISPLAY_POWER.fullmatch(prefix) is not None)
            )

        def numbered_noun(match: re.Match[str]) -> str:
            number = parse_spoken_int(match[1])
            prefix = match.string[:match.start()]
            if number in (2, 3) and independent(prefix):
                return "双屏" if number == 2 else "全屋屏幕"
            # A number attached to previously named displays counts them.
            # Drop the generic noun before the legacy alias finder sees it.
            return match[1] + match[2]

        compact = self._DISPLAY_NUMBERED_NOUN.sub(numbered_noun, compact)
        # Bind explicit group operands before stripping generic screen nouns.
        # Only a *numeric* operand at the start of a later list item may
        # instead describe the number of screens already mentioned.
        groups = []
        ambiguous = False

        def group_operand(match: re.Match[str]) -> str:
            nonlocal ambiguous
            alias = match[0]
            prefix = match.string[:match.start()]
            if independent(prefix, explicit=True):
                before = self._EXPLICIT_DISPLAY_GROUP.sub("", prefix)
                group = (*self._LOCAL_DISPLAY_SET, "remote_mac") if alias in self._WHOLE_DISPLAY_GROUPS else (self._LOCAL_DISPLAY_GROUP,)
                groups.append((len(self._find_display_targets(before)[0]), group))
                return ""
            # A named computer's screen is a qualifier, not the local group.
            # An attached, unmistakable group instead needs clarification.
            if alias != "电脑屏幕":
                ambiguous = True
            return alias

        screened = self._EXPLICIT_DISPLAY_GROUP.sub(group_operand, compact)
        named, aliases = self._find_display_targets(screened)
        rest = screened
        for alias in sorted(aliases, key=len, reverse=True):
            rest = rest.replace(alias, "")
        if named == [self._LOCAL_DISPLAY_GROUP] and (follows_target or groups):
            named = []
            rest = screened
        added = 0
        for index, group in groups:
            position = min(index + added, len(named))
            named[position:position] = group
            added += len(group)
        counts = {parse_spoken_int(value) for value in self._DISPLAY_COUNT.findall(rest)}
        rest = self._DISPLAY_COUNT.sub("", rest)
        rest = re.sub(self._DISPLAY_LINK + r"|(?:全部|所有|一起|显示器|屏幕|屏)", "", rest)
        return list(dict.fromkeys(named)), rest, counts, ambiguous

    def _display_fragment(self, clause: str) -> tuple[list[str], str]:
        targets, rest, _, _ = self._display_parts(clause)
        return targets, rest

    def _shared_display_action(self, clauses: list[str]) -> list[_VoiceCommand] | None:
        """Only merge a named display list with one predicate and a consistent count."""
        targets: list[str] = []
        counts: set[int | None] = set()
        operation = None
        for index, clause in enumerate(clauses):
            if self._voice_question(clause) or self._VOICE_NEGATIVE_WORD.search(clause):
                return []
            named, rest, clause_counts, ambiguous = self._display_parts(clause, follows_target=bool(targets))
            if ambiguous:
                return None
            action = self._DISPLAY_POWER.fullmatch(rest)
            if not action and named:
                # A speaker may repeat the same verb around a display list.
                pair = re.fullmatch(rf"({self._DISPLAY_POWER.pattern})({self._DISPLAY_POWER.pattern})", rest)
                if pair:
                    if self._detect_on_off(pair[1]) != self._detect_on_off(pair[2]):
                        return None
                    action = self._DISPLAY_POWER.fullmatch(pair[1])
            if action:
                direction = self._detect_on_off(action[0])
                if operation is not None:
                    if named or not clause_counts:
                        return []
                    # A trailing count repeats the earlier scope. It cannot
                    # introduce a local group or reverse the named action.
                    if operation != direction or clause_counts != {len(self._physical_displays(targets))}:
                        return None
                    if index != len(clauses) - 1:
                        return []  # Finish the counted group before the next independent action.
                operation = direction
            elif rest or not named:
                return []
            counts.update(clause_counts)
            for target in named:
                if target not in targets:
                    targets.append(target)
        if not targets:
            return []
        physical = self._physical_displays(targets)
        if counts and counts != {len(physical)}:
            return None
        # A standalone group can use the existing native dual-display action.
        execution = targets if targets == [self._LOCAL_DISPLAY_GROUP] else physical
        return [(target, operation, {}) for target in execution] if operation in ("on", "off") else []

    _ALL_AC_PHRASES = ("全部空调", "所有空调", "三个空调", "三台空调", "全屋空调")

    def _find_ac_targets(self, lower: str) -> list[str]:
        if any(w in lower for w in self._ALL_AC_PHRASES):
            return ["ac_all"]
        spans: list[tuple[int, int, str]] = []
        for ac_id, cfg in self.config["air_conditioners"].items():
            candidates = [str(cfg.get("name") or ac_id)] + [str(a) for a in (cfg.get("aliases") or [])]
            for raw_alias in candidates:
                al = raw_alias.strip().lower()
                if not al:
                    continue
                pos = lower.find(al)
                if pos != -1:
                    spans.append((pos, pos + len(al), ac_id))
        fallback_rules: list[tuple[str, tuple[str, ...]]] = [
            ("ac_aux", ("aux", "奥克斯", "客厅")),
            ("ac_panasonic_2", ("松下2", "松下二", "松下空调2", "松下二号", "松下2号", "房间b", "书房")),
            ("ac_panasonic_1", ("松下1", "松下", "房间a", "卧室")),
        ]
        for ac_id, aliases in fallback_rules:
            if ac_id not in self.config["air_conditioners"]:
                continue
            for al in aliases:
                pos = lower.find(al)
                if pos != -1:
                    spans.append((pos, pos + len(al), ac_id))
        # Prefer earliest match and longest alias so "松下2" beats substring "松下".
        spans.sort(key=lambda item: (item[0], -(item[1] - item[0])))
        result: list[str] = []
        occupied_end = -1
        for start, end, ac_id in spans:
            if start < occupied_end:
                continue
            occupied_end = end
            if ac_id not in result:
                result.append(ac_id)
        return result

    @classmethod
    def _audio_label(cls, alias: str) -> bool:
        """An audio subject or state cannot identify the owner of that operation."""
        return bool(cls._mute_destination(alias, "") or re.fullmatch(
            r"(?:正常)?(?:声音|音量|静音|非静音|有声音?)(?:开关|模式|状态|[0-9]+[%％]?)?", alias))

    def _match_fleet_target(self, lower: str, *, audio: bool = False) -> tuple[str, str, str] | None:
        """Match configured phone or computer aliases by longest match.

        Returns (target_id, kind, matched_alias) where kind is 'phone' or 'computer'.
        """
        best: tuple[int, str, str, str] | None = None
        for kind, section in (("phone", "phones"), ("computer", "computers")):
            for dev_id, cfg in (self.config.get(section) or {}).items():
                candidates = [str(cfg.get("name") or dev_id)] + [str(a) for a in (cfg.get("aliases") or [])]
                for alias in candidates:
                    al = alias.strip().lower()
                    if not al:
                        continue
                    compact_al = re.sub(r"\s+", "", al)
                    if compact_al in lower:
                        if audio and self._audio_label(compact_al):
                            continue
                        if best is None or len(compact_al) > best[0]:
                            best = (len(compact_al), dev_id, kind, compact_al)
        if best is None:
            return None
        return best[1], best[2], best[3]

    _MAC_AUDIO_CHANGE = re.compile(r"(?:切换|切|换|调|设|设置|更改|改)[到成至为]|恢复到?|切换(?=(?:正常)?(?:声音|音量|有声|非静音))")

    @staticmethod
    def _mute_destination(text: str, prefix: str, *, transition: bool = True) -> str | None:
        """Interpret the whole requested state. A bare switch value needs a named switch."""
        state = text.rstrip("啊呀哦吧呢啦嘛呗了咯哈哟噢")
        state = state.removesuffix("状态").removesuffix("模式")
        if re.fullmatch(r"(?:正常)?(?:非静音|有声音?|声音|音量)", state):
            return "unmute" if transition else None
        switch = r"打开|开启|开|关闭|关掉|关|取消|解除|启用|禁用"
        noun = r"静音(?:模式|开关)?|声音(?:开关)?"
        match = re.fullmatch(rf"({switch})({noun})|({noun})({switch})", state)
        if match:
            value, label = match[1] or match[4], match[2] or match[3]
        elif state in ("静音", "静音模式"):
            return "mute_on"
        elif re.fullmatch(switch, state):
            # A source introduced by 从/由 is not the switch being set.
            subject = re.split(r"[从由]", prefix, maxsplit=1)[0]
            subject = re.sub(r"(?:先|直接|稍微|现在|立刻|马上)+$", "", subject)
            label_match = re.fullmatch(rf"({noun}|音量|非静音|有声音?)", subject)
            if not label_match:
                return None
            value, label = state, label_match[1]
        else:
            return None
        enabled = value in ("打开", "开启", "开", "启用")
        return "mute_on" if enabled == label.startswith("静音") else "unmute"

    def _parse_fleet_action_for_target(
        self,
        target_id: str,
        raw_clause: str,
        lower: str,
        *,
        is_explicit_target: bool,
        audio_subject: str | None = None,
    ) -> list[tuple[str, str, dict[str, Any]]]:
        phones = self.config.get("phones") or {}
        computers = self.config.get("computers") or {}
        if target_id not in phones and target_id not in computers:
            return []
        is_phone = target_id in phones
        is_iphone = is_phone and str(phones[target_id].get("backend") or "").lower() == "iphone_mirroring"

        # 2. Phone mirror on/off
        if is_phone and not is_iphone and ("投屏" in lower or "镜像" in lower):
            if any(w in lower for w in ("关闭", "关掉", "关了", "停止", "退出", "断开")):
                return [(target_id, "mirror_off", {})]
            if any(w in lower for w in ("打开", "开启", "启动", "竖屏", "投屏")):
                return [(target_id, "mirror_on", {})]
        if is_iphone and ("镜像" in lower or "mirror" in lower):
            if any(w in lower for w in ("关闭", "关掉", "关了", "退出", "断开")):
                return [(target_id, "close", {})]
            if any(w in lower for w in ("打开", "开启", "启动", "连接")):
                return [(target_id, "open", {})]

        # 3. Shortcut execution
        m_sc = re.search(r"(?:运行|执行|打开)?快捷指令\s*[:：,，\s]*(?P<name>.+)$", raw_clause.strip())
        if m_sc:
            sc_name = m_sc.group("name").strip(" 。！!？?，,")
            if sc_name:
                if is_phone and not is_iphone:
                    return []  # Android has no shortcut executor.
                if not is_phone and self._compound_shortcut("".join(sc_name.split())):
                    return []
                op_name = "shortcut" if is_iphone else "run_shortcut"
                return [(target_id, op_name, {"app": sc_name})]

        target_cfg = phones.get(target_id) or computers.get(target_id) or {}
        target_aliases = sorted(
            [
                re.sub(r"\s+", "", str(a)).lower()
                for a in ([target_cfg.get("name") or ""] + list(target_cfg.get("aliases") or []))
                if str(a or "").strip()
            ],
            key=len,
            reverse=True,
        )
        action_rem = lower
        if is_explicit_target:
            for al in target_aliases:
                if action_rem.startswith(al):
                    action_rem = action_rem[len(al) :]
                    break
        action_rem = re.sub(r"^(?:的|上|里|里面|把|帮我|帮|请|麻烦|先|现在|直接)+", "", action_rem)
        action_rem = re.sub(r"(?:一下|吧)$", "", action_rem)

        # A requested audio state may itself include “打开”. Resolve it
        # before the generic application parser can consume that verb.
        if (not is_phone or audio_subject is not None) and "静音" in lower:
            change = self._MAC_AUDIO_CHANGE.search(lower)
            if change:
                prefix, end = lower[:change.start()], lower[change.end():]
                level = re.fullmatch(
                    r"(?:音量|声音)(?:调到|调成|设为|到)?(?:百分之)?([\d零〇一二两三四五六七八九十百]{1,3})[%％]?",
                    end.rstrip("啊呀哦吧呢啦嘛呗了咯哈哟噢喔~～"),
                )
                if level:
                    value = parse_spoken_int(level[1])
                    return [(target_id, "set_volume", {"value": value})] if value is not None and 0 <= value <= 100 else []
                subject = prefix if audio_subject is None else audio_subject
                states = {self._mute_destination(part, subject) for part in re.split(r"并且?|同时|和", end)}
                if len(states) != 1 or None in states:
                    return []
                return [(target_id, states.pop(), {})]

        if is_phone and not is_iphone and ("静音" in action_rem or "声音" in action_rem):
            # A configured app owns its complete launch name. A bare
            # audio noun has no action outside a state transition.
            launch = re.fullmatch(r"打开(.+)", action_rem)
            if launch and launch[1] in (target_cfg.get("apps") or {}):
                return [(target_id, "open_app", {"app": launch[1]})]
            if re.fullmatch(r"(?:设置|一键|调|设)(?:为|成|到)?静音(?:模式)?", action_rem):
                return [(target_id, "mute_on", {})]
            requested = self._mute_destination(action_rem, "", transition=False)
            if requested:
                return [(target_id, requested, {})]

        # 3b. Android status bar panels & safe close_app (strictly anchored on action remainder)
        if is_phone and not is_iphone:
            if action_rem in ("收起通知栏", "关闭通知栏", "关掉通知栏", "收起控制中心", "关闭控制中心"):
                return [(target_id, "collapse_panels", {})]
            if action_rem in ("打开控制中心", "控制中心", "快捷设置", "下拉设置", "下拉控制中心"):
                return [(target_id, "quick_settings", {})]
            if action_rem in ("打开通知栏", "通知栏", "下拉通知", "下拉通知栏", "看通知"):
                return [(target_id, "notifications", {})]
            if action_rem in ("关闭当前应用", "关掉当前应用", "退出当前应用", "强停当前应用", "杀掉当前应用"):
                return [(target_id, "close_app", {})]
            raw_rem = re.sub(r"[\s，,。!！?？、~～]+$", "", raw_clause.strip())
            if is_explicit_target:
                for al in target_aliases:
                    if raw_rem.lower().startswith(al):
                        raw_rem = raw_rem[len(al) :].lstrip(" 的上里把帮我请麻烦先现在直接")
                        break
            raw_rem = re.sub(r"^(?:请|帮我|帮|麻烦|把|先|现在|直接)+\s*", "", raw_rem)
            m_close_app = re.fullmatch(
                r"(?:关闭|关掉|退出|强停|杀掉)\s*(?P<app>[A-Za-z0-9_.\-\u4e00-\u9fff]{2,20}?)(?:应用|软件|app)?",
                raw_rem,
                flags=re.I,
            )
            if m_close_app:
                c_app = m_close_app.group("app").strip()
                if (
                    c_app
                    and "的" not in c_app
                    and not any(x in c_app.lower() for x in ("屏幕", "手机", "电脑", "投屏", "镜像", "通知栏", "控制中心", "电源", "声音", "静音", "通知"))
                ):
                    return [(target_id, "close_app", {"app": c_app})]

        # 4. Open app (extract from raw_clause after 打开/启动 to preserve case/spaces and package dots)
        m_app = re.search(r"(?:打开|启动|进入)\s*(?P<app>[A-Za-z0-9_.\-\u4e00-\u9fff]+(?:\s+[A-Za-z0-9_.\-\u4e00-\u9fff]+)?)", raw_clause.strip())
        if m_app:
            app_name = m_app.group("app").strip()
            if app_name and not any(x in app_name.lower() for x in ("屏幕", "电脑", "手机", "亮屏", "遥控", "镜像", "投屏", "扫描", "扫风", "模式", "通知栏", "控制中心")):
                if is_explicit_target:
                    for cand in (
                        [str((phones.get(target_id) or computers.get(target_id) or {}).get("name") or "")]
                        + [str(a) for a in ((phones.get(target_id) or computers.get(target_id) or {}).get("aliases") or [])]
                    ):
                        if cand and app_name.lower() == cand.lower():
                            app_name = ""
                            break
                if app_name:
                    return [(target_id, "open_app", {"app": app_name})]

        # 5. Battery / Screenshot / Frontmost
        if is_phone and not is_iphone and any(w in lower for w in ("电量", "还有多少电", "多少电")):
            return [(target_id, "battery", {})]
        if ("截图" in lower or "截屏" in lower) and not is_iphone:
            return [(target_id, "screenshot", {})]
        if any(w in lower for w in ("当前应用", "前台应用", "什么应用", "什么软件", "在哪个软件", "在哪个应用")) and not re.search(
            r"(?:关闭|关掉|退出|强停|杀掉|打开|开启|启动|删除|通知|权限|设置)", lower
        ):
            return [(target_id, "current_app" if is_phone else "frontmost", {})]

        # 6. Volume & media
        vol_m = re.search(
            r"(?:音量|声音).*?(?:调到|调成|设为|到)?(?<![.\d])(?P<lvl>\d{1,3}|一百|[一二两三四五六七八九]?十[一二三四五六七八九]?)(?![.\d])[%％]?",
            lower,
        )
        if vol_m and not any(w in lower for w in ("大", "高", "加", "升", "小", "低", "减", "降")):
            lvl = parse_spoken_int(vol_m.group("lvl"))
            if lvl is not None and 0 <= lvl <= 100:
                return [(target_id, "set_volume", {"value": lvl})]
        if ("音量" in lower or "声音" in lower) and any(w in lower for w in ("大", "高", "加", "升")):
            return [(target_id, "volume_up", {})]
        if ("音量" in lower or "声音" in lower) and any(w in lower for w in ("小", "低", "减", "降")):
            return [(target_id, "volume_down", {})]
        if any(w in lower for w in ("取消静音", "解除静音", "打开声音", "恢复声音", "恢复音量")):
            return [(target_id, "unmute", {})]
        if "静音" in lower:
            if not is_phone:
                if re.search(r"(?:关闭|关掉|关)静音|静音(?:模式|开关)?(?:关闭|关掉|关|取消|解除)", lower):
                    return [(target_id, "unmute", {})]
                if "切换" not in lower:
                    return [(target_id, "mute_on", {})]
            if is_phone and not is_iphone and "切换" not in lower:
                return []
            return [(target_id, "mute", {})]
        if any(w in lower for w in ("暂停", "继续播放")):
            return [(target_id, "play_pause", {})]
        if any(w in lower for w in ("下一首", "下首歌", "切歌")):
            return [(target_id, "next", {})]
        if any(w in lower for w in ("上一首", "上首歌")):
            return [(target_id, "prev", {})]

        # 6b. Android screen brightness
        if is_phone and not is_iphone and ("亮度" in lower or "调亮" in lower or "调暗" in lower):
            b_m = re.search(
                r"亮度.*?(?:调到|调成|设为|到)?(?<![.\d])(?P<lvl>\d{1,3}|一百|[一二两三四五六七八九]?十[一二三四五六七八九]?)(?![.\d])[%％]?",
                lower,
            )
            if b_m and not any(w in lower for w in ("高一点", "亮一点", "低一点", "暗一点", "加", "减")):
                lvl = parse_spoken_int(b_m.group("lvl"))
                if lvl is not None and 0 <= lvl <= 100:
                    return [(target_id, "brightness", {"value": lvl})]
            if any(w in lower for w in ("调亮", "亮一点", "高一点", "调高", "变亮", "亮些")):
                return [(target_id, "brightness_up", {})]
            if any(w in lower for w in ("调暗", "暗一点", "低一点", "调低", "变暗", "暗些")):
                return [(target_id, "brightness_down", {})]

        # 7. Mac window actions
        if not is_phone:
            if "左屏" in lower:
                return [(target_id, "window_left", {})]
            if "右屏" in lower:
                return [(target_id, "window_right", {})]
            if any(w in lower for w in ("铺满", "窗口全屏", "最大化")):
                return [(target_id, "window_full", {})]
            if any(w in lower for w in ("切换屏幕", "换屏", "切屏")):
                return [(target_id, "swap_screen", {})]

        # 8. Navigation & power
        if any(w in lower for w in ("回主页", "回桌面", "回首页", "主屏幕", "主页")):
            return [(target_id, "home", {})]
        if any(w in lower for w in ("多任务", "切后台", "最近任务", "应用切换")):
            return [(target_id, "recents", {})]
        if any(w in lower for w in ("spotlight", "聚焦搜索", "搜索框")):
            return [(target_id, "spotlight", {})]
        if any(w in lower for w in ("解锁", "亮屏上滑")):
            return [(target_id, "unlock_wake" if is_phone else "screen_on", {})]
        if is_phone and not is_iphone and action_rem in ("双击点赞", "双击屏幕", "点赞", "点个赞", "给个赞", "双击"):
            return [(target_id, "double_tap", {})]
        if any(w in lower for w in ("下滑", "往下滑", "向下滑", "下一页", "下翻", "往下翻", "下一集", "下一个视频", "下一个", "换一个", "跳过广告")):
            return [(target_id, "scroll_down", {})]
        if any(w in lower for w in ("上滑", "往上滑", "向上滑", "上一页", "上翻", "往上翻", "上一集", "上一个视频", "上一个")):
            return [(target_id, "scroll_up", {})]
        if any(w in lower for w in ("左滑", "向左滑", "往左滑")):
            return [(target_id, "swipe_left", {})]
        if any(w in lower for w in ("右滑", "向右滑", "往右滑")):
            return [(target_id, "swipe_right", {})]
        if is_phone and not is_iphone:
            m_tap_txt = re.search(
                r"(?:点击|点一下|按下|按一下|帮我点|去点|点按钮|点那个)\s*[「《\"“]?(?P<label>[A-Za-z0-9\u4e00-\u9fff_+-]{1,20})[」》\"”]?",
                raw_clause.strip(),
            )
            if m_tap_txt:
                lbl = m_tap_txt.group("label").strip()
                if lbl and lbl not in ("屏幕", "屏幕中心", "中心", "一下", "赞", "播放", "暂停", "锁屏", "息屏", "亮屏"):
                    return [(target_id, "tap_text", {"text": lbl})]
        if any(w in lower for w in ("点击屏幕", "点一下屏幕", "点屏幕")):
            return [(target_id, "tap", {})]
        if lower in ("返回", "回去", "退回", "上一级") or (is_explicit_target and "返回" in lower):
            return [(target_id, "back", {})]
        if lower in ("确认", "确定", "点击", "点一下") or (
            is_explicit_target and (lower.endswith(("确认", "确定", "点击", "点一下")))
        ):
            return [(target_id, "ok", {})]
        if is_phone and any(w in lower for w in ("切换导航", "方向键模式", "滑动模式")):
            return [(target_id, "toggle_nav", {})]

        rem_without_target = lower
        if is_explicit_target:
            for al in target_aliases:
                if al in rem_without_target:
                    rem_without_target = rem_without_target.replace(al, "", 1)
                    break
        rem_without_target = re.sub(r"^(?:把|帮我|帮|请|麻烦|先|现在|直接|的)+", "", rem_without_target)
        rem_without_target = re.sub(r"(?:一下|吧)$", "", rem_without_target)

        on_off = self._detect_on_off(lower)
        if on_off == "off" and rem_without_target in (
            "锁屏", "息屏", "熄屏", "关屏", "休眠", "待机",
            "屏幕锁屏", "屏幕息屏", "屏幕熄屏", "屏幕关屏", "屏幕休眠", "屏幕待机", "屏幕关闭", "屏幕关掉",
            "关闭", "关掉", "关了", "关机", "关闭屏幕", "关掉屏幕", "关闭镜像", "关掉镜像",
            "把屏幕关掉", "把屏幕关闭", "把屏幕关了", "息屏锁屏", "熄屏锁屏",
        ):
            if is_iphone:
                return [(target_id, "close", {})]
            return [(target_id, "sleep" if is_phone else "screen_off", {})]
        if on_off == "on" and rem_without_target in (
            "亮屏", "唤醒", "开屏", "开机",
            "屏幕亮屏", "屏幕唤醒", "屏幕开屏", "屏幕打开", "屏幕开启",
            "打开", "开启", "打开屏幕", "开启屏幕", "打开镜像", "开启镜像", "唤醒屏幕", "点亮屏幕", "把屏幕打开",
        ):
            if is_iphone:
                return [(target_id, "open", {})]
            return [(target_id, "wake" if is_phone else "screen_on", {})]

        return []

    def _local_computer_id(self) -> str | None:
        computers = self.config.get("computers") or {}
        for cid, cfg in computers.items():
            if str((cfg or {}).get("backend") or "local").lower() == "local":
                return str(cid)
        return None

    def _is_local_mac_active(self, active_target: str | None) -> bool:
        if active_target in (None, "", "local", "local_mac"):
            return True
        local_id = self._local_computer_id()
        return bool(local_id and active_target == local_id)

    def _resolve_local_mac_app_alias(self, raw_app: str) -> tuple[str, str] | None:
        cleaned = re.sub(r"[\s，,。!！?？、~～]+", "", (raw_app or "").strip()).lower()
        if not cleaned:
            return None
        if self._match_fleet_target(cleaned) is not None:
            return None
        if any(w in cleaned for w in ("电视", "空调", "屏幕", "显示器", "横屏", "竖屏", "手机")):
            return None
        local_id = self._local_computer_id()
        computers = self.config.get("computers") or {}
        custom_apps: dict[str, str] = {}
        if local_id and isinstance(computers.get(local_id), dict):
            for k, v in ((computers[local_id].get("apps") or {})).items():
                custom_apps[re.sub(r"\s+", "", str(k)).lower()] = str(v)
        merged_aliases: dict[str, str] = {re.sub(r"\s+", "", k).lower(): v for k, v in MAC_APP_ALIASES.items()}
        merged_aliases.update(custom_apps)
        if cleaned in merged_aliases:
            return merged_aliases[cleaned], cleaned
        return None

    _INPUT_VERBS = r"输入文字|打字输入|输入|打字|写入|写下|记下|记录|记一下|记个|写上|写(?!着)|填上|填入|填写|发消息说|发送|搜一下|搜索|搜"
    _FIELD_JOIN = (
        r"[ \t]*(?:里面|里|中|内|上)?[ \t，,、;；]*"
        r"(?:之后再?|以后再?|随后再?|然后再?|并且|同时|顺便|接着|再去|再来|再)?[ \t]*"
    )
    _APP_INPUT = re.compile(
        r"^(?:请|帮我|帮|麻烦|我要|我想|先|现在|直接|再)*"
        r"(?:去|到|在|用|打开|开启|切到|切换到|进入)\s*"
        r"(?P<target>[A-Za-z0-9\u4e00-\u9fff ._-]{1,28}?)"
        r"(?:\s*(?:里|里面|中|上|应用|软件|app))?"
        r"(?:[ \t，,、;；]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再去|再来|再))?"
        r"[ \t]*(?P<field>新建一条|新建笔记|新建备忘录|新建|地址栏|搜索栏|搜索框|输入框|聊天框|对话框|正文|里|里面|中|上)?"
        rf"(?(field){_FIELD_JOIN})\s*(?P<verb>{_INPUT_VERBS})"
        r"(?P<sep>[ \t]*[:：,，][ \t]*|[ \t]*)(?P<body>.*)$",
        flags=re.I | re.S,
    )

    def _match_app_input(self, text: str) -> re.Match[str] | None:
        match = self._APP_INPUT.match(text)
        if match is None or self._CLAUSE_BOUNDARY_RE.search(match.group("target")):
            return None
        if re.match(r"^(?:请|先|帮我)*(?:切到|切换到)", text) and any(
            boundary.start() <= match.start("verb") for boundary in self._voice_boundaries(text[:match.end("verb")])
        ):
            return None
        return match

    def _first_input_marker(self, text: str) -> re.Match[str] | None:
        literal = self._LITERAL_INPUT.match(text)
        app = self._match_app_input(text)
        if app is not None and (literal is None or app.start("verb") <= literal.start("verb")
                                or (app["field"] == "输入框" and app.start("field") == literal.start("verb"))):
            return app
        return literal

    def _parse_local_app_input_clause(
        self,
        raw_clause: str,
        active_target: str | None,
        marker: re.Match[str] | None = None,
    ) -> tuple[bool, tuple[str, str, dict[str, Any]] | None]:
        if not self._is_local_mac_active(active_target):
            return (False, None)
        local_id = self._local_computer_id()
        if not local_id:
            return (False, None)
        stripped = raw_clause.lstrip(" \t\r\n").rstrip(" \t")
        if not stripped:
            return (False, None)

        m = marker if marker is not None else self._first_input_marker(stripped)
        if not m or m.re is not self._APP_INPUT:
            return (False, None)
        raw_target = (m.group("target") or "").strip()
        field_raw = (m.group("field") or "").strip()
        verb = (m.group("verb") or "").strip().lower()
        sep = m.group("sep") or ""
        body = (m.group("body") or "").strip()
        if not body:
            return (False, None)
        has_explicit_colon = (":" in sep) or ("：" in sep)
        prefix_part = stripped[:m.start("sep")]
        prefix_cleaned_lower = re.sub(r"[\s，,。!！?？、~～]+", "", prefix_part).lower()
        if self._is_question_or_negation(prefix_part, prefix_cleaned_lower):
            return (False, None)
        typed_verbs = {"输入文字", "打字输入", "输入", "打字", "写入", "写下", "填入", "填写"}
        if not has_explicit_colon and verb in typed_verbs:
            # A recognized typing verb reserves what follows, even when ASR omits the colon.
            if re.fullmatch(r"(?:可以|能|行|好|对|是不是)(?:吗|么|呢)?[?？。!！]*", body):
                return (False, None)
        elif not has_explicit_colon:
            stripped_tail = stripped.rstrip(" \t\r\n。.!！~～")
            stripped_tail_lower = re.sub(r"[\s，,。!！?？、~～]+", "", stripped_tail).lower()
            if (
                "?" in stripped_tail or "？" in stripped_tail or "还是" in stripped_tail_lower
                or self._is_question_or_negation(stripped_tail, stripped_tail_lower)
                or self._VOICE_QUESTION_SUFFIX.search(stripped_tail_lower)
            ):
                return (False, None)

        # Strip optional field suffix embedded inside target when regex matched greedily/lazily
        for f_tok in ("新建一条", "新建笔记", "新建备忘录", "新建", "地址栏", "搜索栏", "搜索框", "输入框", "聊天框", "对话框", "正文"):
            if raw_target.endswith(f_tok) and len(raw_target) > len(f_tok):
                raw_target = raw_target[: -len(f_tok)].strip()
                if not field_raw:
                    field_raw = f_tok
                break
        raw_target = re.sub(r"(?:里|里面|中|上|的)+$", "", raw_target).strip()

        resolved = self._resolve_local_mac_app_alias(raw_target)
        if not resolved:
            # Reserve an explicit input body even when its destination is unknown.
            return (has_explicit_colon or verb in {"输入文字", "打字输入", "输入", "打字", "写入", "写下"}, None)
        app_name, _ = resolved

        is_search_verb = verb in ("搜一下", "搜索", "搜")
        if is_search_verb and app_name not in MAC_BROWSER_APPS and app_name != "Spotlight":
            return (False, None)
        if verb == "发送" and not field_raw and app_name not in ("WeChat", "Feishu", "Lark", "Messages", "Slack", "Telegram"):
            return (False, None)

        body = re.sub(r"^(?:一条|个|一下)?\s*[:：,，]?\s*", "", body) if verb in ("记一下", "记个") else body
        body = body.strip()
        if not body:
            return (False, None)

        field_code: str | None = None
        if field_raw in ("新建", "新建一条", "新建笔记", "新建备忘录"):
            field_code = "new"
        elif field_raw == "地址栏":
            field_code = "address"
        elif field_raw in ("搜索栏", "搜索框"):
            field_code = "search"
        elif field_raw in ("聊天框", "对话框"):
            field_code = "chat"
        elif field_raw == "正文":
            field_code = "body"

        submit = is_search_verb
        kwargs: dict[str, Any] = {"app": app_name, "text": body}
        if field_code:
            kwargs["field"] = field_code
        if submit:
            kwargs["submit"] = True
        return (True, (local_id, "app_input_text", kwargs))

    _CLAUSE_BOUNDARY_RE = re.compile(
        r"(?:(?<=[！？!?])[ \t]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再把|再(?=去)|再来|再将)?|"
        r"[，,、;；。\n]+(?:[ \t]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再把|再(?=去)|再来|再将))?|"
        r"[ \t]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再把|再(?=去)|再来|再将)|"
        r"再(?=[ \t]*(?:把|去|来|将)?[ \t]*(?:开|关|打|调|升|降|退|切|投|设|输)))"
    )

    def _voice_boundaries(self, text: str) -> Iterator[re.Match[str]]:
        """One boundary scanner for both literal input and ordinary actions."""
        segment_start = 0
        for match in self._CLAUSE_BOUNDARY_RE.finditer(text):
            preceding = text[segment_start:match.start()]
            compact = re.sub(r"[\s，,、。；;！？!?]", "", preceding)
            # A pause can follow a refusal before the user says what they refuse.
            # A bare 再 can also extend a negative clause; neither is a new action.
            if self._VOICE_UNFINISHED_REFUSAL.fullmatch(compact):
                continue
            if (match.group().lstrip().startswith("再") and self._VOICE_NEGATIVE_WORD.search(compact)
                    and not self._is_complete_refusal(preceding)):
                continue
            yield match
            segment_start = match.end()

    def _is_complete_refusal(self, text: str) -> bool:
        negative = self._VOICE_NEGATIVE_PREFIX.match(text.strip())
        if negative is None:
            return False
        action = re.sub(r"^(?:\s*再)+\s*", "", text.strip()[negative.end():]).strip()
        # Device parsers deliberately accept mentions anywhere. For an
        # unpunctuated 再 boundary only an entire verb-object pair is enough.
        normalized = re.sub(r"^(?:把|将|先|请|帮我|给我)*", "", re.sub(r"\s+", "", action))
        normalized = normalized.rstrip("吧呀啊呢").removesuffix("一下").lower()
        power = r"(?:打开|开启|关掉|关闭|开机|关机|开|关)"
        match = re.fullmatch(rf"(?:{power}(.+)|(.+?){power})", normalized)
        if match:
            noun = (match[1] or match[2]).replace("的", "")
            if re.fullmatch(r"(?:客厅|卧室|办公室)?(?:小米|红米|松下)?(?:电视机?|空调)", noun):
                return True
            if noun in self._ALL_AC_PHRASES:
                return True
            _, display_aliases = self._find_display_targets(noun)
            if noun in display_aliases:
                return True
            for cfg in self.config["air_conditioners"].values():
                names = [cfg.get("name"), *(cfg.get("aliases") or [])]
                if noun and any(re.sub(r"[的\s]+", "", str(alias or "")).lower() == noun for alias in names):
                    return True
            panel = re.fullmatch(r"(.+?)(?:屏幕|显示器|屏)", noun)
            if panel:
                target = self._match_fleet_target(panel[1])
                if target and target[2] == panel[1]:
                    return True
        if re.fullmatch(r"(?:播放|放|听)(?:轻音乐|音乐|歌|歌曲)", normalized):
            return True
        switch = re.fullmatch(r"(?:切到|切换到)(.+)", normalized)
        if switch:
            target = self._match_fleet_target(switch[1].lower())
            return bool(target and target[2].lower() == switch[1].lower())
        app = re.fullmatch(r"(?:打开|启动|退出|关闭)(.+)", normalized)
        return bool(app and self._resolve_local_mac_app_alias(app[1]))

    def _has_ambiguous_refusal_join(self, text: str) -> bool:
        for match in self._CLAUSE_BOUNDARY_RE.finditer(text):
            if not match.group().lstrip().startswith("再"):
                continue
            left = text[:match.start()].strip()
            if (self._VOICE_NEGATIVE_PREFIX.match(left)
                    and not self._VOICE_UNFINISHED_REFUSAL.fullmatch(re.sub(r"[\s，,、。；;！？!?]", "", left))
                    and not self._is_complete_refusal(left)):
                return True
        return False

    def _split_voice_clauses(self, text: str, *, hard: bool) -> list[str]:
        clauses = []
        start = 0
        for boundary in self._voice_boundaries(text):
            is_soft = bool(re.fullmatch(r"[，,、]+", boundary.group().strip()))
            if is_soft == hard:
                continue
            clause = text[start:boundary.start()].strip()
            if clause:
                clauses.append(clause)
            start = boundary.end()
        tail = text[start:].strip()
        if tail:
            clauses.append(tail)
        return clauses

    def _is_valid_remote_input_target(self, target_id: str | None) -> bool:
        if not target_id or target_id in ("local", "local_mac"):
            return False
        phones = self.config.get("phones") or {}
        computers = self.config.get("computers") or {}
        if target_id in phones:
            return str((phones[target_id] or {}).get("backend") or "").lower() in ("android_adb", "iphone_mirroring")
        if target_id in computers:
            return str((computers[target_id] or {}).get("backend") or "local").lower() == "ssh"
        return False

    def _is_valid_explicit_input_target(self, target_id: str) -> bool:
        phones = self.config.get("phones") or {}
        computers = self.config.get("computers") or {}
        if target_id in phones:
            return str((phones[target_id] or {}).get("backend") or "").lower() in ("android_adb", "iphone_mirroring")
        if target_id in computers:
            return str((computers[target_id] or {}).get("backend") or "local").lower() in ("local", "ssh")
        return False

    _LITERAL_INPUT = re.compile(
        r"^(?:(?P<prefix>.+?)[ \t]*)??"
        rf"(?:(?P<field>输入框){_FIELD_JOIN})?(?P<verb>(?(field)(?:{_INPUT_VERBS})|(?:输入文字|打字输入|输入|打字)))"
        r"(?P<sep>[ \t]*[:：,，][ \t]*|[ \t]*)(?P<body>.*)$",
        flags=re.I | re.S,
    )
    _IMPLICIT_INPUT_PREFIXES = {
        "", "再", "在", "给", "帮", "帮我", "给我", "请", "麻烦", "直接", "语音", "文字", "里", "上",
    }

    @staticmethod
    def _compact_input_prefix(prefix: str | None) -> str:
        return re.sub(r"[\s，,。、~～]+", "", (prefix or "").lower())

    def _resolve_literal_prefix(self, raw_prefix: str | None, active_target: str | None) -> tuple[bool, str | None]:
        raw_p = raw_prefix or ""
        prefix_clean = self._compact_input_prefix(raw_p)
        if prefix_clean in self._IMPLICIT_INPUT_PREFIXES:
            target = str(active_target) if self._is_valid_remote_input_target(active_target) else None
            return (True, target)
        fleet_hit = self._match_fleet_target(prefix_clean)
        if fleet_hit is not None:
            tid, _, matched_al = fleet_hit
            rem = re.sub(r"(?:请|帮我|帮|麻烦|再|在|给|向|往|用|手机|电脑|设备|里面|里|上)+", "", prefix_clean.replace(matched_al, "", 1))
            if not rem:
                return (True, tid if self._is_valid_explicit_input_target(tid) else None)
        if not any(self._voice_boundaries(raw_p)) and self._detect_on_off(self._strip_zh_filler(prefix_clean)) is None and (
            re.search(r"(?:电视|空调|横屏|竖屏|主屏|副屏|显示器|屏幕|设备|客厅|主卧|次卧|卧室|办公室)", prefix_clean)
            or re.match(r"^(?:请|帮我|帮|麻烦|再|直接|用)*(?:在|给|向|往).*(?:上|里|里面|中|内)$", prefix_clean)
        ):
            return (True, None)
        return (False, None)

    def _parse_literal_input_clause(
        self,
        raw_clause: str,
        active_target: str | None,
        marker: re.Match[str] | None = None,
    ) -> tuple[bool, tuple[str, str, dict[str, Any]] | None]:
        """Handle explicit literal dictation ('输入：...') before command/clause parsing."""
        # Use the verb, separator and body already selected by the permission check.
        # A remote device may have matched the app grammar as well (在手机输入框输入).
        m_lit = marker if marker is not None else self._first_input_marker(raw_clause.strip())
        if not m_lit or m_lit["verb"] not in {"输入文字", "打字输入", "输入", "打字"}:
            return (False, None)
        end = m_lit.start("field") if m_lit["field"] == "输入框" else m_lit.start("verb")
        prefix = m_lit.string[:end].rstrip()
        if any(self._voice_boundaries(prefix)):
            return (False, None)
        matched_prefix, resolved_target = self._resolve_literal_prefix(prefix, active_target)
        if not matched_prefix:
            return (False, None)
        body = m_lit.group("body").rstrip(" \t")
        if not body.strip() or resolved_target is None:
            return (True, None)
        return (True, (resolved_target, "input_text", {"text": body}))

    def _untargeted_literal_body(self, raw_clause: str) -> str:
        """Returns literal text eligible to inherit a preceding open-app target."""
        match = self._LITERAL_INPUT.match(raw_clause.lstrip(" \t\r\n").rstrip(" \t"))
        if not match or self._compact_input_prefix(match.group("prefix")) not in self._IMPLICIT_INPUT_PREFIXES:
            return ""
        return match.group("body").strip()

    @staticmethod
    def _is_question_or_negation(raw_text: str, normalized_lower: str) -> bool:
        raw_stripped = raw_text.strip()
        cleaned_l = re.sub(r"[\s，,。!！?？、~～]+|(?<![A-Za-z0-9])\.(?![A-Za-z0-9])", "", raw_stripped).lower()
        has_mutating_verb = bool(
            re.search(
                r"(?:关闭|关掉|退出|强停|杀掉|打开|开启|启动|删除|锁屏|息屏|熄屏|关屏|休眠|点击|点一下|滑动|调大|调小|调亮|调暗|静音|播放|暂停|输入|打字)",
                normalized_lower,
            )
        )
        is_status_query = (not has_mutating_verb) and any(
            w in normalized_lower
            for w in ("电量", "还有多少电", "多少电", "当前应用", "前台应用", "什么应用", "什么软件", "在哪个软件", "在哪个应用", "设备状态", "设备在线")
        )
        if (
            not is_status_query and (
                re.match(r"^(?:请|帮我|麻烦你?)*(?:问一下|请问|解释|想问|我想知道|你知道|告诉我)", cleaned_l)
                or re.search(r"是不是|(?:还是).+(?:吗|哪(?:个|里|边))|要不要|好不好", cleaned_l)
            )
        ):
            return True
        if re.search(
            r"(?:怎么|如何|为什么|为何|什么意思|原理|教程|实现|请解释|解释一下|什么是|区别|哪个好|代码示例|会不会|能否|是否|请别|不可以|不能|不要|不需要|不用|先别|千万别)",
            cleaned_l,
        ) or re.search(r"(?<![特分告识区])别(?=[开关打调升降低切退锁息亮截点滑回进停静换设按发播暂双赞取])", cleaned_l):
            return True
        if (
            raw_stripped.endswith(("?", "？"))
            or re.search(r"(?:吗|么|呢|行不行|好不好|要不要|可以不可以|可不可以|能不能|是不是|对不对)$", cleaned_l)
            or re.search(r"(?:可以不可以|可不可以|行不行|好不好)", cleaned_l)
        ) and not is_status_query:
            return True
        return False

    def _is_empty_local_app_input(self, text: str) -> bool:
        raw = (text or "").lstrip(" \t\r\n").rstrip(" \t")
        if not raw:
            return False
        stripped_prefix = re.sub(r"^(?:家庭语音助手|家庭助手|语音助手|hey\s*assistant|assistant)[ \t，,。.!！?？]*", "", raw, flags=re.I).lstrip(" \t\r\n")
        m = re.match(
            r"^(?:请|帮我|帮|麻烦|我要|我想|先|现在|直接|再)*"
            r"(?:去|到|在|用|打开|开启|切到|切换到|进入)\s*"
            r"(?P<target>[A-Za-z0-9\u4e00-\u9fff ._-]{1,28}?)"
            r"(?:\s*(?:里|里面|中|上|应用|软件|app))?"
            r"(?:[ \t，,、;；]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再去|再来|再))?"
            r"[ \t]*(?P<field>新建一条|新建笔记|新建备忘录|新建|地址栏|搜索栏|搜索框|输入框|聊天框|对话框|正文|里|里面|中|上)?"
            r"(?:[ \t，,、;；]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再去|再来|再))?"
            r"\s*(?P<verb>输入文字|打字输入|输入|打字|写入|写下|记下|记录|记一下|记个|写上|写(?!着)|填上|填入|填写|发消息说|发送|搜一下|搜索|搜)"
            r"[ \t]*[:：,，][ \t\r\n]*$",
            stripped_prefix,
            flags=re.I,
        )
        if not m:
            return False
        raw_target = (m.group("target") or "").strip()
        for f_tok in ("新建一条", "新建笔记", "新建备忘录", "新建", "地址栏", "搜索栏", "搜索框", "输入框", "聊天框", "对话框", "正文"):
            if raw_target.endswith(f_tok) and len(raw_target) > len(f_tok):
                raw_target = raw_target[: -len(f_tok)].strip()
                break
        raw_target = re.sub(r"(?:里|里面|中|上|的)+$", "", raw_target).strip()
        return self._resolve_local_mac_app_alias(raw_target) is not None

    def _parse_single_clause(
        self,
        effective_raw: str,
        *,
        allow_followup: bool = False,
        active_target: str | None = None,
    ) -> list[tuple[str, str, dict[str, Any]]]:
        is_app_in, app_in_cmd = self._parse_local_app_input_clause(effective_raw, active_target)
        if is_app_in:
            return [app_in_cmd] if app_in_cmd is not None else []

        is_lit, lit_cmd = self._parse_literal_input_clause(effective_raw, active_target)
        if is_lit:
            return [lit_cmd] if lit_cmd is not None else []
        cleaned_lower = re.sub(r"[\s，,。!！?？、~～]+|(?<![A-Za-z0-9])\.(?![A-Za-z0-9])", "", effective_raw).lower()
        lower = self._strip_zh_filler(cleaned_lower)
        if (not lower or self._is_question_or_negation(effective_raw, lower)
                or self._VOICE_NEGATIVE_PREFIX.match(lower)):
            return []

        # The CLI also uses this clause parser without strict mode. Give
        # explicit Mac audio requests the same full validation in both paths.
        if "快捷指令" not in cleaned_lower and re.search(r"静音|声音", cleaned_lower):
            audio = self._named_mac_command(effective_raw)
            if audio or ("静音" in cleaned_lower and self._MAC_AUDIO_CHANGE.search(cleaned_lower) and audio is not None):
                return audio

        # 0. Target-switching & status commands
        if lower in ("设备状态", "查看设备状态", "检查设备状态", "全屋设备状态", "所有设备状态", "设备在线吗", "看下设备状态"):
            return [("system", "status", {})]
        if any(w in lower for w in ("退出手机", "退出设备", "切回本机", "切回电脑", "回到本机", "回到电脑", "回本机", "切回localmac", "回到localmac")):
            return [("control_target", "switch", {"text": "local"})]
        if re.search(r"^(?:开始)?(?:控制|遥控|接管|切到|切换到|操作)", lower) and not any(w in lower for w in ("电视", "空调")):
            fleet_hit = self._match_fleet_target(lower)
            if fleet_hit is not None:
                tid, _, matched_al = fleet_hit
                rest = re.sub(r"^(?:开始)?(?:控制|遥控|接管|切到|切换到|操作)", "", lower)
                rest = rest.replace(matched_al, "").strip("手机电脑设备端 ")
                if not rest:
                    return [("control_target", "switch", {"text": "local" if tid == "local_mac" else tid})]

        # 0b. Explicit phone mirroring ("打开 iPhone 镜像" / "手机投屏") before TV branch
        if ("投屏" in lower or "镜像" in lower) and "电视" not in lower:
            fleet_hit = self._match_fleet_target(lower)
            if fleet_hit is not None and fleet_hit[1] == "phone":
                res = self._parse_fleet_action_for_target(fleet_hit[0], effective_raw, lower, is_explicit_target=True)
                if res:
                    return res

        # 1. Smart TV (natural Chinese phrases without breaking coding dictation)
        if ("电视" in lower or "投屏" in lower) and not any(w in lower for w in ("空调", "截图", "录屏", "代码", "文件")):
            if "投屏" in lower:
                if any(w in lower for w in ("退出", "关闭", "关掉", "停止", "结束", "回主页", "回桌面", "回首页")):
                    return [("tv", "home", {})]
                if "笔记本" in lower or "air" in lower or "secondary" in lower:
                    return [("tv", "stream_secondary", {})]
                if "主机" in lower or "电脑" in lower or "primary" in lower or "打开" in lower or lower.startswith("投屏"):
                    return [("tv", "stream_primary", {})]
            if "回主页" in lower or "回桌面" in lower or "回首页" in lower or "退出" in lower:
                return [("tv", "home", {})]
            if any(w in lower for w in ("取消静音", "解除静音", "打开声音", "恢复声音", "恢复音量")):
                return [("tv", "unmute", {})]
            if "静音" in lower:
                return [("tv", "mute", {})]
            if any(w in lower for w in ("输入源", "信号源", "切换源", "换源")):
                return [("tv", "source", {})]
            if "菜单" in lower:
                return [("tv", "menu", {})]
            if ("音量" in lower or "声音" in lower) and any(w in lower for w in ("大", "高", "加", "升")):
                return [("tv", "volume_up", {})]
            if ("音量" in lower or "声音" in lower) and any(w in lower for w in ("小", "低", "减", "降")):
                return [("tv", "volume_down", {})]
            if any(w in lower for w in ("关闭", "关掉", "关上", "关了", "关机", "待机", "没有关", "没关")) or lower.startswith("关") or lower.endswith("关"):
                return [("tv", "off", {})]
            if any(w in lower for w in ("打开", "开启", "唤醒", "开机", "没有开", "没开")) or lower.startswith("开") or lower.endswith("开"):
                return [("tv", "on", {})]

        # 2. Displays (Primary / Secondary / Remote Mac / Local All, supporting multi-target)
        disp_targets, matched_disp_aliases = self._find_display_targets(lower)
        if disp_targets:
            bright_m = re.search(r"亮度.*?(?P<lvl>\d{1,3}|一百|[一二两三四五六七八九]?十[一二三四五六七八九]?)[%％]?", lower)
            if bright_m:
                lvl = parse_spoken_int(bright_m.group("lvl"))
                if lvl is not None and 0 <= lvl <= 100:
                    cmds = [(t, "brightness", {"value": lvl}) for t in disp_targets if t in ("primary", "secondary", "remote_mac")]
                    if cmds:
                        return cmds
            disp_op = self._detect_on_off(lower)
            if disp_op in ("on", "off"):
                return [(t, disp_op, {}) for t in disp_targets]
            if allow_followup and len(disp_targets) == 1:
                last_disp = self.state.get("last_display_op")
                if isinstance(last_disp, dict):
                    recent_op = str(last_disp.get("op") or "")
                    recent_ts = last_disp.get("ts")
                    if recent_op in ("on", "off") and type(recent_ts) in (int, float) and 0 <= time.time() - recent_ts <= 45.0:
                        leftover = lower
                        for alias in sorted(matched_disp_aliases, key=len, reverse=True):
                            leftover = leftover.replace(alias, "")
                        leftover = re.sub(r"(?:还有|也是|也|还|只剩|就|个|这|那|全部|两个|三个)", "", leftover).strip()
                        if not leftover:
                            return [(disp_targets[0], recent_op, {})]

        # 2b. Explicit Phone & Computer Fleet Commands
        is_audio = bool(re.search(r"静音|声音|音量", lower))
        fleet_hit = self._match_fleet_target(lower, audio=is_audio)
        # If an audio label was the only possible device, neither that
        # alias nor the active phone is an unambiguous recipient.
        if is_audio and not fleet_hit:
            alias = self._match_fleet_target(lower)
            if alias:
                # An otherwise ambiguous alias can still explicitly name
                # a device for a non-audio action, e.g. “声音截图”.
                suffix = cleaned_lower.removeprefix(alias[2])
                single = re.fullmatch(
                    r"截图|截屏|电量|返回|锁屏|回主页|回桌面|回首页|多任务|上滑|下滑|左滑|右滑|确认|确定|"
                    r"(?:打开|启动|进入|(?:执行|运行)快捷指令)([a-z0-9_.\-一-龥]+)", suffix)
                name = (single[1] or "") if single else ""
                if (suffix != cleaned_lower and single
                        and not re.search(r"静音|声音|音量|截图|截屏|打开|关闭|切换|执行|运行", name)
                        and not self._compound_shortcut(name)
                        and not self._has_fleet_action_tail(alias[0], name)):
                    direct = self._parse_fleet_action_for_target(alias[0], effective_raw, lower, is_explicit_target=True)
                    if direct and all(cmd[1] not in ("mute_on", "unmute", "mute", "set_volume", "volume_up", "volume_down")
                                      for cmd in direct):
                        return direct
                return []
        if fleet_hit is not None:
            res = self._parse_fleet_action_for_target(fleet_hit[0], effective_raw, lower, is_explicit_target=True)
            if res or "快捷指令" in lower:
                return res

        # 2c. Standalone local Mac open-app ("打开备忘录" / "切换到微信") & window voice commands
        if self._is_local_mac_active(active_target):
            m_open_local = re.match(
                r"^(?:打开|开启|启动|切到|切换到|进入|去)(?P<app>[A-Za-z0-9._\u4e00-\u9fff]+)$",
                lower,
            )
            if m_open_local:
                resolved = self._resolve_local_mac_app_alias(m_open_local.group("app"))
                local_id = self._local_computer_id()
                if resolved and local_id:
                    return [(local_id, "open_app", {"app": resolved[0]})]

        if any(w in lower for w in ("左屏", "右屏", "窗口全屏", "切换屏幕焦点")):
            local_id = "local_mac" if "local_mac" in (self.config.get("computers") or {}) else next(iter(self.config.get("computers") or {}), "")
            if local_id:
                res = self._parse_fleet_action_for_target(local_id, effective_raw, lower, is_explicit_target=False)
                if res:
                    return res

        # 3. Air Conditioners (explicit AC name/word OR standalone HVAC controls like "制冷26度" / "高风" / "打开扫风")
        has_ac_noun = ("空调" in lower) or bool(re.search(r"aux|奥克斯|松下", lower)) or (self._match_configured_ac_alias(lower) is not None)
        has_hvac_kw = bool(re.search(r"制冷|制热|暖风|除湿|扫风|风向|风速|低风|中风|高风|强风|弱风", lower))
        has_temp_phrase = bool(re.search(r"(?:温度|升温|降温)|(?:调到|调成|设为|开到)(?:\d{2}|[一二三]十[零〇一二三四五六七八九]?)度", lower))
        if has_ac_noun or has_hvac_kw or has_temp_phrase:
            if re.search(r"\d+\.\d+", cleaned_lower):
                return []
            ac_targets = self._find_ac_targets(lower)
            if not ac_targets:
                fallback = self._resolve_ac_alias(lower)
                if fallback:
                    ac_targets = [fallback]
            if ac_targets:
                if (any(w in lower for w in ("关闭", "关掉", "关上", "关了", "关机", "关空调", "没有关", "没关")) and "扫风" not in lower):
                    return [(ac_id, "off", {}) for ac_id in ac_targets]
                if has_ac_noun and (lower.startswith("关") or (lower.endswith("关") and not lower.endswith("开关"))) and "扫风" not in lower:
                    return [(ac_id, "off", {}) for ac_id in ac_targets]

                fan: str | None = None
                if any(w in lower for w in ("高风", "大风", "强风", "风速高", "风速大", "风速最大", "最大风")):
                    fan = "high"
                elif any(w in lower for w in ("中风", "风速中", "中等风")):
                    fan = "medium"
                elif any(w in lower for w in ("低风", "小风", "弱风", "轻风", "风速小", "风速低", "最小风")):
                    fan = "low"
                elif any(w in lower for w in ("自动风", "风速自动")):
                    fan = "auto"
                elif "风速" in lower or (("调风" in lower or "换风" in lower) and "风向" not in lower):
                    fan = "cycle"

                swing: str | None = None
                if "风向" in lower:
                    swing = "direct"
                elif "扫风" in lower:
                    if any(w in lower for w in ("关闭扫风", "关掉扫风", "关了扫风", "停扫风", "停止扫风", "取消扫风")):
                        swing = "off"
                    else:
                        swing = "on"

                extra: dict[str, Any] = {}
                if fan is not None:
                    extra["fan"] = fan
                if swing is not None:
                    extra["swing"] = swing

                if any(w in lower for w in ("升温", "调高", "高一点", "热一点", "加一度")):
                    return [(ac_id, "temp_up", dict(extra)) for ac_id in ac_targets]
                if any(w in lower for w in ("降温", "调低", "低一点", "冷一点", "减一度")):
                    return [(ac_id, "temp_down", dict(extra)) for ac_id in ac_targets]

                mode = None
                for zh, code in (("制冷", "cool"), ("制热", "heat"), ("暖风", "heat"), ("除湿", "dry"), ("自动", "auto"), ("送风", "fan")):
                    if zh in lower:
                        mode = code
                        break
                temp_match = re.search(r"(?<![.\d])(?P<t>\d{2}|[一二三][十][零〇一二三四五六七八九]?)(?![.\d])(?:度|°c|c)?", lower)
                temp = parse_spoken_int(temp_match.group("t")) if temp_match else None
                if temp is not None and 16 <= temp <= 32:
                    return [(ac_id, mode or "set_temp", {"mode": mode, "temp": temp, **extra}) for ac_id in ac_targets]
                if mode is not None:
                    return [(ac_id, mode, {"mode": mode, **extra}) for ac_id in ac_targets]
                if fan is not None:
                    return [(ac_id, "fan_speed", dict(extra)) for ac_id in ac_targets]
                if swing is not None:
                    return [(ac_id, "swing", dict(extra)) for ac_id in ac_targets]
                if any(w in lower for w in ("开关", "切换电源", "切换开关")):
                    return [(ac_id, "toggle", {}) for ac_id in ac_targets]
                if any(w in lower for w in ("打开", "开启", "开机", "开空调", "没有开", "没开")) or lower.startswith("开") or lower.endswith("开"):
                    return [(ac_id, "on", {}) for ac_id in ac_targets]

        # 4. Generic custom_devices aliases (universal webhooks / raw IR / Mi Remote)
        for dev_id, cfg in (self.config.get("custom_devices") or {}).items():
            aliases = [str(cfg.get("name") or dev_id)] + [str(a) for a in (cfg.get("aliases") or [])]
            matched_alias = next((a.lower() for a in sorted(aliases, key=len, reverse=True) if a and a.lower() in lower), None)
            if not matched_alias:
                continue
            actions = cfg.get("actions") or {}
            if any(w in lower for w in ("关闭", "关掉", "关上", "关了", "关", "没有关", "没关")) and "off" in actions:
                return [(dev_id, "off", {})]
            if any(w in lower for w in ("打开", "开启", "开", "启动", "没有开", "没开")) and "on" in actions:
                return [(dev_id, "on", {})]
            if "toggle" in actions:
                return [(dev_id, "toggle", {})]

        # 5. Active target context fallback (when remote is locked onto a phone or remote Mac)
        if active_target and active_target not in ("local", "local_mac"):
            res = self._parse_fleet_action_for_target(active_target, effective_raw, lower, is_explicit_target=False)
            if res:
                return res
        return []

    # Without ASR punctuation, distinguish a lexical word starting in 框 from a
    # reference to an input field. 选中/选择 are operations, not part of 框选.
    _BOX_BODY_WORD = re.compile(r"^框(?:选(?!中|择|取)|架|图|格|线|定|住|出|框|形|体|子)")
    _BOX_DESCRIPTION = re.compile(
        r"^框(?:里(?:面)?|内|中|上|外|下|旁|左|右|前|后)(?:的)?"
        r"(?:(?:文字|文本|内容|字符|说明|标题|字体|图案|图片)(?:的)?"
        r"(?:颜色|边距|间距|留白|布局|宽度|高度|大小|尺寸|样式|格式|位置|对齐|粗细|长度|数量|行距|字距|字号|背景)?|"
        r"颜色|边距|间距|留白|布局|宽度|高度|大小|尺寸|样式|打开(?:电视|音乐))"
        r"(?:[。.!！]*|[：:]\S.*)"
    )
    # A quotation introduces its own body, including phrases such as 关闭应用.
    # It never makes an unquoted device command into an input verb.
    _BOX_QUOTE = re.compile(
        r"^框(?:里(?:面)?|内|中|上)(?:写着|显示着|印着)[：:]?(?P<caption>.+)"
    )
    _CAPTION_BOUNDARY = re.compile(r"[，,、。.!！；;：:]+|接下来")
    _CAPTION_REQUEST = re.compile(
        r"(?:把|将)(?:这|那|上述|前面|刚才|上面|它|他|她|其|内容|文字|原文|所有|全部|这个|当前|输入框)|"
        r"帮我|给我|替我|麻烦|我想|我要|你能|可否|能否|能不能|可不可以|"
        r"(?:请|再)(?=按|把|将|去|点|敲|开|关|切|调|打|填|输|写|发|改|换|删|清|选|移|替|用)"
    )
    _CAPTION_EDIT = re.compile(
        r"选中|全选|选取|删(?:掉|除|去|了|光|完)|清空|清除|移除|去掉|擦掉|"
        r"(?:替换|改|换|修改|更改)(?:成|为|掉)|替换|退格|回车|按下|点击|"
        r"撤销|重做|复制|粘贴|剪切|移动|插入"
    )
    _CAPTION_KEY_HINT = re.compile(r"^(?:请)?(?:按|敲)(?:下|一下)?(?:回车|退格|空格|确认|返回)(?:键)?$")

    # After a clause break, an unquoted 把/将 is ambiguous. Accept a complete
    # reading as prose, never just a word prefix: e.g. 把手 + 变成红色了
    # (subject and predicate), not 把 + 手链 + 变成金色 (object and edit).
    # The explicit 输入： form is lossless for open-ended dictation.
    _CAPTION_PROSE = re.compile(
        # A subject immediately followed by a state or narrative predicate.
        r"(?:把手|把柄|把戏|将军|将士|将领)(?:已经|终于|又|都|也|仍然|还是|很|有点|太)*"
        r"(?:坏|松|掉|断|破|歪|脏|湿|旧|凉|烫|脱落|生锈|损坏|漂亮|牢固|结实|冰凉|"
        r"回来|归来|凯旋|出发|出征|胜利|获胜|上马|下马|出战|"
        r"变(?:成了.+|.+了)|(?:变得|是).+|(?:调整|改变|完成|赢得|取得|做出|下达|带领|率领)了.+)(?:了|啦|的)?|"
        # 把握 + a noun phrase, not an arbitrary span ending in a noun.
        # Keep modifiers, quantifiers and sentence particles separate.
        r"把握(?:好|住)?(?:(?:手[中里头边上]|眼前|目前|当前|身边|难得|宝贵|变化|自己|我们|现在|工作|学习|生活|人生|属于自己)的)?"
        r"(?:(?:这|那|每|最后|又)?(?:一|两|几|三|[0-9]+)?(?:次|个|份|段|分|秒|种|天|刻))?"
        r"(?:(?:难得|宝贵|重要|关键|来之不易|改变命运)的)?"
        r"(?:(?:学习|实践|交流|成长|进步|锻炼|工作|合作|发展|培训|提升|实习|就业|面试|展示|比赛|创业|投资|沟通)?机会|"
        r"时机|时间|机遇|现在|当下|今天|未来|命运|人生|方向|节奏|原则|分寸|尺度|趋势|重点|主动权|每一天|每一刻|每一分钟)"
        # Final 呢 is screened as a question before caption parsing. Only
        # an internal particle (before another clause) can reach this rule.
        r"(?:吧|啊|呀|哦|啦|呢|了)?|"
        # Future time followed directly by a predicate or directional phrase.
        r"将来(?:再|一定|也|还|都|就|可能|总|肯定|或许)*"
        r"(?:见面?|相聚|重逢|再会|有缘|可期|(?:会|能|可以|要|想|是|有|变成|变得|成为).+|"
        r"(?:往|向|朝).+(?:走|去|前进|迈进|发展|出发|努力))(?:了|吧|的)?"
    )

    # An explicit editing predicate inside the object of 把握, or after
    # a modal such as 会, invalidates the prose reading (将来会议标题加粗).
    _CAPTION_RESULT = re.compile(
        r"设(?:为|成|置)|调(?:为|成)|裁(?:成|剪)|加(?:粗|边框|下划线)|居中|标红|打码|脱敏|"
        r"遮住|隐藏|导出|对齐|分栏|涂黑|高亮|缩放|放大|缩小"
    )

    # Locate the degree complement independently of what follows. A final
    # 了 on 就行了 or on a later operation does not complete the state.
    _CAPTION_AMOUNT = re.compile(
        r"[一两三四五六七八九十几半0-9]{1,6}(?:点点?儿?|些|号|档|级|度|倍|成|分|格|毫米|厘米|像素|%|％)|"
        r"点点?儿?|些|一丢丢|少许|一下|一截|一圈"
    )
    _CAPTION_FOLLOWUP = re.compile(
        r"再|保存|提交|确认|应用到|就(?:好|行|可以|够|对)|即可|就这样|可以了|行了|够了|"
        r"(?:吧|好吗|行吗|可以吗|好不好)$"
    )

    # Recognize an actual key target, not the noun 按键 in a simile. The
    # count/hold belongs to the action even when ASR omits the pause.
    _CAPTION_KEY_COMMAND = re.compile(
        r"(?:按|敲)(?:住|下|着|动|击|压|一下子|(?:[0-9一二两三四五六七八九十几]+)(?:下|次|遍|秒))*"
        # Once the verb targets the keyboard, a free-form key description
        # (键盘上那个空格键, 键盘上的F1键) cannot turn it back into prose.
        r"(?:键盘|空格|回车|退格|确认|返回|删除|换行|方向键|制表|退出键|取消键|"
        r"[上下左右]键|enter|space|tab|esc|backspace)",
        re.IGNORECASE,
    )

    @staticmethod
    def _caption_state(predicate: str) -> str:
        # A degree adverb modifies a following state (一点点发烫). The
        # same amount after a state (亮一点) is handled below instead.
        return re.sub(
            r"^(?:稍微|稍稍|略微|略|稍)?(?:有?(?:一点点?儿?|一些)|有(?:点点?儿?|些)|十分)(?=.)",
            "", predicate.rstrip("啊呀哦啦哈"),
        )

    @classmethod
    def _caption_adjustment(cls, predicate: str, *, imperative: bool, linked: bool) -> bool:
        if not predicate or cls._CAPTION_FOLLOWUP.search(predicate):
            return True
        for press in cls._CAPTION_KEY_COMMAND.finditer(predicate):
            # In 一按键盘就亮了, the keyboard is the trigger of an observed
            # response. Exempt only this press and a complete result clause,
            # never an appended key command or an arbitrary continuation.
            if (predicate[:press.start()] == "一" and press.group() in ("按键盘", "敲键盘")
                    and re.fullmatch(r"就(?:会)?(?:自动)?(?:亮|亮起|亮起来|发光|亮灯|闪烁|熄灭|变亮|变暗)了?[啊呀哦啦哈]*",
                                     predicate[press.end():])):
                continue
            return True
        # All state readings use identical normalization, after checking
        # for a trailing operation on the original clause.
        state = cls._caption_state(predicate)
        if linked and not cls._CAPTION_LINKED_STATE.fullmatch(state):
            imperative = True
        amount = cls._CAPTION_AMOUNT.search(state)
        if amount:
            before, after = state[:amount.start()], state[amount.end():]
            # 更亮了一些 / 亮一点了. Any other tail is unresolved and
            # must not be silently included in a write or a target switch.
            return not (before and (after == "了" or (before.endswith("了") and not after)))
        if imperative or state.startswith(("更", "稍微", "稍")):
            return not state.endswith("了")
        return False

    _CAPTION_LEAD = re.compile(
        r"^(?:先|再|就|请[你您]?|现在|接下来|然后|麻烦[你您]?|帮我|给我|替我|顺便|同时|接着|直接|最后|"
        r"马上|立刻|立即|赶快|赶紧|尽快|快点儿?|快|立马|迅速|务必|一定要|一下子?|稍微|你|您|帮忙|劳驾|烦请|拜托)+"
    )
    # A caption without an explicit 输入： delimiter is not a free-text
    # field parser. Accept only complete typed values so even a suffix
    # without a pause (明天按空格) cannot be absorbed into the field.
    _CAPTION_NUM = r"[0-9零〇一二两三四五六七八九十百]{1,4}"
    _CAPTION_DATE = (
        r"(?:今[天日]|明[天日]|后天|大后天|昨天|前天|本月|下月|月底|年底|"
        r"(?:这|本|上上?|下下?)?(?:周|星期|礼拜)[一二三四五六日天末]?|"
        rf"(?:{_CAPTION_NUM}年)?(?:{_CAPTION_NUM}月)?{_CAPTION_NUM}[日号]|"
        r"(?:[0-9]{4}[-/])?[0-9]{1,2}[-/][0-9]{1,2})"
    )
    _CAPTION_PERIOD = r"(?:凌晨|早晨|早上|上午|中午|午后|下午|傍晚|晚上|晚间|夜间)"
    _CAPTION_CLOCK = rf"{_CAPTION_NUM}(?:点|时)(?:半|一刻|三刻|整|{_CAPTION_NUM}分?)?"
    _CAPTION_TIME = rf"(?:{_CAPTION_PERIOD}(?:{_CAPTION_CLOCK})?|{_CAPTION_CLOCK})"
    # Bare speech paths have no quoting boundary. Require each segment to
    # end on a known folder name, never an unrestricted run after a slash.
    _CAPTION_FOLDER = (
        r"(?:[/／](?:项目|资料|工作|个人|学习|文档|文件|文件夹|图片|照片|视频|下载|备份|报告|数据|"
        r"素材|草稿|归档|测试|设计|源码|代码|表格|合同|会议|记录|笔记|附件|作业|模板|共享|音乐|临时)"
        r"(?:[0-9]{1,4}|[A-Za-z])?){0,8}"
    )
    _CAPTION_LOCATION = (
        r"(?:全部|所有)(?:页面|项目|设备|文件|文档|窗口|应用|内容|图片|设置|幻灯片)?|"
        r"(?:本地|系统|默认|个人|共享|云端|手机|电脑)?"
        r"(?:桌面|文档|下载|图片|照片|相册|文件|服务器|后台|草稿箱|回收站|云盘|网盘|硬盘|目录|剪贴板|备忘录)"
        r"(?:文件夹|目录|根目录|里|中)?|本机|本地|云端|iCloud(?:云盘)?"
    )
    _CAPTION_RECEIPT = re.compile(
        r"(?:现在|目前|刚才|刚刚|已经|刚|现已|已)?(?:"
        r"(?:保存|提交)(?:成功|失败|完成|完毕|中|完了|好了)(?:了)?|"
        r"(?:保存|提交)(?:日期|时间|期限|截止时间|状态|进度|路径|位置|格式|次数|结果)|"
        r"(?:保存|提交)(?:日期|时间|期限|截止时间)(?:是|为|在)"
        rf"(?:{_CAPTION_DATE}(?:{_CAPTION_TIME})?|{_CAPTION_TIME})|"
        rf"(?:保存|提交)(?:路径|位置)(?:是|为|在)(?:{_CAPTION_LOCATION}){_CAPTION_FOLDER}|"
        r"(?:保存|提交)(?:状态|进度|次数|结果|格式)(?:是|为)(?:成功|失败|完成|已完成|未完成|进行中|处理中|待审核|已提交|"
        rf"已保存|通过|未通过|百分之{_CAPTION_NUM}|{_CAPTION_NUM}(?:次|%|％)?|PDF|PNG|JPG|JPEG|TXT|DOCX)|"
        rf"(?:应用到|保存到|提交到)了(?:{_CAPTION_LOCATION}))[啦呀啊哦哈嘛]*", re.IGNORECASE
    )

    # Only a complete physical description can turn a bare 就 from a
    # request into a narrative link without a completion marker. Keep this
    # exception local: it must not consume an appended key or edit request.
    _CAPTION_PROPERTY = (
        r"(?:冰凉(?:刺骨)?|冰冷|冰|凉|冷|滚烫|烫手|烫|发烫|发热|热|温暖|暖和|暖|温热|"
        r"光滑|粗糙|平滑|湿滑|潮湿|湿润|干燥|干净|黏糊糊|黏|松动|牢固|结实|坚固|"
        r"僵硬|灵活|沉重|轻便|生锈|破旧|陈旧|明亮|暗淡|透明|光亮|漂亮|好看|清晰|模糊|"
        r"通红|[红黄蓝绿白黑灰紫]色?|[湿脏滑松紧亮暗大小粗细长短软硬轻重])"
    )
    _CAPTION_LINKED_STATE = re.compile(
        rf"(?:又{_CAPTION_PROPERTY}又{_CAPTION_PROPERTY}|"
        rf"(?:很|非常|格外|特别|异常|越来越)?{_CAPTION_PROPERTY})"
    )

    def _caption_has_action(self, part: str, active_target: str | None, *, connector: str) -> bool:
        # Keep the original clause for distinguishing a receipt from a
        # request. Only strip leading modifiers for verb recognition.
        # Standalone words such as 你 and 快 have no following verb.
        action = self._CAPTION_LEAD.sub("", part) or part
        if action.startswith(("保存", "提交", "应用到")):
            if not self._CAPTION_RECEIPT.fullmatch(part):
                return True
        # 把/将 mark a requested operation, even if the editor verb is
        # outside our vocabulary. Check before the ordinary filler pass.
        # A sequence or imperative prefix can make a completed state sound
        # like an edit. Keep the distinction between punctuation and a join.
        if action.startswith("把手变得"):
            lead = part[:len(part) - len(action)]
            predicate = action.removeprefix("把手变得")
            imperative = lead not in ("", "就") or connector == "再把" or connector.endswith("再")
            if self._caption_adjustment(predicate, imperative=imperative, linked=lead == "就"):
                return True
        elif (connector or action != part) and action.startswith("把手变"):
            return True
        if action.startswith(("把", "将")):
            if not self._CAPTION_PROSE.fullmatch(action) or self._CAPTION_RESULT.search(action[2:]):
                return True
        action = self._strip_zh_filler(action)
        if not action or self._VOICE_REFUSED_ACTION.search(action):
            return True
        if re.match(r"请|再|把|将|按|敲|改|删|清|换|点|选|滑|移|发|输|写|填|切|(?:向|往)?[上下左右](?:滑|滚)", action):
            return True
        return bool(self._parse_single_clause(action, active_target=active_target))

    def _caption_parts(self, text: str) -> Iterator[tuple[str, str]]:
        """Return original clauses plus their spoken connector, empty for punctuation."""
        def split_pause(span: str, connector: str) -> Iterator[tuple[str, str]]:
            start = 0
            for pause in self._CAPTION_BOUNDARY.finditer(span):
                yield span[start:pause.start()], connector
                start = pause.end()
                connector = pause.group() if pause.group() == "接下来" else ""
            yield span[start:], connector

        start = 0
        connector = ""
        for boundary in self._voice_boundaries(text):
            # The shared scanner consumes either punctuation, a spoken join,
            # or both. It leaves exclamation marks at a zero-width break.
            yield from split_pause(text[start:boundary.start()].rstrip("!！"), connector)
            connector = "".join(c for c in boundary.group() if c.isalpha())
            start = boundary.end()
            if boundary.group().endswith(("再把", "再将")):
                start -= 1  # retain 把/将 in the next clause
        yield from split_pause(text[start:], connector)

    def _plain_caption(self, caption: str, active_target: str | None) -> bool:
        for number, (part, connector) in enumerate(self._caption_parts(caption.rstrip("。.!！"))):
            if number == 0 and self._CAPTION_KEY_HINT.fullmatch(part):
                continue
            if (not part or self._CAPTION_REQUEST.search(part) or self._CAPTION_EDIT.search(part)
                    or self._VOICE_NEGATIVE_WORD.search(part)):
                return False
            if number and self._caption_has_action(part, active_target, connector=connector):
                return False
            if not number:
                # ASR can omit the pause before 先. Check the possible second clause.
                left, join, right = part.partition("先")
                # 先 can also lead the first clause. Only treat an initial
                # 先 as a sequencer here when an object marker follows it,
                # so a literal opening such as 先生 or 先进 stays intact.
                if join and right and (left or right.startswith(("把", "将"))):
                    if self._caption_has_action(join + right, active_target, connector=join):
                        return False
        return True

    _INPUT_TITLE = re.compile(r"[^：:？?。！!]+[：:][^：:？?。！!，,]+.*")
    # The interrogative, rather than a list of possible nouns and classifiers,
    # identifies a request for a value. A colon always introduces literal text.
    _ASKED_FIELD_VALUE = re.compile(
        r"^(?:到底|应该|需要|要|可以|能|该|一下|点|些)*"
        r"(?:什么|啥|哪(?!怕|吒)|多少|几(?:个|位|条|行|项|段|种|组|次|字)|谁|怎么|如何|为何|为什么)"
    )

    def _field_rejection(self, marker: re.Match[str], body: str, active_target: str | None) -> str | None:
        compact = re.sub(r"\s+", "", body)
        if marker["field"] == "输入框":
            # A complete title and subtitle supply the requested text, even
            # when the title itself begins with an interrogative word.
            if not self._ASKED_FIELD_VALUE.match(compact):
                return None
            if "?" in compact or "？" in compact or self._VOICE_QUESTION_SUFFIX.search(compact):
                return "question"
            return None if self._INPUT_TITLE.fullmatch(compact) else "question"
        if marker["verb"] != "输入" or marker["sep"].strip() or not compact.startswith("框"):
            return None
        if self._BOX_BODY_WORD.match(compact):
            return None
        # Status words (e.g. 电量) are read-only actions elsewhere. They
        # cannot suppress an interrogative here, where the next action is a write.
        if ("?" in compact or "？" in compact or self._VOICE_QUESTION_SUFFIX.search(compact)
                or self._VOICE_QUESTION_WORD.search(compact) or self._voice_question(compact)
                or re.search(r"什么|啥|哪|多少|为何|怎么|如何|谁|几[个行字项]", compact)):
            return "question"
        # An unseparated descriptor must end here. Do not reinterpret an
        # unknown editing suffix (or a future synonym) as dictated text.
        if self._BOX_DESCRIPTION.fullmatch(compact):
            return None
        # A line break may separate an instruction from a caption. An
        # explicit input separator is required for multi-line box descriptions.
        quote = self._BOX_QUOTE.fullmatch(compact)
        if quote and not re.search(r"[\r\n]", body):
            prefix = marker.string[:marker.start("verb")]
            explicit_target = self._match_fleet_target(self._compact_input_prefix(prefix))
            destination = explicit_target[0] if explicit_target else active_target
            if self._plain_caption(quote["caption"], destination):
                return None
        return "field"

    # Unseparated 输入法 is otherwise a setting/operation or ambiguous. These
    # complete words mark literal prose; 输入： handles arbitrary text losslessly.
    _UNAMBIGUOUS_FA_TEXT = tuple(("法治 法律 法庭 法官 法式 法学 法国 法语 法规 法条 法人 法院 法医 法师 法则 法制 "
                                  "法理 法典 法案 法定 法务 法网 法拉 法宝 法子 法源 法门 法币 法事 法令 法老 法兰 法甲 法西斯").split())

    def _voice_input(self, raw: str, active_target: str | None) -> tuple[str, _VoiceCommand | None]:
        """Resolve a single input clause with the body already bounded by its first typing verb."""
        negative = self._VOICE_NEGATIVE_PREFIX.match(raw)
        if negative is not None:
            status, _ = self._voice_input(raw[negative.end():].lstrip(" \t，再,、。；;！？!?"), active_target)
            return ("declined", None) if status != "unmatched" else ("unmatched", None)
        if self._is_empty_local_app_input(raw) or self._is_empty_literal_input(raw):
            return ("empty", None)
        marker = self._first_input_marker(raw)
        if marker is not None:
            prefix = raw[:marker.start("verb")]
            body = marker.group("body").strip()
            explicit = ":" in marker.group("sep") or "：" in marker.group("sep")
            if not body:
                return ("empty", None)
            if not explicit:
                rejected = self._field_rejection(marker, body, active_target)
                if rejected:
                    return (rejected, None)
            if not explicit and marker["verb"] == "输入" and body.startswith("法"):
                if not body.startswith(self._UNAMBIGUOUS_FA_TEXT):
                    normalized = re.sub(r"[\s，,、。；;]", "", body)
                    if (self._voice_question(normalized)
                            or re.search(r"什么|啥|在哪|怎样|多少|几个|有无|能否|区别", normalized)):
                        return ("question", None)
                    return ("field", None)
            # Match questions *about the noun*, never an initial character of a
            # longer word (法律、法国), or an internal title such as 方式：如何...
            if not explicit and marker["verb"] == "输入":
                noun = re.match(r"(?:源|框|方式|设备|接口)\s*(.*)$", body, flags=re.S)
                if noun and not noun[1].startswith(("：", ":")):
                    if noun[1].startswith("的") and (self._voice_question(body)
                            or re.search(r"什么|在哪|怎样|多少|几个|有无|能否|区别", noun[1])):
                        return ("question", None)
                    rest = noun[1].removeprefix("的")
                    if re.match(
                        r"怎么|怎样|如何|为什么|为何|能否|是否|可不可以|可否|是不是|在哪里|在哪|是什么|有哪|"
                        r"哪|能不能|[吗么呢？?]", rest,
                    ) or (re.match(
                        r"设置|名称|切换|选择|状态|选项|图标|键盘|好用|坏了|不见|找不到|不能|无法|"
                        r"不工作|出错|有问题|支持|能用|可以|默认|不显示|打不开|没了|用不了|安装|卸载|"
                        r"换成|切到|打开|关闭|有几个|有什么|有多少|正常|没反应", rest,
                    ) and self._voice_question(body)):
                        return ("question", None)
            if self._voice_question(prefix):
                return ("question", None)
            if self._VOICE_CHOICE.search(prefix) or (not explicit and self._VOICE_CHOICE.search(body)):
                return ("choice", None)
            if not explicit and self._INPUT_PERMISSION.search(body):
                return ("question", None)
            if not explicit and re.fullmatch(r"(?:法(?:设置|名称)?|源|框|方式|设备|接口)[。.!！]*", body):
                return ("unknown_app", None)
        app_input, app_command = self._parse_local_app_input_clause(raw, active_target, marker)
        if app_command is not None:
            return ("app", app_command)
        literal_input, literal_command = self._parse_literal_input_clause(raw, active_target, marker)
        if literal_input:
            if marker is not None and not marker.group("body").strip():
                return ("empty", None)
            return ("literal", literal_command)
        if marker is not None:
            # Unknown destination is still input syntax. Never scan its body as a device command.
            prefix = raw[:marker.start("verb")]
            if self._VOICE_NEGATIVE_AFTER_TARGET.search(prefix + marker.group("verb")):
                return ("declined", None)
            return ("unknown_app", None)
        if app_input or self._starts_explicit_app_input(raw):
            return ("unknown_app", None)
        return ("unmatched", None)

    def _first_input_tail(self, raw: str) -> tuple[str, str] | None:
        first = self._first_input_marker(raw)
        # A field and its writing verb are one unit, even across 再、然后 or a pause.
        def start_of_input(marker: re.Match[str]) -> int:
            return marker.start("field") if marker["field"] == "输入框" else marker.start("verb")
        first_verb = start_of_input(first) if first is not None else len(raw)
        result = None
        for boundary in self._voice_boundaries(raw):
            if boundary.end() > first_verb:
                break
            head = raw[:boundary.start()].strip()
            remainder = raw[boundary.end():]
            tail = remainder.lstrip(" \t\r\n")
            if not head or not tail:
                continue
            candidate = self._first_input_marker(tail)
            if candidate is None:
                continue
            offset = boundary.end() + len(remainder) - len(tail)
            start = offset + start_of_input(candidate)
            if start <= first_verb:
                first_verb = start
                result = (head, tail)
        return result

    @staticmethod
    def _reject_voice_input(state: _VoiceParseState, status: str) -> list[_VoiceCommand]:
        if status == "declined":
            state.declined += 1
        elif status == "empty":
            state.rejection = "要输入的文本为空"
        elif status == "question":
            state.questions += 1
        elif status == "field":
            state.rejection = "没有写入。请先说目标，再说输入和正文，或在输入后加冒号。"
        elif status == "choice":
            state.rejection = "请选定一个输入目标，或者用冒号引出要输入的正文。本次没有执行。"
        elif status == "literal":
            state.rejection = "当前未选定可输入的远程设备，已取消输入"
        else:
            state.rejection = "没有识别出输入目标，请单独说要在哪个应用输入。"
        return []

    def parse_voice_commands(self, text: str, active_target: str | None = None) -> list[_VoiceCommand]:
        state = _VoiceParseState(strict=False)
        commands = self._parse_voice_commands(text, active_target, state)
        return [] if state.rejection or (state.strict and state.unmatched) else commands

    _TV_SOURCE = re.compile(
        r"(?:请|帮我|先|再|把|别|不要)*(?:(?:红米|小米)?电视(?:机)?(?:切换到?|切到|选择)|"
        r"(?:切换到?|切到|选择)(?:红米|小米)?电视(?:机)?的?)输入源(?:吧)?"
    )

    def _normalize_tv_source_clauses(self, raw: str) -> str:
        """Use the existing 信号源 action only for whole source-selection clauses.
        Never normalize anything after the first typing verb.
        """
        if "输入源" not in raw:
            return raw
        start = 0
        result = []
        for boundary in [*self._voice_boundaries(raw), None]:
            end = boundary.start() if boundary else len(raw)
            clause = raw[start:end]
            if self._TV_SOURCE.fullmatch(re.sub(r"\s+", "", clause).rstrip("。.!！")):
                clause = re.sub(r"输\s*入\s*源", "信号源", clause)
            elif self._first_input_marker(clause) is not None:
                break
            start = boundary.end() if boundary else end
            result.append(clause + (boundary.group() if boundary else ""))
        return "".join(result) + raw[start:]

    def _parse_voice_commands(
        self, text: str, active_target: str | None, state: _VoiceParseState,
    ) -> list[_VoiceCommand]:
        raw = re.sub(r"^(?:家庭语音助手|家庭助手|语音助手|hey\s*assistant|assistant)[ \t，,。.!！?？:：、~～]*", "",
                     (text or "").lstrip(" \t\r\n"), flags=re.I).lstrip(" \t\r\n").rstrip(" \t")
        if not raw:
            return []

        raw = self._normalize_tv_source_clauses(raw)
        tail = self._first_input_tail(raw)
        # "打开备忘录，然后输入" can be one app input, with no foreground action in between.
        # Resolve that known app only when it owns the first input verb and no other input precedes it.
        if tail is None or self._parse_local_app_input_clause(raw, active_target)[1] is not None:
            input_status, input_command = self._voice_input(raw, active_target)
            if input_command is not None:
                return [input_command]
            if input_status != "unmatched":
                return self._reject_voice_input(state, input_status)

        if tail is not None:
            head_raw, tail_raw = tail
            head_commands = self._parse_action_clauses(head_raw, active_target, state, allow_display_followup=False)
            if state.rejection:
                return []
            if state.unresolved_refusal or state.display_fragment or (state.strict and (state.questions or state.unmatched)):
                state.rejection = "前一条指令不明确，本次没有执行，请把操作和输入分开说。"
                return []
            provisional = active_target
            for target, op, args in head_commands:
                if (target, op) == ("control_target", "switch"):
                    provisional = str(args.get("text") or "local")
            status, command = self._voice_input(tail_raw, provisional)
            if status == "literal" and command is None and head_commands:
                local_id = self._local_computer_id()
                target, op, args = head_commands[-1]
                # A local open followed by untargeted dictation inherits that application.
                if self._is_local_mac_active(provisional) and target == local_id and op == "open_app":
                    body = self._untargeted_literal_body(tail_raw)
                    if body:
                        command = (target, "app_input_text", {"app": str(args["app"]), "text": body})
                        return head_commands[:-1] + [command]
            if command is not None:
                # App names select a local application, not a machine.
                # Only an explicit literal prefix resolves without a fallback.
                if state.needs_device_name(command[0]) and (
                    status != "literal" or self._parse_literal_input_clause(tail_raw, None)[1] != command
                ):
                    state.rejection = "请明确说出输入文字的设备，本次没有执行。"
                    return []
                return head_commands + [command]
            if status == "declined":
                state.declined += 1
                return head_commands
            return self._reject_voice_input(state, status)

        return self._parse_action_clauses(raw, active_target, state)

    def _has_fleet_action_tail(self, target: str, name: str) -> bool:
        """Check actions specific to the named phone, without dispatching them."""
        for join in re.finditer(self._DISPLAY_LINK + r"|并且?|及|再|顺便|同时|接着|然后|另外|后", name):
            raw = name[join.end():]
            for tail in dict.fromkeys((raw, self._strip_zh_filler(raw))):
                if re.match(r"点|按|滑|返回|调|关|开|启动|进入|电量|锁屏|"
                            r"回(?:到)?(?:主页|桌面|首页|主屏|上一级|上一页|上一层|上页)|回去|回退", tail):
                    return True
                if re.match(r"回车(?:键|[0-9一二两三四五六七八九十百几多]+(?:次|下)|按|敲|点|发送|确认|提交|换行|[吧啊呀哦啦呢了]*$)", tail):
                    return True
                if tail and self._parse_fleet_action_for_target(target, tail, tail, is_explicit_target=False):
                    return True
        return False

    def _compound_shortcut(self, compact: str) -> bool:
        for join in re.finditer(self._DISPLAY_LINK + r"|并|再|顺便|同时|接着|然后", compact):
            tail = compact[join.end():]
            # Parse the suffix without executing it. Do not recurse on a nested shortcut.
            action = self._strip_zh_filler(tail).rstrip("哦噢啊呀嘛啦咯哈哟喔呗~～了")
            # A takeover verb plus a known target stays a command even
            # when the speaker adds words after the device name.
            if (re.search(r"控制|遥控|接管|操作|切换到|切到", action)
                    and self._match_fleet_target(action.lower())):
                return True
            for candidate in dict.fromkeys((tail, action)):
                if "快捷指令" in candidate or (candidate and self._parse_single_clause(candidate, allow_followup=False)):
                    return True
            if self._VOICE_REFUSED_ACTION.search(tail) or self._detect_on_off(tail) or self._detect_on_off(action) or re.search(
                r"启动|运行|切到|切换|切歌|切屏|切回|回到本机|回到电脑|调|静音|休眠|锁屏|播放|暂停|[上下](?:一)?(?:首|曲|首歌)", tail,
            ):
                return True
        return False

    def _named_mac_command(self, clause: str) -> list[_VoiceCommand] | None:
        """An explicit computer plus a known app must not activate its display."""
        original = clause.strip(" 。!！")
        # Some uppercase Unicode characters lowercase to multiple code points.
        offsets = [i for i, char in enumerate(original) if not char.isspace() for _ in char.lower()]
        text = "".join(original.split()).lower()
        target_text = text.partition("快捷指令")[0]
        change = self._MAC_AUDIO_CHANGE.search(target_text)
        transition = change and "静音" in target_text and "快捷指令" not in text
        if transition:
            target_text = target_text[:change.start()]
            if re.fullmatch(r"(?:请|帮我|给我|把|将)*(?:小米|红米)?电视机?(?:的)?(?:(?:从|由)?静音(?:状态|模式)?)?", target_text):
                state = self._mute_destination(self._strip_zh_filler(text[change.end():]), "")
                return [("tv", "unmute", {})] if state == "unmute" else []
        hit = self._match_fleet_target(target_text, audio=bool(transition or re.search(r"静音|声音|音量", target_text)))
        if not hit:
            return [] if transition else None
        if hit[1] != "computer" and not transition:
            return None
        target, _, alias = hit
        name = re.escape(alias)
        # Bind the verb, explicit device and object before resolving
        # display power. Both CLI and application callers use this grammar.
        if hit[1] == "computer":
            verb_first = re.fullmatch(
                rf"(?:请|麻烦|帮我|给我|先)*(取消|解除|切换|打开|开启|关闭|关掉){name}(?:上)?(?:的)?"
                r"(静音(?:模式|开关)?)吧?", text)
            if verb_first:
                verb = verb_first[1]
                if verb == "切换":
                    return [(target, "mute", {})]
                return [(target, "mute_on" if verb in ("打开", "开启") else "unmute", {})]
        verb = r"打开|开启|启动|关闭|关掉|退出|(?:执行|运行)(?=快捷指令)"
        if hit[1] == "computer" and re.fullmatch(
            rf"(?:请|麻烦|帮我|给我|把|将|在|用)*{name}(?:上|的)?(?:静音(?:开关)?切换|切换静音(?:开关)?)",
            self._strip_zh_filler(text),
        ):
            return [(target, "mute", {})]
        audio = re.fullmatch(
            rf"(?:请|麻烦|帮我|给我|把|将|在|用)*{name}(?:上|的)?(?:把|将)?"
            r"(静音(?:模式|开关)?|声音)(打开|开启|关闭|关掉|恢复|取消|解除|开|关)吧?", text,
        )
        if audio:
            enabled = audio[2] in ("打开", "开启", "开", "恢复")
            return [(target, "mute_on" if enabled == audio[1].startswith("静音") else "unmute", {})]
        match = re.fullmatch(
            rf"(?:请|麻烦|帮我|给我)*(?:(?:在|用)?{name}(?:上)?({verb})|({verb}){name}(?:上的?|的)?)(.+)", text
        )
        if match and hit[1] != "computer":
            return []  # A phone transition cannot be a computer application.
        if not match:
            # A remote computer can also name its display. An audio
            # transition must not fall through to the display power parser.
            change = self._MAC_AUDIO_CHANGE.search(text)
            if "静音" in text and "快捷指令" not in text and change:
                # One named computer and at most one source state. Never
                # discard a refusal or a second device before the transition.
                prefix = text[:change.start()]
                polite = r"(?:请你?|麻烦你?|帮我|给我|现在|立刻|马上|先|直接|稍微|把|将|在|用)*"
                scope = re.fullmatch(
                    rf"{polite}{name}(?:上)?(?:的)?[，,]?{polite}"
                    rf"(?:(?P<object>声音|音量){polite}(?=从|由))?"
                    r"(?:(?P<source>从|由)?(?:正常)?(?P<label>非静音|静音|有声音?|声音|音量)(?:模式|开关|状态)?)?", prefix,
                )
                if scope is None:
                    return []
                subject = scope["object"] if scope["source"] else scope["label"]
                command = self._parse_fleet_action_for_target(
                    target, clause, self._strip_zh_filler(text), is_explicit_target=True,
                    audio_subject=subject or "",
                )
                if hit[1] == "phone":
                    if self.config["phones"][target].get("backend") != "android_adb":
                        return []
                    return [cmd for cmd in command if cmd[1] in ("mute_on", "unmute", "set_volume")]
                return [cmd for cmd in command if cmd[1] in ("mute_on", "unmute", "set_volume")]
            return None
        raw_app = match[3]
        app = raw_app.removesuffix("吧")
        action = match[1] or match[2]
        if action in ("打开", "开启", "关闭", "关掉"):
            direction = self._detect_on_off(action)
            if app in ("静音", "静音模式", "静音开关", "声音"):
                muted = (direction == "on") == app.startswith("静音")
                return [(target, "mute_on" if muted else "unmute", {})]
            if re.fullmatch(r"(?:所有|全部)?(?:电脑)?(?:屏幕?|显示器|双屏)", app):
                if target == self._local_computer_id():
                    return [(self._LOCAL_DISPLAY_GROUP, direction, {})]
                if target in self.config.get("displays", {}) and not app.startswith(("所有", "全部", "双")):
                    return [(target, direction, {})]
                return []
            if target == self._local_computer_id():
                if app in ("横屏", "竖屏", "主屏", "副屏"):
                    return self._shared_display_action([action + app]) or []
                if app in ("电视", "空调"):
                    return self._parse_single_clause(action + app, allow_followup=False)
        if (match[1] or match[2]) in ("关闭", "关掉", "退出"):
            return []  # No remote Mac quit action. Never substitute display power.
        exact = original[offsets[match.start(3)]:offsets[match.end(3) - 1] + 1]
        configured = self.config["computers"][target].get("apps") or {}
        aliases = {**MAC_APP_ALIASES, "计算器": "Calculator"}
        aliases.update({str(k).strip().lower(): str(v) for k, v in configured.items()})
        spellings = () if action in ("执行", "运行") else (exact.lower(), exact.lower().removesuffix("吧").rstrip())
        for spelling in dict.fromkeys(spellings):
            known = aliases.get(spelling)
            if not known:
                compact_name = "".join(spelling.split())
                candidates = {v for k, v in aliases.items() if "".join(k.split()) == compact_name}
                if len(candidates) > 1:
                    return []
                known = next(iter(candidates), None)
            if known:
                return [(target, "open_app", {"app": known})]
        if app.startswith("快捷指令") and len(app) > len("快捷指令"):
            # Keep the same matched span for the user-defined name, preserving
            # spaces and case. A missing or compound name is not executable.
            raw_name = original[offsets[match.start(3) + len("快捷指令")]:offsets[match.end(3) - 1] + 1]
            shortcut = raw_name.strip().removeprefix(":").removeprefix("：").strip()
            compact = re.sub(r"\s+", "", shortcut)
            if (not compact or re.fullmatch(r"[啊呀哦吧呢啦嘛呗:：,，、。.!！]+", compact)
                    or self._compound_shortcut(compact)):
                return []
            return [(target, "run_shortcut", {"app": shortcut})]
        return []

    def _starts_display_count(self, part: str) -> bool:
        compact = self._strip_zh_filler("".join(part.split()))
        return self._DISPLAY_COUNT.match(compact) is not None

    def _home_screen_action(self, chunk: str, active: str | None) -> list[_VoiceCommand]:
        text = "".join(chunk.split()).lower().rstrip("。！!")
        nav = r"返?回到?主屏(?:幕)?"
        shortcut = re.fullmatch(rf"(.*?)(?:执行|运行|打开)?快捷指令[:：]?({nav}.*)", text)
        action = re.fullmatch(rf"(.*?){nav}", self._strip_zh_filler(text))
        if not shortcut and not action:
            return []
        owner = self._strip_zh_filler((shortcut or action)[1])
        if owner:
            hit = self._match_fleet_target(owner)
            if not hit or not re.fullmatch(
                rf"(?:在|用|先|直接)*{re.escape(hit[2])}(?:上|里)?(?:先|直接)?", owner
            ):
                return []
            active = hit[0]
        if not active:
            return []
        if shortcut:
            name = shortcut[2]
            connector = self._DISPLAY_LINK + r"|并且?|再|顺便|同时|接着|然后|后"
            if (len(re.findall(nav, name)) != 1 or self._compound_shortcut(name)
                    or self._has_fleet_action_tail(active, name)
                    or re.search(rf"(?:{connector})(?:返|返?回(?:到?主?)?)?$", name.rstrip("啊呀哦吧呢啦嘛呗了咯哈哟噢喔"))):
                return []
            if active in self.config.get("computers", {}):
                # Preserve application aliases for 打开 and exact names
                # for 执行, using the existing Mac verb precedence.
                prefix = re.search(r"快\s*捷\s*指\s*令", chunk)
                if not prefix:
                    return []
                opening = re.sub(r"(?:先|直接)\s*(?=(?:执行|运行|打开)\s*$)", "", chunk[:prefix.start()])
                parsed = self._named_mac_command(opening + chunk[prefix.start():])
                return parsed if (parsed and parsed[0][0] == active
                                  and parsed[0][1] in ("open_app", "run_shortcut")) else []
            if self.config.get("phones", {}).get(active, {}).get("backend") != "iphone_mirroring":
                return []
            # Once ownership and action are known, the title must not
            # be reinterpreted as mirror, power or navigation commands.
            title = re.search(r"快\s*捷\s*指\s*令\s*[:：]?\s*(.+)$", chunk.rstrip(" 。！!"))
            if not title or "".join(title[1].split()).lower() != name:
                return []
            return [(active, "shortcut", {"app": title[1]})]
        return [(active, "home", {})] if active in self.config.get("phones", {}) else []

    def _paused_audio(self, first: str, second: str) -> list[_VoiceCommand] | None:
        """Bind a free-standing device name and one complete audio predicate."""
        subject = "".join(first.split()).lower()
        predicate = "".join(second.split()).rstrip("。！!")
        if not re.fullmatch(
            r"静音|打开静音|打开声音|关闭声音|关掉声音|关闭静音|关掉静音|取消静音|解除静音|恢复声音|"
            r"(?:调大|调小|调高|调低)(?:音量|声音)|(?:音量|声音)(?:调大|调小|调高|调低)", predicate
        ):
            return None
        named = self._match_fleet_target(subject, audio=True)
        if re.fullmatch(r"(?:小米|红米)?电视机?", subject):
            target = "tv"
        elif named and named[2] == subject:
            target = named[0]
            if named[1] == "phone":
                phone = self.config["phones"][target]
                if phone.get("backend") != "android_adb":
                    return []
                if predicate.startswith("打开") and predicate[2:] in (phone.get("apps") or {}):
                    return [(target, "open_app", {"app": predicate[2:]})]
        else:
            return None
        if predicate in ("静音", "打开静音", "关闭声音", "关掉声音"):
            if target == "tv" and predicate != "静音":
                return []  # The TV key is a toggle.
            op = "mute" if target == "tv" else "mute_on"
        elif "调" in predicate:
            op = "volume_up" if re.search(r"调大|调高", predicate) else "volume_down"
        else:
            op = "unmute"
        return [(target, op, {})]

    def _display_batches(self, parts: list[str], clause: str) -> Iterator[tuple[str, list[_VoiceCommand] | None, bool]]:
        """Bind a single predicate to its list without rebuilding the spoken text."""
        # A list delimiter binds more closely than a pause between actions.
        # Preserve it even when the same display name occurs more than once.
        breaks: list[str] = []
        offset = 0
        for part in parts:
            position = clause.find(part, offset)
            breaks.append(clause[offset:position].strip() if position >= 0 else "")
            if position >= 0:
                offset = position + len(part)
        i = 0
        while i < len(parts):
            first = parts[i]
            targets, rest, counts, ambiguous = self._display_parts(first)
            j = i + 1
            has_verb = bool(self._DISPLAY_POWER.fullmatch(rest))
            closed = False
            if targets and not ambiguous and not self._starts_display_count(first) and (not rest or has_verb):
                while j < len(parts):
                    named, tail, numbers, unclear = self._display_parts(parts[j], follows_target=True)
                    predicate = bool(self._DISPLAY_POWER.fullmatch(tail))
                    if unclear or (tail and not predicate):
                        if j > i + 1 and named and has_verb:
                            pauses = [k for k in range(i + 1, j + 1) if breaks[k] in ("，", ",")]
                            if pauses != [j]:
                                yield parts[i], None, False
                                return
                        break
                    if predicate and has_verb:
                        # Decide ownership of intermediate names before
                        # committing either adjacent display command.
                        if j > i + 1 and named:
                            pauses = [k for k in range(i + 1, j + 1) if breaks[k] in ("，", ",")]
                            if len(pauses) == 1:
                                j = pauses[0]
                            elif "都" in parts[j] or "一起" in parts[j]:
                                j = i + 1
                            elif not self._DISPLAY_POWER.match(self._strip_zh_filler(parts[j])):
                                yield parts[i], None, False
                                return
                        break
                    if not named and not predicate:
                        break
                    j += 1
                    if predicate:
                        closed = bool(numbers)
                        break
            if j == i + 1:
                # Only bind names left over after resolving display lists.
                if j < len(parts) and breaks[j] in ("，", ","):
                    audio = self._paused_audio(first, parts[j])
                    if audio is not None:
                        before = self._power_phrase(self._strip_zh_filler(parts[i - 1])) if i else ""
                        if not audio or "、" in breaks[i] or self._DISPLAY_JOIN.search(before):
                            yield first, None, False
                            return
                        yield first + breaks[j] + parts[j], audio, False
                        i = j + 1
                        continue
                yield first, [], False
            else:
                group = parts[i:j]
                # Group validation sees each individual fragment, including
                # counts, negations and questions, before any action runs.
                commands = self._shared_display_action(group)
                yield "，".join(group), commands or None, closed
            i = j

    def _parse_action_clauses(
        self, raw: str, active_target: str | None, state: _VoiceParseState, *, allow_display_followup: bool = True,
    ) -> list[_VoiceCommand]:
        if self._voice_question(raw):
            state.questions += 1
            return []
        if self._VOICE_CHOICE.search(raw):
            state.rejection = "请选定一个要执行的操作，本次没有执行。"
            return []
        # Use the regular clause scanner for every navigation sequence.
        # The CLI must not execute the first half of an unresolved pair.
        words = re.sub(r"[^\S\r\n]+", "", raw)
        navigation = r"返?回到?主屏幕?"
        joined = re.findall(navigation, re.sub(r"[，,、。；;！？!?\r\n]", "", words))
        if joined:
            # Check before the clause scanner consumes a final conjunction.
            # Keep particles and punctuation in the original shortcut name.
            check_tail = words.rstrip("，,、。；;！？!?~～啊呀哦吧呢啦嘛呗了咯哈哟噢喔")
            end = len(check_tail)
            # Peel off only trailing separators, then inspect their own
            # preceding clause. A name like 文件合并 is not a separator.
            for boundary in reversed(list(self._voice_boundaries(check_tail))):
                if boundary.end() != end:
                    break
                end = boundary.start()
            if end != len(check_tail):
                last_clause = self._split_voice_clauses(check_tail[:end], hard=True)
                if last_clause and "快捷指令" in last_clause[-1] and re.search(navigation, last_clause[-1]):
                    state.rejection = "快捷指令后还有未说完的操作，本次没有执行。"
                    return []
            if joined != re.findall(navigation, words):
                state.rejection = "请把回到主屏幕这项操作连在一起说，本次没有执行。"
                return []
            state.strict = True
        # A soft pause in an audio sequence must not let the legacy CLI
        # combine distinct devices or interpret a shortcut name as a TV verb.
        if re.search(r"[，,、]", raw) and re.search(r"静音|声音|音量", raw):
            state.strict = True
        raw_hard = self._split_voice_clauses(raw, hard=True)
        hard_clauses: list[str] = []
        _tag_q_re = re.compile(
            r"^(?:请问|那|这|你觉得|你看|觉得)?(?:可以吗|好吗|行吗|对吗|是吗|吗|么|呢|行不行|好不好|要不要|可以不可以|可不可以|能不能|是不是|对不对|准不准)[ \t?？。!！~～]*$"
        )
        for rc in raw_hard:
            if _tag_q_re.match(rc) and hard_clauses:
                hard_clauses[-1] = f"{hard_clauses[-1]}，{rc}"
            else:
                hard_clauses.append(rc)
        commands: list[tuple[str, str, dict[str, Any]]] = []
        seen: set[tuple[str, str, str]] = set()
        # Track the last requested state per physical target. A group command
        # can invalidate a prior individual command and vice versa.
        last_audio: dict[str, tuple[str, str, str]] = {}
        audio_target: str | None = None
        recent_state: dict[str, tuple[str, str, str]] = {}
        last_front: dict[str, tuple[str, str, str]] = {}
        last_switch: str | None = None
        provisional_target = active_target
        switched_phone: str | None = None
        previous_display: list[_VoiceCommand] = []
        count_closed = False
        for clause in hard_clauses:
            raw_subs = self._split_voice_clauses(clause, hard=False)
            sub_clauses: list[str] = []
            cursor = 0
            previous_start = 0
            previous_separator = ""
            local_app_exceptions: dict[str, str] = {}
            for sc in raw_subs:
                start = clause.index(sc, cursor)
                separator = clause[cursor:start].strip()
                cursor = start + len(sc)
                compact = "".join(sc.lower().split())
                change = self._MAC_AUDIO_CHANGE.search(compact)
                # Check the actual fragments, including newline boundaries.
                # A partial “从静音…” is not an action for the active phone.
                if ("快捷指令" not in compact and not change
                        and re.search(r"(?:从|由)(?:正常)?(?:非静音|静音|有声音?|声音|音量)", self._strip_zh_filler(compact))):
                    opening = re.fullmatch(r"(?:请|帮我|给我)*(?:打开|开启|启动)(.+)", compact)
                    known_app = opening and self._resolve_local_mac_app_alias(opening[1])
                    if known_app:
                        local_app_exceptions[sc] = known_app[0]
                    named = self._named_mac_command(sc) if not known_app else None
                    if not known_app and not (named and named[0][1] == "open_app"):
                        state.rejection = "请把设备名称和完整的声音切换操作连在一起说。"
                        return []
                if sub_clauses and "静音" in compact and change and "快捷指令" not in compact:
                    # Retain the original offsets and separators. A device
                    # after a list delimiter still belongs to that list.
                    joined = clause[previous_start:cursor]
                    audio = self._named_mac_command(joined)
                    before = "".join(sub_clauses[-2].split()) if len(sub_clauses) >= 2 else ""
                    # A device word in the destination (e.g. an alias
                    # named “声音”) cannot establish an independent target.
                    before = self._power_phrase(self._strip_zh_filler(before))
                    owner = self._match_fleet_target(compact[:change.start()], audio=True)
                    if owner and re.match(
                        rf"^(?:请你?|麻烦你?|帮我|给我|现在|立刻|马上|先|直接|稍微|把|将|在|用)*{re.escape(owner[2])}",
                        compact[:change.start()],
                    ):
                        audio = None
                    elif audio is not None and (
                        "、" in previous_separator or separator not in ("，", ",")
                        or self._DISPLAY_JOIN.search(before)
                    ):
                        state.rejection = "请分别说清屏幕列表和音量操作的电脑。"
                        return []
                    if audio and audio[0][1] in ("mute_on", "unmute", "set_volume"):
                        sub_clauses[-1] = joined
                        continue
                previous_start, previous_separator = start, separator
                if _tag_q_re.match(sc) and sub_clauses:
                    sub_clauses[-1] = f"{sub_clauses[-1]}，{sc}"
                else:
                    sub_clauses.append(sc)
            if local_app_exceptions and len(sub_clauses) > 1:
                state.strict = True  # Keep the validated application span intact.
            multi_verb_subs = sum(1 for s in sub_clauses if self._detect_on_off(self._strip_zh_filler(s.lower())) is not None) >= 2
            starts_with_switch = False
            if len(sub_clauses) >= 2:
                first_cmds = self._parse_single_clause(sub_clauses[0], active_target=provisional_target)
                starts_with_switch = any(t == "control_target" and op == "switch" for t, op, _ in first_cmds)
            # Each Mac voice clause selects its own device. Joining comma-separated actions and
            # aliases into one clause can make the last target receive the first action.
            strict_compound = state.strict and len(sub_clauses) >= 2
            continues_count = previous_display and sub_clauses and self._starts_display_count(sub_clauses[0])
            shared_display = self._shared_display_action(sub_clauses) if state.strict and not continues_count else []
            if shared_display is None:
                state.rejection = "屏幕数量和已明确的屏幕不一致，请逐一说出。"
                return []
            may_follow_up = allow_display_followup and len(hard_clauses) == len(sub_clauses) == 1 and not commands
            chunks = sub_clauses if not shared_display and (multi_verb_subs or starts_with_switch or strict_compound) else [clause]
            if strict_compound and not shared_display:
                batches = self._display_batches(chunks, clause)
            else:
                closed = bool(shared_display and len(sub_clauses) > 1 and self._starts_display_count(sub_clauses[-1]))
                batches = iter((part, shared_display, closed) for part in chunks)
            for chunk, bound_display, closed_group in batches:
                inherited_phone, switched_phone = switched_phone, None
                if bound_display is None:
                    state.rejection = "请确认每组屏幕的数量和操作，本次没有执行。"
                    return []
                cleaned = self._strip_zh_filler(chunk)
                continuation = "".join(cleaned.split()).lower()
                switch = re.fullmatch(r"(?:切换到|切到)(.+)", continuation)
                device = self._match_fleet_target(switch[1], audio=True) if switch else None
                if (audio_target and continuation not in ("恢复声音", "恢复音量")
                        and self._MAC_AUDIO_CHANGE.match(continuation)
                        and re.search(r"静音|声音|音量|有声", continuation)
                        and not (device and device[2] == switch[1])):
                    state.rejection = "请把声音切换的目标和操作连在一起说。"
                    return []
                if count_closed:
                    named, rest = self._display_fragment(chunk)
                    if named and not rest:
                        state.rejection = "前面的屏幕数量已经确认，请单独说下一项操作。"
                        return []
                    count_closed = False
                if (state.strict and previous_display and not bound_display
                        and self._starts_display_count(chunk)):
                    # In a mixed sequence, bind a repeated count only to
                    # the preceding complete power action, then close it.
                    extra, verb, counts, ambiguous = self._display_parts(chunk, follows_target=True)
                    physical = self._physical_displays([target for target, _, _ in previous_display])
                    if (not extra and not ambiguous and counts == {len(physical)}
                            and self._DISPLAY_POWER.fullmatch(verb)
                            and all(op == self._detect_on_off(verb) for _, op, _ in previous_display)):
                        count_closed = True
                        continue
                    state.rejection = "请明确说出每一步的屏幕名称，本次没有执行。"
                    return []
                negative = self._VOICE_NEGATIVE_PREFIX.match(cleaned)
                if negative:
                    if (self._has_ambiguous_refusal_join(cleaned)
                            or re.search(r"(?:时|时候|期间|之前|前|后|如果|的话)$",
                                         chunk.rstrip(" ，,、。；;！!.呢呀吧啊啦哦嘛"))):
                        state.rejection = "请分开说清楚不执行的操作和要执行的操作。"
                        return []
                    state.declined += 1
                    if not (self._is_complete_refusal(cleaned.rstrip(" ，,、。；;！!."))
                            or self._VOICE_REFUSED_ACTION.search(cleaned[negative.end():])):
                        state.unresolved_refusal = True
                    continue
                if self._voice_question(chunk):
                    state.questions += 1
                    state.unmatched.append(chunk)
                    continue
                if self._VOICE_NEGATIVE_AFTER_TARGET.search(cleaned):
                    state.rejection = "请把不执行的操作和要执行的操作分开说，本次没有执行。"
                    return []
                # The entire list may contain multiple independent actions.
                # A single fragment still uses the strict display grammar.
                display_action = bound_display or (self._shared_display_action([chunk]) if state.strict else [])
                if display_action is None:
                    state.rejection = "屏幕数量或范围与已点名的屏幕不一致，请逐一说出。"
                    return []
                if re.search(r"回到?主屏", continuation):
                    # Only a complete, explicitly owned navigation command
                    # may use this phrase. Never fall back to display power.
                    mac_command = self._home_screen_action(chunk, provisional_target if may_follow_up else inherited_phone)
                    if not mac_command:
                        state.rejection = "请说清回到主屏幕的手机或完整快捷指令名，本次没有执行。"
                        return []
                elif (continuation in ("恢复声音", "恢复音量") and audio_target
                        and audio_target == state.previous_device == provisional_target
                        and self.config.get("phones", {}).get(audio_target, {}).get("backend") == "android_adb"):
                    mac_command = [(audio_target, "unmute", {})]
                elif chunk in local_app_exceptions:
                    if not self._is_local_mac_active(provisional_target):
                        state.rejection = "请先明确要在哪台设备打开应用。"
                        return []
                    mac_command = [(self._local_computer_id(), "open_app", {"app": local_app_exceptions[chunk]})]
                else:
                    mac_command = self._named_mac_command(chunk) if state.strict and not display_action else None
                if mac_command == []:
                    state.rejection = "请明确说出电脑和应用名称，本次没有执行。"
                    return []
                if state.strict and not display_action and not mac_command and self._is_ambiguous_voice_clause(chunk):
                    state.rejection = "没有执行，请逐条说清每项操作和目标设备。"
                    return []
                parsed = mac_command or display_action or self._parse_single_clause(
                    chunk, active_target=provisional_target,
                    allow_followup=may_follow_up,
                )
                if state.strict and parsed and not display_action and not mac_command:
                    displays = [target for target, _, _ in parsed
                                if target in self.config.get("displays", {}) or target == self._LOCAL_DISPLAY_GROUP]
                    named, rest, counts, ambiguous = self._display_parts(chunk)
                    if (displays and any(op in ("on", "off") for _, op, _ in parsed)
                            and re.search(r"(?:打开|关闭|启动|开启|关掉|退出).+上的|(?:在|用).+上(?:打开|关闭|关掉|退出)", chunk)):
                        state.rejection = "请把应用和屏幕操作分开说，本次没有执行。"
                        return []
                    if (named and self._DISPLAY_POWER.search(rest)
                            and any(op not in ("on", "off") and (
                                target == "tv" or target in displays or target == "ac_all"
                                or target in self.config.get("air_conditioners", {})
                                or target in self.config.get("custom_devices", {})
                            ) for target, op, _ in parsed)):
                        state.rejection = "请把屏幕开关和其他操作分开说，本次没有执行。"
                        return []
                    if (named and any(op in ("on", "off") for _, op, _ in parsed)
                            and (not displays or (re.search(self._DISPLAY_LINK, cleaned)
                                                 and not self._DISPLAY_POWER.fullmatch(rest)))):
                        state.rejection = "请把屏幕和其他设备的操作分开说，本次没有执行。"
                        return []
                    physical = set(self._physical_displays(displays))
                    if displays and (
                        ambiguous or (counts and counts != {len(physical)})
                        or (named and physical != set(self._physical_displays(named)))
                    ):
                        state.rejection = "屏幕数量和已明确的屏幕不一致，请逐一说出。"
                        return []
                if not parsed:
                    if "快捷指令" in chunk:
                        state.rejection = "目标设备不支持或无法识别该快捷指令，本次没有执行。"
                        return []
                    if re.search(r"静音|声音|音量", chunk):
                        # The legacy CLI accepts independent Mac transitions
                        # separated by hard stops. Never drop a phone request.
                        owner = self._match_fleet_target("".join(cleaned.split()).lower(), audio=True)
                        if not (owner and owner[1] == "computer" and self._MAC_AUDIO_CHANGE.search(cleaned)):
                            state.strict = True
                    state.unmatched.append(chunk)
                    if not may_follow_up and (state.strict or not allow_display_followup):
                        named, remainder = self._display_fragment(chunk)
                        state.display_fragment |= bool(named) and not remainder
                follows_display_list = len(set(self._physical_displays([cmd[0] for cmd in previous_display]))) > 1
                previous_display = [cmd for cmd in parsed if cmd[1] in ("on", "off", "brightness") and (
                    cmd[0] == self._LOCAL_DISPLAY_GROUP or cmd[0] in self.config.get("displays", {}))]
                count_closed = closed_group
                for cmd in parsed:
                    if cmd[0] == "control_target" and cmd[1] == "switch":
                        nxt = str(cmd[2].get("text") or "local")
                        provisional_target = None if nxt in ("local", self._local_computer_id()) else nxt
                        switched_phone = nxt if nxt in self.config.get("phones", {}) else None
                        audio_target = None
                        state.previous_device = None
                        if last_switch == nxt:
                            continue
                        last_front.pop(nxt, None)
                        last_switch = nxt
                        commands.append(cmd)
                        continue
                    key = (cmd[0], cmd[1], json.dumps(cmd[2], sort_keys=True, ensure_ascii=False))
                    target, op, args = key
                    if target in self.config.get("phones", {}) or target in self.config.get("computers", {}):
                        # A named action must not silently hand the next
                        # action back to a different, previously active device.
                        if state.needs_device_name(target) and not bound_display and not mac_command:
                            owner = self._match_fleet_target(continuation)
                            if (target in (provisional_target, self._local_computer_id()) and
                                    (not owner or owner[0] != target)):
                                state.rejection = "请明确说出下一项操作的设备，本次没有执行。"
                                return []
                        state.previous_device = target
                    if (target == "tv" or target in self.config.get("computers", {}) or target in self.config.get("phones", {})) and op in (
                        "mute_on", "unmute", "mute", "set_volume", "volume_up", "volume_down",
                    ):
                        if (follows_display_list or (audio_target and target != audio_target)) and target != "tv":
                            spoken = "".join(chunk.split()).lower()
                            # Only the parsed owner's own name can qualify a
                            # device change. Ignore aliases in the destination.
                            cfg = (self.config.get("phones", {}).get(target)
                                   or self.config.get("computers", {}).get(target) or {})
                            names = [cfg.get("name") or target, *(cfg.get("aliases") or [])]
                            polite = r"(?:请你?|麻烦你?|帮我|给我|现在|立刻|马上|先|直接|稍微|把|将|在|用)*"
                            named = any(
                                name and not self._audio_label(name) and re.match(
                                    rf"^{polite}(?:(?:打开|关闭|开启|关掉|切换|取消|解除|恢复|调大|调小|调高|调低))?"
                                    rf"{re.escape(name)}.+", spoken)
                                for name in ("".join(str(n).split()).lower() for n in names if n)
                            )
                            if not named or self._mute_destination(spoken, ""):
                                state.rejection = "请说清后续声音操作的设备，本次没有执行。"
                                return []
                        audio_target = target
                        # A repeated request for the same state must not
                        # send two toggle keys. Keep intentional key presses.
                        relative = op in ("volume_up", "volume_down") or (op == "mute" and "切换" in chunk)
                        if not relative and last_audio.get(target) == key:
                            continue
                        if relative:
                            last_audio.pop(target, None)
                        else:
                            last_audio[target] = key
                        commands.append(cmd)
                    elif state.strict and (op in ("on", "off", "toggle", "brightness")
                                         or target in self.config.get("air_conditioners", {})):
                        devices = (list(self.config["air_conditioners"]) if target == "ac_all"
                                   else self._physical_displays([target]))
                        # Repeated TV requests can otherwise toggle the same IR
                        # key twice. Intervening changes must restore eligibility.
                        # System display sleep and individual monitor inputs
                        # are different operations even in the same direction.
                        # AC groups, in contrast, dispatch the same operation
                        # to each member as an individual AC request.
                        effect = ("ac", op, args) if target == "ac_all" or target in self.config.get("air_conditioners", {}) else key
                        if devices and all(recent_state.get(k) == effect for k in devices):
                            continue
                        for k in devices:
                            recent_state[k] = effect
                        if op in ("on", "off", "toggle"):
                            last_audio.pop(target, None)
                        commands.append(cmd)
                    elif (op in ("home", "open_app", "close_app", "shortcut", "run_shortcut")
                          and (target in self.config.get("phones", {}) or target in self.config.get("computers", {}))):
                        if last_front.get(target) == key:
                            continue
                        last_front[target] = key
                        if op in ("shortcut", "run_shortcut"):
                            last_audio.pop(target, None)
                        commands.append(cmd)
                    elif key not in seen:
                        seen.add(key)
                        last_front.pop(target, None)
                        if op in ("on", "off", "toggle", "sleep", "wake", "run_shortcut", "shortcut"):
                            last_audio.pop(target, None)
                        commands.append(cmd)
        if commands and state.unresolved_refusal:
            state.rejection = "请把不执行的操作和要执行的操作分开说，本次没有执行。"
            return []
        return commands

    def parse_voice_command(self, text: str, active_target: str | None = None) -> tuple[str, str, dict[str, Any]] | None:
        cmds = self.parse_voice_commands(text, active_target=active_target)
        return cmds[0] if cmds else None

    def _match_configured_ac_alias(self, lower: str) -> str | None:
        best_match: tuple[int, str] | None = None
        for ac_id, cfg in self.config["air_conditioners"].items():
            candidates = [str(cfg.get("name") or ac_id)] + [str(a) for a in (cfg.get("aliases") or [])]
            for alias in candidates:
                al = alias.strip().lower()
                if al and al in lower:
                    if best_match is None or len(al) > best_match[0]:
                        best_match = (len(al), ac_id)
        return best_match[1] if best_match else None

    def _resolve_ac_alias(self, lower: str) -> str | None:
        if any(w in lower for w in ("全部空调", "所有空调", "三个空调", "三台空调", "全屋空调")):
            return "ac_all"
        matched = self._match_configured_ac_alias(lower)
        if matched is not None:
            return matched
        if any(w in lower for w in ("aux", "奥克斯", "客厅")) and "ac_aux" in self.config["air_conditioners"]:
            return "ac_aux"
        if any(w in lower for w in ("松下2", "松下二", "松下空调2", "松下二号", "松下2号", "房间b", "书房")) and "ac_panasonic_2" in self.config["air_conditioners"]:
            return "ac_panasonic_2"
        if any(w in lower for w in ("松下", "房间a", "卧室")) and "ac_panasonic_1" in self.config["air_conditioners"]:
            return "ac_panasonic_1"
        last_ac = str(self.state.get("last_ac") or "")
        if last_ac in self.config["air_conditioners"]:
            return last_ac
        power_target = str(self.config.get("power_target") or "")
        if power_target in self.config["air_conditioners"]:
            return power_target
        return next(iter(self.config["air_conditioners"]), None)

    def _is_empty_literal_input(self, text: str) -> bool:
        raw = (text or "").lstrip(" \t\r\n").rstrip(" \t")
        if not raw:
            return False
        stripped_prefix = re.sub(r"^(?:家庭语音助手|家庭助手|语音助手|hey\s*assistant|assistant)[ \t，,。.!！?？]*", "", raw, flags=re.I).lstrip(" \t\r\n")
        m = re.match(
            r"^(?:(?P<prefix>.+?)[ \t]*)?(?:输入文字|打字输入|输入|打字)[ \t]*[:：，,][ \t\r\n]*$",
            stripped_prefix,
            flags=re.I,
        )
        if not m:
            return False
        matched_prefix, _ = self._resolve_literal_prefix(m.group("prefix"), None)
        return matched_prefix

    _VOICE_NEGATIVE_TOKEN = r"(?:不要|不需要|不用|不想|不必|不可以|不许|不准|不能|禁止|甭|别)(?!忘|担心|着急|紧)"
    _VOICE_NEGATIVE_START = r"^(?:(?:我|你|请|先|帮我|给我|这次|千万|暂时)\s*)*"
    _VOICE_NEGATIVE_PREFIX = re.compile(_VOICE_NEGATIVE_START + _VOICE_NEGATIVE_TOKEN)
    _VOICE_NEGATIVE_WORD = re.compile(r"(?<![特分告识区])" + _VOICE_NEGATIVE_TOKEN)
    _VOICE_UNFINISHED_REFUSAL = re.compile(
        _VOICE_NEGATIVE_START + _VOICE_NEGATIVE_TOKEN + r"(?:再|先|帮我|给我|去|把|将|在|替我|继续)*"
    )
    _VOICE_NEGATIVE_AFTER_TARGET = re.compile(
        r"(?<![特分告识区])" + _VOICE_NEGATIVE_TOKEN +
        r"\s*(?:再|先|被|把|去|帮我|给我)*\s*"
        r"(?:开|关|打|播|放|听|启|输|写|点|切|调|发|删|停|退|移动|移到|执行|交给)"
    )
    _VOICE_REFUSED_ACTION = re.compile(
        r"打开|开启|关掉|关闭|开机|关机|开电视|关电视|开空调|关空调|切换|切到|播放|放音乐|放歌|暂停|"
        r"输入|打字|写下|退出|发送|删除|执行|交给|调(?:高|低|大|小|亮|暗)"
    )
    _VOICE_CHOICE = re.compile(r"还是|或者|要不要|二选一")
    _INPUT_PERMISSION = re.compile(
        r"(?:可(?:以|行)|能|行|好|对|合适|方便)(?:吗|么|呢)|(?:可以?|能|行|好|对)不(?:可以?|能|行|好|对)"
    )
    _VOICE_QUESTION_PREFIX = re.compile(
        r"^(?:请|帮我|麻烦你?)*(?:请问|问一下|问问|解释|想问|我想知道|你知道|说说|讲讲|告诉我)"
    )
    _VOICE_QUESTION_WORD = re.compile(r"怎么|如何|为什么|为何|什么意思|是不是|是否|哪(?:个|里|边)|更省电")
    _VOICE_QUESTION_SUFFIX = re.compile(r"(?:吗|么|呢|可以吗|好吗|行吗|行不行|对不对|好不好)[。.!！]*$")
    _READ_ONLY_VOICE = re.compile(r"电量|多少电|当前应用|前台应用|什么应用|什么软件|在哪个软件|在哪个应用|设备状态|设备在线")
    _LOCAL_MUSIC = re.compile(
        r"^(?:请|帮我|给我|别忘了|别忘记)*(?:播放|放点|听点|放)((?:一点|一些|轻)?音乐|歌|歌曲)$"
    )

    def _voice_question(self, text: str) -> bool:
        compact = re.sub(r"\s+", "", text.lower())
        if self._READ_ONLY_VOICE.search(compact) and not re.search(
            r"打开|关闭|关掉|播放|暂停|上一首|下一首|输入|静音|调大|调小|切到|切换", compact,
        ):
            return False  # Device status has a deterministic read-only implementation.
        return bool(self._VOICE_QUESTION_PREFIX.match(compact) or self._VOICE_QUESTION_WORD.search(compact)
                    or self._VOICE_QUESTION_SUFFIX.search(compact) or compact.endswith(("?", "？")))

    def _starts_explicit_app_input(self, text: str) -> bool:
        # Unknown target spellings still own the whole body, with or without punctuation.
        match = re.match(
            r"\s*(?:请|帮我|直接|先|麻烦你?)*(?:去|到|在|用|给|往|打开|切到|切换到|进入)"
            r"[^：:\n，,。；;！!？?]{1,80}?(?P<verb>输入文字|打字输入|输入(?!法|源|框|方式|设备|接口)|打字|写下|写入|填写|填入)",
            text,
        )
        if match is None:
            return False
        # Include the verb when looking for the separator "再", which uses the first verb character.
        boundary = next(self._voice_boundaries(text[:match.end("verb")]), None)
        return boundary is None or boundary.start() > match.start("verb")

    def _is_ambiguous_voice_clause(self, text: str) -> bool:
        # Media parsing chooses one action; two explicit actions or fleet targets are not one command.
        compact = re.sub(r"\s+", "", text.lower())
        if "不" in compact or self._VOICE_NEGATIVE_WORD.search(compact):
            command = self._strip_zh_filler(compact).rstrip("啊呀哦吧呢啦嘛呗了咯哈哟噢")
            if (self._detect_on_off(compact) or self._detect_on_off(command)
                    or self._VOICE_REFUSED_ACTION.search(compact)
                    or re.search(r"启动|静音|调|暂停|切到|切歌", compact)):
                return True
        # A single device parser must not discard a second action or target.
        if ("电视" in compact and "空调" in compact) or (
            re.search(self._DISPLAY_LINK, compact)
            and ("电视" in compact or "空调" in compact or len(self._VOICE_REFUSED_ACTION.findall(compact)) > 1)
            and not self._shared_display_action([text])
        ):
            return True
        media = re.findall(r"下一首|下首歌|上一首|上首歌|切歌|暂停|继续播放", compact)
        if not media:
            return False
        target = self._match_fleet_target(compact)
        other = self._match_fleet_target(compact.replace(target[2], "", 1)) if target else None
        return len(media) > 1 or (other is not None and other[0] != target[0])

    def handle_voice(
        self, text: str, active_target: str | None = None, *, require_complete: bool = False,
    ) -> dict[str, Any]:
        state = _VoiceParseState(strict=require_complete)
        cmds = self._parse_voice_commands(text, active_target, state)
        input_ops = {"input_text", "app_input_text"}
        if state.rejection:
            return {"matched": True, "ok": False, "speech": state.rejection}
        if state.strict and state.unmatched and (cmds or state.display_fragment):
            # Partial matches must not do anything before another executor sees the full request.
            result = {"matched": False, "partial": True, "contains_input": any(op in input_ops for _, op, _ in cmds)}
            if (
                cmds and len(state.unmatched) == 1 and not state.questions
                and self._LOCAL_MUSIC.fullmatch(self._strip_zh_filler(state.unmatched[0].rstrip(" 。.!！")))
                and all(target == self._local_computer_id() and op == "open_app" for target, op, _ in cmds)
            ):
                result["can_use_home_voice"] = True
            return result
        if not cmds:
            if require_complete and state.questions:
                return {"matched": False, "question": True}
            if require_complete and state.declined and all(
                self._VOICE_NEGATIVE_PREFIX.match(self._strip_zh_filler(clause)) for clause in state.unmatched
            ):
                return {"matched": True, "ok": True, "speech": "好的，没有执行操作。", "spoken": "好的，没有执行操作。"}
            return {"matched": False}
        speeches: list[str] = []
        spoken: list[str] = []
        results: list[dict[str, Any]] = []
        all_ok = True
        switch_target: dict[str, str] | None = None
        for attempted, (target, op, kwargs) in enumerate(cmds, start=1):
            try:
                res = self.execute_action(target, op, **kwargs)
                results.append(res)
                if res.get("speech"):
                    speeches.append(str(res["speech"]))
                if op in input_ops:
                    spoken.append("已输入文字" if res.get("ok", True) else "输入文字失败，请查看界面")
                elif res.get("speech"):
                    spoken.append(str(res["speech"]))
                if res.get("switch_target"):
                    switch_target = res["switch_target"]
                if not res.get("ok", True):
                    all_ok = False
                    if require_complete:
                        break
            except DeviceError as exc:
                all_ok = False
                results.append({"ok": False, "speech": exc.speech})
                speeches.append(exc.speech)
                spoken.append("输入文字失败，请查看界面" if op in input_ops else exc.speech)
                if require_complete:
                    break
        if attempted < len(cmds):
            speeches.append("后续操作没有执行")
            spoken.append("后续操作没有执行")
        out: dict[str, Any] = {
            "matched": True,
            "ok": all_ok,
            "speech": "；".join(speeches),
            "spoken": "；".join(spoken),
            "count": attempted,
        }
        if len(results) == 1 and len(cmds) == 1:
            # The public CLI retains operation-specific fields for a single action.
            out = {**results[0], **out}
        if switch_target is not None:
            out["switch_target"] = switch_target
        return out

    def status(self) -> dict[str, Any]:
        phones_cfg = self.config.get("phones") or {}
        computers_cfg = self.config.get("computers") or {}

        def _probe_phone(pid: str, pcfg: dict[str, Any]) -> dict[str, Any]:
            backend = str(pcfg.get("backend") or "").lower()
            if backend == "iphone_mirroring":
                return self.iphone_backend.status(pid, pcfg)
            if backend == "android_adb":
                return self.android_backend.status(pid, pcfg)
            return {"online": False, "error": "unsupported_backend", "name": str(pcfg.get("name") or pid)}

        shutdown_token = current_shutdown_token()
        pool = concurrent.futures.ThreadPoolExecutor(max_workers=8)
        try:
            ir_fut = pool.submit(_run_with_shutdown_token, shutdown_token, self.android_ir_status)
            pri_fut = pool.submit(_run_with_shutdown_token, shutdown_token, self._bd_get_luminance, str(self.config["displays"]["primary"]["name"]))
            sec_fut = pool.submit(_run_with_shutdown_token, shutdown_token, self._bd_get_luminance, str(self.config["displays"]["secondary"]["name"]))
            phone_futs = {pid: pool.submit(_run_with_shutdown_token, shutdown_token, _probe_phone, pid, pcfg) for pid, pcfg in phones_cfg.items()}
            comp_futs = {cid: pool.submit(_run_with_shutdown_token, shutdown_token, self.mac_backend.status, cid, ccfg) for cid, ccfg in computers_cfg.items()}

            android_ir = ir_fut.result()
            primary_lum = pri_fut.result()
            secondary_lum = sec_fut.result()
            phones_summary = {pid: fut.result() for pid, fut in phone_futs.items()}
            computers_summary = {cid: fut.result() for cid, fut in comp_futs.items()}
        except BaseException:
            _shutdown_pool(pool, cancel_futures=True)
            raise
        else:
            _shutdown_pool(pool)

        remote_comp = computers_summary.get("remote_mac")
        if remote_comp is not None and str((computers_cfg.get("remote_mac") or {}).get("ssh_host") or "").strip():
            remote_ok = bool(remote_comp.get("online"))
        else:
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
            "phones": phones_summary,
            "computers": computers_summary,
            "displays": {
                "primary_luminance": primary_lum,
                "secondary_luminance": secondary_lum,
                "remote_ssh_reachable": remote_ok,
            },
            "tv": {
                "cached_endpoint_set": bool(self.state["tv"].get("serial")),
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
    p_act.add_argument("--fan", default=None)
    p_act.add_argument("--swing", default=None)
    p_act.add_argument("--app", default=None)
    p_act.add_argument("--field", default=None)
    p_act.add_argument("--submit", action="store_true")
    p_act.add_argument("--text", default=None)
    p_act.add_argument("--text-stdin", action="store_true")

    p_voice = sub.add_parser("voice", help="Match and execute deterministic voice device command")
    p_voice.add_argument("text", nargs="?", default=None)
    p_voice.add_argument("--active-target", default=None)
    p_voice.add_argument("--text-stdin", action="store_true")
    p_voice.add_argument("--require-complete", action="store_true")

    sub.add_parser("mijia-login", help="Interactive Mi Home QR login for cross-room devices")

    p_probe = sub.add_parser("probe-panasonic", help="Send a single Panasonic IR model frame to test AC compatibility")
    p_probe.add_argument("--model", choices=PANASONIC_MODELS, default=None)
    p_probe.add_argument("--op", choices=("on", "off", "cool", "heat"), default="cool")
    p_probe.add_argument("--temp", type=int, default=26)

    with worker_sigterm_guard():
        args = parser.parse_args(argv)
        ctrl = HomeDevicesController()

        if args.cmd == "status":
            print(json.dumps(ctrl.status(), ensure_ascii=False, indent=2))
            return 0
        if args.cmd == "voice":
            v_text = sys.stdin.read() if args.text_stdin else (args.text or "")
            options = {"require_complete": True} if args.require_complete else {}
            print(json.dumps(ctrl.handle_voice(v_text, active_target=args.active_target, **options), ensure_ascii=False))
            return 0
        if args.cmd == "action":
            try:
                act_text = sys.stdin.read() if args.text_stdin else args.text
                res = ctrl.execute_action(
                    args.target,
                    args.op,
                    mode=args.mode,
                    temp=args.temp,
                    value=args.value,
                    fan=args.fan,
                    swing=args.swing,
                    app=args.app,
                    text=act_text,
                    field=args.field,
                    submit=args.submit,
                )
                print(json.dumps(res, ensure_ascii=False))
                return 0
            except DeviceError as exc:
                print(json.dumps({"ok": False, "speech": exc.speech}, ensure_ascii=False))
                return 1
        if args.cmd == "mijia-login":
            return run_mijia_login(Path(str(ctrl.config.get("mijia", {}).get("auth_path") or DEFAULT_MIJIA_AUTH_PATH)).expanduser())
        if args.cmd == "probe-panasonic":
            if not args.model:
                print(json.dumps({"ok": True, "models": list(PANASONIC_MODELS)}, ensure_ascii=False))
                return 0
            power = args.op != "off"
            mode = "heat" if args.op == "heat" else "cool"
            try:
                freq, pattern = encode_panasonic_ac_ir(power=power, mode=mode, temp=args.temp, model=args.model)
                ctrl.transmit_android_ir(freq, pattern, f"松下({args.model})")
                print(json.dumps({"ok": True, "model": args.model, "op": args.op, "temp": args.temp, "freq": freq}, ensure_ascii=False))
                return 0
            except DeviceError as exc:
                print(json.dumps({"ok": False, "model": args.model, "speech": exc.speech}, ensure_ascii=False))
                return 1
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
