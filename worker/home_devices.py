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
from pathlib import Path
from typing import Any, Callable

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
        if op not in ("volume_up", "volume_down", "mute"):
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
    def _detect_on_off(lower: str) -> str | None:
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

    def _find_ac_targets(self, lower: str) -> list[str]:
        if any(w in lower for w in ("全部空调", "所有空调", "三个空调", "三台空调", "全屋空调")):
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

    def _match_fleet_target(self, lower: str) -> tuple[str, str, str] | None:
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
                        if best is None or len(compact_al) > best[0]:
                            best = (len(compact_al), dev_id, kind, compact_al)
        if best is None:
            return None
        return best[1], best[2], best[3]

    def _parse_fleet_action_for_target(
        self,
        target_id: str,
        raw_clause: str,
        lower: str,
        *,
        is_explicit_target: bool,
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

    def _parse_local_app_input_clause(
        self,
        raw_clause: str,
        active_target: str | None,
    ) -> tuple[bool, tuple[str, str, dict[str, Any]] | None]:
        if not self._is_local_mac_active(active_target):
            return (False, None)
        local_id = self._local_computer_id()
        if not local_id:
            return (False, None)
        stripped = raw_clause.lstrip(" \t\r\n").rstrip(" \t")
        if not stripped:
            return (False, None)

        m = re.match(
            r"^(?:请|帮我|帮|麻烦|我要|我想|先|现在|直接|再)*"
            r"(?:去|到|在|用|打开|开启|切到|切换到|进入)\s*"
            r"(?P<target>[A-Za-z0-9\u4e00-\u9fff ._-]{1,28}?)"
            r"(?:\s*(?:里|里面|中|上|应用|软件|app))?"
            r"(?:[ \t，,、;；]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再去|再来|再))?"
            r"[ \t]*(?P<field>新建一条|新建笔记|新建备忘录|新建|地址栏|搜索栏|搜索框|输入框|聊天框|对话框|正文|里|里面|中|上)?"
            r"(?:[ \t，,、;；]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再去|再来|再))?"
            r"\s*(?P<verb>输入文字|打字输入|输入|打字|写入|写下|记下|记录|记一下|记个|写上|写|填上|填入|填写|发消息说|发送|搜一下|搜索|搜)"
            r"(?P<sep>[ \t]*[:：,，][ \t]*|[ \t]*)(?P<body>.*)$",
            stripped,
            flags=re.I | re.S,
        )
        if not m:
            return (False, None)
        raw_target = (m.group("target") or "").strip()
        field_raw = (m.group("field") or "").strip()
        verb = (m.group("verb") or "").strip().lower()
        sep = m.group("sep") or ""
        body = (m.group("body") or "").strip()
        if not body:
            return (False, None)
        if verb == "输入" and not sep and body.startswith("法"):
            return (False, None)
        has_explicit_colon = (":" in sep) or ("：" in sep)
        if not has_explicit_colon:
            stripped_tail = stripped.rstrip(" \t\r\n。.!！~～")
            stripped_tail_lower = re.sub(r"[\s，,。!！?？、~～]+", "", stripped_tail).lower()
            if (
                ("?" in stripped_tail)
                or ("？" in stripped_tail)
                or ("还是" in stripped_tail_lower)
                or self._is_question_or_negation(stripped_tail, stripped_tail_lower)
                or re.search(
                    r"(?:吗|么|呢|可以吗|好吗|行吗|可以不可以|可不可以|行不行|好不好|要不要|能不能|是不是|对不对)$",
                    stripped_tail_lower,
                )
            ):
                return (False, None)
        else:
            prefix_part = stripped[: m.start("sep")]
            prefix_cleaned_lower = re.sub(r"[\s，,。!！?？、~～]+", "", prefix_part).lower()
            if self._is_question_or_negation(prefix_part, prefix_cleaned_lower):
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
            return (False, None)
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
        r"[，,;；。\n]+(?:[ \t]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再把|再(?=去)|再来|再将))?|"
        r"[ \t]*(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|再把|再(?=去)|再来|再将)|"
        r"(?<![不别没])再(?=[ \t]*(?:把|去|来|将)?[ \t]*(?:开|关|打|调|升|降|退|切|投|设|输)))"
    )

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

    def _resolve_literal_prefix(self, raw_prefix: str | None, active_target: str | None) -> tuple[bool, str | None]:
        raw_p = raw_prefix or ""
        prefix_clean = re.sub(r"[\s，,。、~～]+", "", raw_p.lower())
        if prefix_clean in ("", "再", "在", "给", "帮", "帮我", "给我", "请", "麻烦", "直接", "语音", "文字", "里", "上"):
            target = str(active_target) if self._is_valid_remote_input_target(active_target) else None
            return (True, target)
        fleet_hit = self._match_fleet_target(prefix_clean)
        if fleet_hit is not None:
            tid, _, matched_al = fleet_hit
            rem = re.sub(r"(?:请|帮我|帮|麻烦|再|在|给|向|往|用|手机|电脑|设备|里面|里|上)+", "", prefix_clean.replace(matched_al, "", 1))
            if not rem:
                return (True, tid if self._is_valid_explicit_input_target(tid) else None)
        if not self._CLAUSE_BOUNDARY_RE.search(raw_p) and self._detect_on_off(self._strip_zh_filler(prefix_clean)) is None and (
            re.search(r"(?:电视|空调|横屏|竖屏|主屏|副屏|显示器|屏幕|设备|客厅|主卧|次卧|卧室|办公室)", prefix_clean)
            or re.match(r"^(?:请|帮我|帮|麻烦|再|直接|用)*(?:在|给|向|往).*(?:上|里|里面|中|内)$", prefix_clean)
        ):
            return (True, None)
        return (False, None)

    def _parse_literal_input_clause(
        self,
        raw_clause: str,
        active_target: str | None,
    ) -> tuple[bool, tuple[str, str, dict[str, Any]] | None]:
        """Handle explicit literal dictation ('输入：...') before command/clause parsing."""
        m_lit = re.match(
            r"^(?:(?P<prefix>.+?)[ \t]*)?(?:输入文字|打字输入|输入|打字)(?:[:：][ \t]*|[，,][ \t]*|[ \t]+)(?P<body>.+)$",
            raw_clause.lstrip(" \t\r\n").rstrip(" \t"),
            flags=re.I | re.S,
        )
        if not m_lit:
            return (False, None)
        body = m_lit.group("body").rstrip(" \t")
        if not body.strip():
            return (True, None)
        matched_prefix, resolved_target = self._resolve_literal_prefix(m_lit.group("prefix"), active_target)
        if not matched_prefix:
            return (False, None)
        if resolved_target is None:
            return (True, None)
        return (True, (resolved_target, "input_text", {"text": body}))

    @staticmethod
    def _literal_body(raw_clause: str) -> str:
        """The text after '输入：', or "" when the clause is not literal input."""
        m_lit = re.match(
            r"^(?:(?P<prefix>.+?)[ \t]*)?(?:输入文字|打字输入|输入|打字)(?:[:：][ \t]*|[，,][ \t]*|[ \t]+)(?P<body>.+)$",
            raw_clause.lstrip(" \t\r\n").rstrip(" \t"),
            flags=re.I | re.S,
        )
        return m_lit.group("body").strip() if m_lit else ""

    def _split_literal_tail(self, stripped_prefix: str) -> tuple[str, str] | None:
        for m in self._CLAUSE_BOUNDARY_RE.finditer(stripped_prefix):
            head = stripped_prefix[: m.start()].strip()
            tail = stripped_prefix[m.end() :].lstrip(" \t\r\n").rstrip(" \t")
            if not head or not tail:
                continue
            if self._is_empty_literal_input(tail) or self._parse_literal_input_clause(tail, None)[0]:
                return (head, tail)
        return None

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
            r"\s*(?P<verb>输入文字|打字输入|输入|打字|写入|写下|记下|记录|记一下|记个|写上|写|填上|填入|填写|发消息说|发送|搜一下|搜索|搜)"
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

    def _split_app_input_tail(self, stripped_prefix: str) -> tuple[str, str] | None:
        for m in self._CLAUSE_BOUNDARY_RE.finditer(stripped_prefix):
            head = stripped_prefix[: m.start()].strip()
            tail = stripped_prefix[m.end() :].lstrip(" \t\r\n").rstrip(" \t")
            if not head or not tail:
                continue
            if self._is_empty_local_app_input(tail) or self._parse_local_app_input_clause(tail, None)[0]:
                return (head, tail)
        return None

    def _parse_single_clause(
        self,
        lower: str,
        *,
        raw_clause: str = "",
        inherited_display_op: str | None = None,
        allow_followup: bool = False,
        active_target: str | None = None,
    ) -> list[tuple[str, str, dict[str, Any]]]:
        effective_raw = raw_clause or lower
        is_app_in, app_in_cmd = self._parse_local_app_input_clause(effective_raw, active_target)
        if is_app_in and app_in_cmd is not None:
            return [app_in_cmd]
        is_lit, lit_cmd = self._parse_literal_input_clause(effective_raw, active_target)
        if is_lit:
            return [lit_cmd] if lit_cmd is not None else []
        if not lower:
            return []
        cleaned_lower = re.sub(r"[\s，,。!！?？、~～]+|(?<![A-Za-z0-9])\.(?![A-Za-z0-9])", "", effective_raw).lower()
        if self._is_question_or_negation(effective_raw, lower):
            return []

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
            disp_op = self._detect_on_off(lower) or inherited_display_op
            if disp_op in ("on", "off"):
                return [(t, disp_op, {}) for t in disp_targets]
            if allow_followup and len(disp_targets) == 1:
                last_disp = self.state.get("last_display_op")
                if isinstance(last_disp, dict):
                    recent_op = str(last_disp.get("op") or "")
                    recent_ts = float(last_disp.get("ts") or 0.0)
                    if recent_op in ("on", "off") and (time.time() - recent_ts) <= 45.0:
                        leftover = lower
                        for alias in sorted(matched_disp_aliases, key=len, reverse=True):
                            leftover = leftover.replace(alias, "")
                        leftover = re.sub(r"(?:还有|也是|也|还|只剩|就|个|这|那|全部|两个|三个)", "", leftover).strip()
                        if not leftover:
                            return [(disp_targets[0], recent_op, {})]

        # 2b. Explicit Phone & Computer Fleet Commands
        fleet_hit = self._match_fleet_target(lower)
        if fleet_hit is not None:
            res = self._parse_fleet_action_for_target(fleet_hit[0], effective_raw, lower, is_explicit_target=True)
            if res:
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

    def parse_voice_commands(self, text: str, active_target: str | None = None) -> list[tuple[str, str, dict[str, Any]]]:
        raw = (text or "").lstrip(" \t\r\n").rstrip(" \t")
        if not raw:
            return []
        stripped_prefix = re.sub(r"^(?:家庭语音助手|家庭助手|语音助手|hey\s*assistant|assistant)[ \t，,。.!！?？]*", "", raw, flags=re.I).lstrip(" \t\r\n")

        if self._is_empty_local_app_input(stripped_prefix) or self._is_empty_literal_input(stripped_prefix):
            return []

        is_app_in, app_in_cmd = self._parse_local_app_input_clause(stripped_prefix, active_target)
        if is_app_in and app_in_cmd is not None:
            return [app_in_cmd]

        is_lit, lit_cmd = self._parse_literal_input_clause(stripped_prefix, active_target)
        if is_lit:
            return [lit_cmd] if lit_cmd is not None else []

        app_tail = self._split_app_input_tail(stripped_prefix)
        if app_tail is not None:
            head_raw, tail_raw = app_tail
            if self._is_empty_local_app_input(tail_raw):
                return []
            head_cmds = self.parse_voice_commands(head_raw, active_target=active_target)
            provisional = active_target
            for t, op, kw in head_cmds:
                if t == "control_target" and op == "switch":
                    nxt = str(kw.get("text") or "local")
                    provisional = nxt if self._is_valid_remote_input_target(nxt) else None
            app_ok, tail_cmd = self._parse_local_app_input_clause(tail_raw, provisional)
            if not app_ok or tail_cmd is None:
                return []
            return list(head_cmds) + [tail_cmd]

        def _prep(s: str) -> str:
            c = re.sub(r"[\s，,。!！?？、~～]+|(?<![A-Za-z0-9])\.(?![A-Za-z0-9])", "", s)
            return self._strip_zh_filler(c.lower())

        split_tail = self._split_literal_tail(stripped_prefix)
        if split_tail is not None:
            head_raw, lit_raw = split_tail
            if self._is_empty_literal_input(lit_raw):
                return []
            head_cmds = self.parse_voice_commands(head_raw, active_target=active_target)
            provisional = active_target
            for t, op, kw in head_cmds:
                if t == "control_target" and op == "switch":
                    nxt = str(kw.get("text") or "local")
                    provisional = nxt if self._is_valid_remote_input_target(nxt) else None
            local_id = self._local_computer_id()
            if (
                self._is_local_mac_active(provisional)
                and local_id
                and len(head_cmds) >= 1
                and head_cmds[-1][0] == local_id
                and head_cmds[-1][1] == "open_app"
            ):
                app_name = str(head_cmds[-1][2].get("app") or "").strip()
                # Inherit the app only when the tail names no device of its own: "在主力手机输入：…" keeps its target.
                # With no active target, only a device named in the clause itself resolves.
                lit_ok_local, explicit_cmd = self._parse_literal_input_clause(lit_raw, None)
                if lit_ok_local and explicit_cmd is None and app_name:
                    body_text = self._literal_body(lit_raw)
                    if body_text:
                        return list(head_cmds[:-1]) + [(local_id, "app_input_text", {"app": app_name, "text": body_text})]
            lit_ok, tail_cmd = self._parse_literal_input_clause(lit_raw, provisional)
            if not lit_ok or tail_cmd is None:
                return []
            return list(head_cmds) + [tail_cmd]

        whole_lower = _prep(stripped_prefix)
        if not whole_lower:
            return []

        if re.search(
            r"[，,、 \t]+(?:请问|那|这|你觉得|你看|觉得)?(?:可以吗|好吗|行吗|对吗|是吗|行不行|好不好|要不要|可以不可以|可不可以|能不能|是不是|对不对|准不准)[ \t?？。!！~～]*$",
            stripped_prefix,
        ):
            return []

        _raw_parts = [
            p.strip()
            for p in re.split(r"(?<=[！？!?])\s*|[，,;；。\n]+|(?:之后再?|以后再?|随后再?|然后|并且|同时|顺便|接着|(?<=.)(?:再把|再将|再(?=去)|再(?=开|关|打|调|升|降|退|切|投|设|输)))", stripped_prefix)
            if p.strip()
        ]
        _tag_q_re = re.compile(
            r"^(?:请问|那|这|你觉得|你看|觉得)?(?:可以吗|好吗|行吗|对吗|是吗|吗|么|呢|行不行|好不好|要不要|可以不可以|可不可以|能不能|是不是|对不对|准不准)[ \t?？。!！~～]*$"
        )
        raw_clauses: list[str] = []
        for rc in _raw_parts:
            if _tag_q_re.match(rc) and raw_clauses:
                raw_clauses[-1] = f"{raw_clauses[-1]}，{rc}"
            else:
                raw_clauses.append(rc)
        if len(raw_clauses) > 1:
            clause_lowers = [_prep(c) for c in raw_clauses]
            shared_disp_op: str | None = None
            for raw_c, cl in zip(raw_clauses, clause_lowers):
                if self._is_question_or_negation(raw_c, cl):
                    continue
                has_other_domain = ("空调" in cl) or ("电视" in cl) or ("投屏" in cl) or bool(re.search(r"aux|奥克斯|松下|制冷|制热|除湿|扫风", cl))
                if not has_other_domain:
                    op = self._detect_on_off(cl)
                    if op in ("on", "off"):
                        shared_disp_op = op
                        break
            combined: list[tuple[str, str, dict[str, Any]]] = []
            seen_cmds: set[tuple[str, str, str]] = set()
            last_switch: str | None = None
            provisional_target = active_target
            for raw_c, cl in zip(raw_clauses, clause_lowers):
                cmds = self._parse_single_clause(
                    cl,
                    raw_clause=raw_c,
                    inherited_display_op=shared_disp_op,
                    allow_followup=False,
                    active_target=provisional_target,
                )
                for cmd in cmds:
                    if cmd[0] == "control_target" and cmd[1] == "switch":
                        nxt = str(cmd[2].get("text") or "local")
                        provisional_target = None if nxt in ("local", "local_mac") else nxt
                        if last_switch == nxt:
                            continue
                        last_switch = nxt
                        combined.append(cmd)
                        continue
                    sig = (cmd[0], cmd[1], json.dumps(cmd[2], sort_keys=True, ensure_ascii=False))
                    if sig not in seen_cmds:
                        seen_cmds.add(sig)
                        combined.append(cmd)
            if combined:
                return combined
            if any(self._is_question_or_negation(raw_c, cl) for raw_c, cl in zip(raw_clauses, clause_lowers)):
                return []

        return self._parse_single_clause(
            whole_lower,
            raw_clause=stripped_prefix,
            allow_followup=True,
            active_target=active_target,
        )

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

    def _inspect_literal_rejection(self, text: str, active_target: str | None) -> str | None:
        raw = (text or "").lstrip(" \t\r\n").rstrip(" \t")
        if not raw:
            return None
        stripped_prefix = re.sub(r"^(?:家庭语音助手|家庭助手|语音助手|hey\s*assistant|assistant)[ \t，,。.!！?？]*", "", raw, flags=re.I).lstrip(" \t\r\n")
        if self._is_empty_literal_input(stripped_prefix) or self._is_empty_local_app_input(stripped_prefix):
            return "要输入的文本为空"
        app_tail = self._split_app_input_tail(stripped_prefix)
        if app_tail is not None and self._is_empty_local_app_input(app_tail[1]):
            return "要输入的文本为空"
        is_lit, lit_cmd = self._parse_literal_input_clause(stripped_prefix, active_target)
        if is_lit and lit_cmd is None:
            return "当前未选定可输入的远程设备，已取消输入"
        split_tail = self._split_literal_tail(stripped_prefix)
        if split_tail is not None:
            _, lit_raw = split_tail
            if self._is_empty_literal_input(lit_raw):
                return "要输入的文本为空"
            if self._parse_literal_input_clause(lit_raw, None)[0]:
                return "当前未选定可输入的远程设备，已取消输入"
        return None

    def handle_voice(self, text: str, active_target: str | None = None) -> dict[str, Any]:
        cmds = self.parse_voice_commands(text, active_target=active_target)
        if not cmds:
            rej = self._inspect_literal_rejection(text, active_target)
            if rej is not None:
                return {"matched": True, "ok": False, "speech": rej}
            return {"matched": False}
        speeches: list[str] = []
        all_ok = True
        results: list[dict[str, Any]] = []
        switch_target: dict[str, str] | None = None
        for target, op, kwargs in cmds:
            try:
                res = self.execute_action(target, op, **kwargs)
                ok = bool(res.get("ok", True))
                all_ok = all_ok and ok
                speech = str(res.get("speech") or "").strip()
                if speech:
                    speeches.append(speech)
                if res.get("switch_target"):
                    switch_target = res["switch_target"]
                results.append(res)
            except DeviceError as exc:
                all_ok = False
                speeches.append(exc.speech)
                results.append({"ok": False, "speech": exc.speech})
        if len(results) == 1:
            return {"matched": True, "count": 1, **results[0]}
        out: dict[str, Any] = {
            "matched": True,
            "ok": all_ok,
            "count": len(results),
            "speech": "；".join(speeches),
        }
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
            print(json.dumps(ctrl.handle_voice(v_text, active_target=args.active_target), ensure_ascii=False))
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
