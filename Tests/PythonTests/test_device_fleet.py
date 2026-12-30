from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "worker"))

import device_fleet  # noqa: E402
import home_devices  # noqa: E402


def _ok(stdout: str | bytes = "", returncode: int = 0) -> subprocess.CompletedProcess:
    return subprocess.CompletedProcess(args=[], returncode=returncode, stdout=stdout, stderr="")


def _pb_jxa_reply(
    argv: list[str],
    *,
    items: list[dict[str, str]] | None = None,
    change_count: int = 10,
    fail_snap: bool = False,
    fail_set: bool = False,
    set_ownership_changed: bool = False,
    set_write_failed_after_clear: bool = False,
    paste_ownership_changed: bool = False,
    remote_incomplete_rep: bool = False,
    fail_restore: bool = False,
    restore_reason: str | None = None,
    remote_restore_failed: bool = False,
) -> subprocess.CompletedProcess | None:
    import shlex as _shlex

    if not argv:
        return None
    if argv[0].endswith("osascript") and "-l" in argv and "JavaScript" in argv:
        script = argv[-1]
    elif argv[0].endswith("ssh") and "JavaScript" in argv[-1]:
        cmd_str = argv[-1]
        if _shlex.quote(device_fleet._JXA_MAC_REMOTE_PASTE) in cmd_str:
            script = device_fleet._JXA_MAC_REMOTE_PASTE
        elif _shlex.quote(device_fleet._JXA_PB_SNAPSHOT) in cmd_str:
            script = device_fleet._JXA_PB_SNAPSHOT
        elif _shlex.quote(device_fleet._JXA_PB_SET) in cmd_str:
            script = device_fleet._JXA_PB_SET
        elif _shlex.quote(device_fleet._JXA_PB_RESTORE) in cmd_str:
            script = device_fleet._JXA_PB_RESTORE
        elif _shlex.quote(device_fleet._JXA_MAC_OWNED_PASTE) in cmd_str:
            script = device_fleet._JXA_MAC_OWNED_PASTE
        else:
            return None
    else:
        return None
    if script == device_fleet._JXA_PB_SNAPSHOT:
        if fail_snap:
            return _ok("", returncode=1)
        payload_items = [{"public.utf8-plain-text": "c2F2ZWQ="}] if items is None else items
        return _ok(json.dumps({"changeCount": change_count, "items": payload_items}))
    if script == device_fleet._JXA_PB_SET:
        if set_ownership_changed:
            return _ok(json.dumps({"wrote": False, "reason": "ownership_changed"}))
        if set_write_failed_after_clear:
            return _ok(json.dumps({"wrote": False, "reason": "write_failed_after_clear", "clearedCount": change_count + 1}))
        if fail_set:
            return _ok("", returncode=1)
        return _ok(json.dumps({"wrote": True, "changeCount": change_count + 1}))
    if script == device_fleet._JXA_MAC_OWNED_PASTE:
        if paste_ownership_changed:
            return _ok(json.dumps({"pasted": False, "reason": "ownership_changed"}))
        return _ok(json.dumps({"pasted": True}))
    if script == device_fleet._JXA_MAC_REMOTE_PASTE:
        if remote_incomplete_rep:
            return _ok(json.dumps({"pasted": False, "restored": True, "unchanged": True, "reason": "incomplete_representation"}))
        if paste_ownership_changed:
            return _ok(json.dumps({"pasted": False, "restored": True, "unchanged": True, "reason": "ownership_changed"}))
        if remote_restore_failed:
            return _ok(json.dumps({"pasted": True, "restored": False, "reason": None, "restoreReason": "pb_restore_failed"}))
        return _ok(json.dumps({"pasted": True, "restored": True, "reason": None, "restoreReason": None}))
    if script == device_fleet._JXA_PB_RESTORE:
        if fail_restore:
            return _ok("", returncode=1)
        if restore_reason is not None:
            return _ok(json.dumps({"restored": False, "reason": restore_reason}))
        return _ok(json.dumps({"restored": True}))
    return None


class DeviceFleetTests(unittest.TestCase):
    def _make_ctrl(self, tmp: Path, run_fn, port_open_fn=None) -> home_devices.HomeDevicesController:
        cfg_path = tmp / "devices.json"
        cfg_path.write_text(
            json.dumps(
                {
                    "phones": {
                        "android_primary": {
                            "name": "Primary Android",
                            "backend": "android_adb",
                            "serial": "SER-A",
                            "wifi_hosts": ["192.0.2.10:5555"],
                            "model": "MODEL-A",
                            "screen_size": [1080, 2340],
                            "nav_mode": "swipe",
                            "apps": {"工作站": "org.example.station"},
                            "aliases": ["android 1", "主力手机", "手机1"],
                        },
                        "android_secondary": {
                            "name": "Secondary Android",
                            "backend": "android_adb",
                            "serial": "SER-B",
                            "wifi_hosts": ["192.0.2.20:5555"],
                            "model": "MODEL-B",
                            "screen_size": [1080, 1920],
                            "nav_mode": "swipe",
                            "apps": {"工作站": "org.example.station2"},
                            "aliases": ["android 2", "备用手机", "手机2"],
                        },
                        "iphone": {
                            "name": "iPhone",
                            "backend": "iphone_mirroring",
                            "app_name": "iPhone Mirroring",
                            "bundle_id": "com.apple.ScreenContinuity",
                            "aliases": ["iphone", "苹果手机", "iphone镜像"],
                        },
                    },
                    "computers": {
                        "local_mac": {
                            "name": "Local Mac",
                            "backend": "local",
                            "volume_display": "Main Monitor",
                            "aliases": ["local mac", "本机电脑", "本机mac"],
                        },
                        "remote_mac": {
                            "name": "Remote Mac",
                            "backend": "ssh",
                            "ssh_host": "192.0.2.30",
                            "host_key_alias": "remote-mac.local",
                            "brightness_display": "Built-in Display",
                            "aliases": ["remote mac", "远程电脑", "远程mac", "笔记本"],
                        },
                    },
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
        os.chmod(cfg_path, 0o600)
        return home_devices.HomeDevicesController(
            config_path=cfg_path,
            state_path=tmp / "state.json",
            run=run_fn,
            port_open=port_open_fn or (lambda _h, _p, _t: False),
            sleep=lambda _s: None,
            captures_dir=tmp / "captures",
        )

    def test_android_usb_and_wifi_model_verification_and_actions(self):
        calls: list[list[str]] = []
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)

            def fake_run(argv: list[str], **_kwargs):
                calls.append(list(argv))
                if argv[-1] == "devices":
                    return _ok("List of devices attached\nSER-A\tdevice\n")
                if argv[-2:] == ["getprop", "ro.product.model"]:
                    serial = argv[argv.index("-s") + 1]
                    return _ok("MODEL-A\n" if serial == "SER-A" else "MODEL-B\n")
                if "connect" in argv:
                    return _ok("connected to 192.0.2.20:5555\n")
                if "battery" in argv:
                    return _ok("  USB powered: true\n  level: 92\n")
                if "screencap" in argv:
                    return _ok(b"\x89PNG\r\n\x1a\nFAKEPNG")
                if "activities" in argv:
                    return _ok("ResumedActivity: ActivityRecord{1 u0 com.tencent.mm/.ui.LauncherUI t1}")
                return _ok("OK")

            ctrl = self._make_ctrl(tmp, fake_run, port_open_fn=lambda h, p, _t: (h, p) == ("192.0.2.20", 5555))

            r_swipe = ctrl.execute_action("android_primary", "scroll_down")
            self.assertTrue(r_swipe["ok"])
            self.assertTrue(any("swipe" in c for c in calls))

            r_app = ctrl.execute_action("android_primary", "open_app", app="微信")
            self.assertTrue(r_app["ok"])
            self.assertTrue(any("com.tencent.mm" in c for c in calls))

            r_bat = ctrl.execute_action("android_primary", "battery")
            self.assertIn("92%", r_bat["speech"])

            r_shot = ctrl.execute_action("android_primary", "screenshot")
            self.assertTrue(Path(r_shot["path"]).exists())

            r_sec = ctrl.execute_action("android_secondary", "open_app", app="工作站")
            self.assertTrue(r_sec["ok"])
            self.assertTrue(any("org.example.station2" in c for c in calls))

            t_res = ctrl.execute_action("android_primary", "toggle_nav")
            self.assertIn("方向键模式", t_res["speech"])
            ctrl.execute_action("android_primary", "up")
            self.assertTrue(any(c[-2:] == ["keyevent", "19"] for c in calls))

            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("android_primary", "open_app", app="bad;rm -rf /")
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("android_primary", "input_text", text="中文测试")

    def test_android_explicit_media_mute_requires_a_verified_muted_state(self):
        def audio_dump(field):
            return ("  - STREAM_RING:\n    Muted: true\n"
                    f"  - STREAM_MUSIC:\n{field}\n"
                    "  - STREAM_ALARM:\n    Muted: true\n")

        actions = []
        audio_replies = iter([
            _ok(audio_dump("    Muted: true")),
            _ok(audio_dump("    Muted: false")),
            _ok(audio_dump("    Muted: unknown")),
            _ok(audio_dump("    Index: 0\n      Muted: true")),
            _ok(audio_dump("    Muted: true\n    Muted: true")),
            _ok(audio_dump("    Muted: true") + "  - STREAM_MUSIC:\n    Muted: true\n"),
            _ok(audio_dump("")),
            _ok(audio_dump("    Muted: true"), returncode=1),
            subprocess.TimeoutExpired(["fake-adb"], 3.0),
            _ok(audio_dump("    Muted: true")),
        ])

        def run(argv, **_kwargs):
            if argv[-1] == "devices":
                return _ok("List of devices attached\nTEST-ANDROID\tdevice\n")
            self.assertEqual(argv[1:3], ["-s", "TEST-ANDROID"])
            if argv[-2:] == ["getprop", "ro.product.model"]:
                return _ok("Test Android")
            actions.append(argv[3:])
            if argv[3:] == ["exec-out", "dumpsys", "audio"]:
                reply = next(audio_replies)
                if isinstance(reply, Exception):
                    raise reply
                return reply
            self.assertEqual(argv[3:6], ["shell", "input", "keyevent"])
            return _ok()

        backend = device_fleet.AndroidPhoneBackend(run=run)
        cfg = {"serial": "TEST-ANDROID", "model": "Test Android"}
        state = {}
        self.assertTrue(backend.execute("test_phone", cfg, "mute_on", state)["ok"])
        for case in ("unmuted", "unknown", "nested", "duplicate field", "duplicate stream", "missing", "failed", "timed out"):
            with self.subTest(case=case), self.assertRaisesRegex(device_fleet.FleetError, "切换静音"):
                backend.execute("test_phone", cfg, "mute_on", state)
        self.assertTrue(backend.execute("test_phone", cfg, "mute_on", state)["ok"])
        self.assertEqual(actions, [["exec-out", "dumpsys", "audio"]] * 10)
        self.assertEqual(state, {})
        self.assertTrue(backend.execute("test_phone", cfg, "mute", state)["ok"])
        self.assertTrue(backend.execute("test_phone", cfg, "unmute", state)["ok"])
        self.assertEqual(actions[-2:], [["shell", "input", "keyevent", "164"], ["shell", "input", "keyevent", "24"]])

    def test_android_media_mute_requires_indented_stdout_and_no_diagnostics(self):
        valid = "  - STREAM_MUSIC:\r\n    Muted: true\r\n"
        samples = (
            ("same-level field", "  - STREAM_MUSIC:\n  Muted: true\n", "", False),
            ("stderr only", "", valid, False),
            ("stderr diagnostic", valid, "dumpsys: incomplete output", False),
            ("invalid bytes", valid.encode("utf-8") + b"\xff", "", False),
            ("replacement character", valid + "\ufffd", "", False),
            ("embedded control", valid + "\x00", "", False),
            ("valid text", valid, "", True),
            ("valid bytes", valid.encode("utf-8"), b"", True),
        )
        for label, stdout, stderr, expected in samples:
            with self.subTest(label=label):
                actions = []

                def run(argv, **_kwargs):
                    if argv[-1] == "devices":
                        return _ok("List of devices attached\nTEST-ANDROID\tdevice\n")
                    if argv[-2:] == ["getprop", "ro.product.model"]:
                        return _ok("Test Android")
                    actions.append(argv)
                    return subprocess.CompletedProcess(argv, 0, stdout, stderr)

                backend = device_fleet.AndroidPhoneBackend(run=run)
                cfg = {"serial": "TEST-ANDROID", "model": "Test Android"}
                if expected:
                    self.assertTrue(backend.execute("test_phone", cfg, "mute_on", {})["ok"])
                else:
                    with self.assertRaisesRegex(device_fleet.FleetError, "无法确认"):
                        backend.execute("test_phone", cfg, "mute_on", {})
                self.assertEqual(actions, [[device_fleet.ADB_BIN, "-s", "TEST-ANDROID", "exec-out", "dumpsys", "audio"]])

    def test_android_model_mismatch_fails_closed(self):
        with tempfile.TemporaryDirectory() as td:
            def wrong_model_run(argv: list[str], **_kwargs):
                if argv[-1] == "devices":
                    return _ok("List of devices attached\nSER-A\tdevice\n")
                if argv[-2:] == ["getprop", "ro.product.model"]:
                    return _ok("WRONG-MODEL\n")
                return _ok()

            ctrl = self._make_ctrl(Path(td), wrong_model_run)
            with self.assertRaises(home_devices.DeviceError) as ctx:
                ctrl.execute_action("android_primary", "home")
            self.assertIn("型号校验不匹配", ctx.exception.speech)

    def test_mac_mute_operations_respect_requested_state(self):
        import shlex
        from unittest.mock import patch

        for route in ("local", "ssh", "betterdisplay_fallback", "betterdisplay_direct"):
            for initially_muted in (True, False):
                for op, expected in (("mute_on", True), ("unmute", False), ("mute", not initially_muted)):
                    with self.subTest(route=route, initially_muted=initially_muted, op=op):
                        muted = initially_muted
                        writes = []

                        def run(argv, **_kwargs):
                            nonlocal muted
                            if route == "ssh":
                                self.assertEqual(argv[0], device_fleet.SSH_BIN)
                                self.assertIn("test-mac", argv)
                                argv = shlex.split(argv[-1])
                            if argv[0] == device_fleet.BETTER_DISPLAY_BIN:
                                if argv[-1] == "-volume":
                                    return _ok("0.50")
                                if argv[-1] == "-mute":
                                    return _ok("on" if muted else "off")
                                self.assertIn(argv[-1], ("-mute=on", "-mute=off"))
                                muted = argv[-1] == "-mute=on"
                            else:
                                self.assertEqual(argv[0], device_fleet.OSASCRIPT_BIN)
                                script = argv[-1]
                                if "get volume settings" in script:
                                    if route == "betterdisplay_fallback":
                                        return _ok("missing value|false")
                                    return _ok(f"50|{str(muted).lower()}")
                                self.assertIn(script, ("set volume output muted true", "set volume output muted false"))
                                muted = script.endswith(" true")
                            writes.append(muted)
                            return _ok()

                        backend = device_fleet.MacComputerBackend(run=run)
                        cfg = {"backend": "ssh" if route == "ssh" else "local", "ssh_host": "test-mac"}
                        if route == "betterdisplay_fallback":
                            cfg["volume_display"] = "Test Display"
                        for _ in range(1 if op == "mute" else 2):
                            with patch.object(device_fleet, "_ensure_private_dir"):
                                if route == "betterdisplay_direct":
                                    reply = backend.execute_betterdisplay_volume("Test Mac", "Test Display", op)
                                else:
                                    reply = backend.execute("test_mac", cfg, op)
                            self.assertTrue(reply["ok"])
                            self.assertEqual(muted, expected)
                            self.assertEqual(writes[-1], expected)

    def test_mac_local_betterdisplay_volume_fallback_and_ssh_remote(self):
        calls: list[tuple[list[str], bytes | str | None]] = []
        with tempfile.TemporaryDirectory() as td:
            def mac_run(argv: list[str], **kwargs):
                calls.append((list(argv), kwargs.get("input_data")))
                pb_res = _pb_jxa_reply(argv)
                if pb_res is not None:
                    return pb_res
                joined = " ".join(argv)
                if "ssh" in argv[0]:
                    if "get volume settings" in joined:
                        return _ok("55|false\n")
                    if "set volume output volume" in joined:
                        return _ok()
                    return _ok("ok")
                if "osascript" in argv[0] and "get volume settings" in joined:
                    return _ok("missing value|false\n")
                if "BetterDisplay" in argv[0] and "-volume" in argv and "get" in argv:
                    return _ok("0.50\n")
                if "BetterDisplay" in argv[0] and "-mute" in argv and "get" in argv:
                    return _ok("off\n")
                return _ok()

            ctrl = self._make_ctrl(Path(td), mac_run)

            v_res = ctrl.execute_action("local_mac", "volume_up")
            self.assertTrue(v_res["ok"])
            self.assertEqual(v_res["volume"], 58)
            self.assertTrue(any("-volume=0.58" in " ".join(c[0]) for c in calls))

            m_res = ctrl.execute_action("local_mac", "mute")
            self.assertIn("已静音", m_res["speech"])
            self.assertTrue(any("-mute=on" in " ".join(c[0]) for c in calls))

            import base64 as _b64_m
            import shlex as _shlex_m
            t_res = ctrl.execute_action("local_mac", "input_text", text="hello; $(rm -rf)")
            self.assertTrue(t_res["ok"])
            local_set = [json.loads(c[1].decode("utf-8")) for c in calls if c[0][-1] == device_fleet._JXA_PB_SET]
            self.assertEqual(len(local_set), 1)
            self.assertEqual(_b64_m.b64decode(local_set[0]["textB64"]), b"hello; $(rm -rf)")
            self.assertTrue(local_set[0]["markerToken"])

            rv_res = ctrl.execute_action("remote_mac", "volume_up")
            self.assertEqual(rv_res["volume"], 63)
            ra_res = ctrl.execute_action("remote_mac", "open_app", app="微信")
            self.assertTrue(ra_res["ok"])
            self.assertTrue(any("WeChat" in " ".join(c[0]) for c in calls))

            rt_res = ctrl.execute_action("remote_mac", "input_text", text="你好 $(whoami)")
            self.assertTrue(rt_res["ok"])
            self.assertFalse(any("$(whoami)" in " ".join(c[0]) for c in calls))
            ssh_remote_paste = [
                json.loads(c[1].decode("utf-8"))
                for c in calls
                if c[0] and c[0][0].endswith("ssh") and _shlex_m.quote(device_fleet._JXA_MAC_REMOTE_PASTE) in c[0][-1]
            ]
            self.assertEqual(len(ssh_remote_paste), 1)
            self.assertEqual(_b64_m.b64decode(ssh_remote_paste[0]["textB64"]), "你好 $(whoami)".encode("utf-8"))
            self.assertTrue(ssh_remote_paste[0]["markerToken"])
            self.assertFalse(
                any(
                    c[0]
                    and c[0][0].endswith("ssh")
                    and (
                        _shlex_m.quote(device_fleet._JXA_PB_SNAPSHOT) in c[0][-1]
                        or _shlex_m.quote(device_fleet._JXA_PB_RESTORE) in c[0][-1]
                    )
                    for c in calls
                )
            )

    def test_iphone_mirroring_and_voice_target_switching_and_context(self):
        calls: list[list[str]] = []
        with tempfile.TemporaryDirectory() as td:
            def ip_run(argv: list[str], **_kwargs):
                calls.append(list(argv))
                pb_res = _pb_jxa_reply(argv)
                if pb_res is not None:
                    return pb_res
                joined = " ".join(argv)
                if "System Events" in joined and "AXMenuItemCmdChar" in joined:
                    return _ok("connected\n")
                if "frontmost is true" in joined:
                    return _ok("com.apple.ScreenContinuity\n")
                return _ok()

            ctrl = self._make_ctrl(Path(td), ip_run)

            sw1 = ctrl.handle_voice("控制主力手机")
            self.assertTrue(sw1["matched"] and sw1["ok"])
            self.assertEqual(sw1["switch_target"], {"id": "android_primary", "name": "Primary Android", "kind": "android"})

            sw2 = ctrl.handle_voice("切回本机电脑")
            self.assertEqual(sw2["switch_target"], {"id": "local", "name": "本机电脑", "kind": "local"})

            self.assertEqual(ctrl.parse_voice_commands("打开 iPhone 镜像"), [("iphone", "open", {})])
            self.assertEqual(ctrl.parse_voice_commands("关闭 iPhone 镜像"), [("iphone", "close", {})])
            self.assertEqual(ctrl.parse_voice_commands("iPhone 打开小红书"), [("iphone", "open_app", {"app": "小红书"})])
            self.assertEqual(ctrl.parse_voice_commands("iPhone 输入：Hello, World"), [("iphone", "input_text", {"text": "Hello, World"})])

            res_ip = ctrl.execute_action("iphone", "open_app", app="小红书")
            self.assertTrue(res_ip["ok"])
            self.assertTrue(any(c[-1] == device_fleet._JXA_PB_SET for c in calls))

            self.assertEqual(ctrl.parse_voice_commands("打开微信", active_target="android_primary"), [("android_primary", "open_app", {"app": "微信"})])
            self.assertEqual(ctrl.parse_voice_commands("下滑", active_target="android_primary"), [("android_primary", "scroll_down", {})])
            self.assertEqual(ctrl.parse_voice_commands("输入：hello 123", active_target="android_primary"), [("android_primary", "input_text", {"text": "hello 123"})])
            self.assertEqual(ctrl.parse_voice_commands("今天天气怎么样", active_target="android_primary"), [])

            self.assertEqual(ctrl.parse_voice_commands("关闭远程Mac。"), [("remote_mac", "off", {})])
            self.assertEqual(ctrl.parse_voice_commands("远程Mac 音量调到 40"), [("remote_mac", "set_volume", {"value": 40})])
            self.assertEqual(ctrl.parse_voice_commands("本机电脑 音量调大"), [("local_mac", "volume_up", {})])

    def test_codex_security_and_parser_regressions(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            real_cfg = tmp / "real.json"
            real_cfg.write_text("{}", encoding="utf-8")
            sym_cfg = tmp / "sym.json"
            sym_cfg.symlink_to(real_cfg)
            with self.assertRaises(home_devices.DeviceError):
                home_devices.HomeDevicesController(config_path=sym_cfg, state_path=tmp / "s1.json", run=lambda *a, **k: _ok())

            wide_cfg = tmp / "wide.json"
            wide_cfg.write_text("{}", encoding="utf-8")
            os.chmod(wide_cfg, 0o666)
            with self.assertRaises(home_devices.DeviceError):
                home_devices.HomeDevicesController(config_path=wide_cfg, state_path=tmp / "s2.json", run=lambda *a, **k: _ok())

            ctrl = self._make_ctrl(tmp, lambda *a, **k: _ok("List of devices attached\n"))
            self.assertEqual(ctrl.parse_voice_commands("输入：关闭电视"), [])
            self.assertEqual(ctrl.parse_voice_commands("输入：切回本机"), [])
            self.assertEqual(
                ctrl.parse_voice_commands("输入：关闭电视", active_target="android_primary"),
                [("android_primary", "input_text", {"text": "关闭电视"})],
            )
            self.assertEqual(ctrl.parse_voice_commands("请解释手机截图怎么实现", active_target="android_primary"), [])
            self.assertEqual(ctrl.parse_voice_commands("不要关闭电视"), [])
            self.assertEqual(ctrl.parse_voice_commands("别打开主力手机"), [])
            self.assertEqual(
                ctrl.parse_voice_commands("控制主力手机，然后打开微信"),
                [("control_target", "switch", {"text": "android_primary"}), ("android_primary", "open_app", {"app": "微信"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("控制主力手机，打开微信"),
                [("control_target", "switch", {"text": "android_primary"}), ("android_primary", "open_app", {"app": "微信"})],
            )
            self.assertEqual(ctrl.parse_voice_commands("主力手机 打开 com.tencent.mm"), [("android_primary", "open_app", {"app": "com.tencent.mm"})])
            self.assertEqual(ctrl.parse_voice_commands("本机电脑 音量 1.5"), [])
            self.assertEqual(ctrl.parse_voice_commands("主力手机 取消静音"), [("android_primary", "unmute", {})])
            self.assertEqual(ctrl.parse_voice_commands("iPhone 截图"), [])
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("iphone", "screenshot")

            ctrl.config["computers"]["bad"] = {"name": "Bad", "backend": "bogus"}
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("bad", "volume_up")
            with self.assertRaises(home_devices.FleetError):
                device_fleet._validate_mirror_command(["/bin/bash", "/tmp/evil.sh"])
            ctrl.config["phones"]["nomodel"] = {"name": "NoModel", "backend": "android_adb", "wifi_hosts": ["192.0.2.9:5555"], "model": ""}
            ser, how = ctrl.android_backend.resolve_serial("nomodel", ctrl.config["phones"]["nomodel"], allow_wifi_probe=True)
            self.assertIsNone(ser)
            self.assertEqual(how, "offline")

            st = ctrl.status()
            self.assertNotIn("serial", st["phones"]["android_primary"])

            calls: list[tuple[list[str], bytes | str | None]] = []
            def adb_run(argv: list[str], **kwargs):
                calls.append((list(argv), kwargs.get("input_data")))
                if argv[-1] == "devices":
                    return _ok("List of devices attached\nSER-A\tdevice\n")
                if argv[-2:] == ["getprop", "ro.product.model"]:
                    return _ok("MODEL-A\n")
                return _ok("OK")

            ctrl_adb = self._make_ctrl(tmp, adb_run)
            with self.assertRaises(home_devices.DeviceError):
                ctrl_adb.execute_action("android_primary", "input_text", text="bad\nline")
            ctrl_adb.execute_action("android_primary", "input_text", text="a;rm -rf /")
            shell_calls = [(argv, inp) for argv, inp in calls if "shell" in argv and "input" in " ".join(argv)]
            self.assertEqual(len(shell_calls), 1)
            self.assertFalse(any("a;rm" in tok for tok in shell_calls[0][0]))
            self.assertEqual(shell_calls[0][1], b"a;rm%s-rf%s/\n")

            calls.clear()
            ctrl_adb.execute_action("android_primary", "set_volume", value=50)
            up_count = sum(1 for argv, _ in calls if argv[-2:] == ["keyevent", "24"])
            down_count = sum(1 for argv, _ in calls if argv[-2:] == ["keyevent", "25"])
            self.assertEqual(down_count, 15)
            self.assertEqual(up_count, 8)

            ctrl_wrong_ip = self._make_ctrl(tmp, lambda *a, **k: _ok("Cursor\n" if "frontmost is true" in " ".join(a[0]) else "connected\n"))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_wrong_ip.execute_action("iphone", "home")

            sync_cfg = tmp / "sync.json"
            sync_cfg.write_text(json.dumps({"computers": {"remote_mac": {"ssh_host": "192.0.2.55"}}}), encoding="utf-8")
            os.chmod(sync_cfg, 0o600)
            ctrl_sync = home_devices.HomeDevicesController(config_path=sync_cfg, state_path=tmp / "s3.json", run=lambda *a, **k: _ok())
            self.assertEqual(ctrl_sync.config["displays"]["remote_mac"]["ssh_host"], "192.0.2.55")

    def test_round2_hardening_regressions(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            ctrl = self._make_ctrl(tmp, lambda *a, **k: _ok("List of devices attached\n"))

            self.assertEqual(ctrl.parse_voice_commands("打开电视？"), [])
            self.assertEqual(ctrl.parse_voice_commands("请别打开电视"), [])
            self.assertEqual(ctrl.parse_voice_commands("不要打开主屏，然后副屏"), [])
            self.assertEqual(ctrl.parse_voice_commands("空调制冷26.5度"), [])
            self.assertEqual(ctrl.parse_voice_commands("电视取消静音"), [("tv", "unmute", {})])

            self.assertEqual(
                ctrl.parse_voice_commands("控制主力手机，然后输入：hello，世界"),
                [("control_target", "switch", {"text": "android_primary"}), ("android_primary", "input_text", {"text": "hello，世界"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("控制主力手机，切回本机，控制主力手机"),
                [
                    ("control_target", "switch", {"text": "android_primary"}),
                    ("control_target", "switch", {"text": "local"}),
                    ("control_target", "switch", {"text": "android_primary"}),
                ],
            )

            probed: list[str] = []
            no_tv_cfg = tmp / "notv.json"
            no_tv_cfg.write_text(json.dumps({"tv": {"subnet": "", "subnets": [], "model": ""}}), encoding="utf-8")
            os.chmod(no_tv_cfg, 0o600)
            ctrl_notv = home_devices.HomeDevicesController(
                config_path=no_tv_cfg,
                state_path=tmp / "s_notv.json",
                run=lambda *a, **k: _ok(),
                port_open=lambda h, p, _t: (probed.append(f"{h}:{p}") or False),
            )
            self.assertIsNone(ctrl_notv._adb_tv_serial())
            self.assertEqual(probed, [])

            st = ctrl.status()
            self.assertNotIn("serial", st["android_ir"])
            self.assertNotIn("cached_serial", st["tv"])
            self.assertIn("cached_endpoint_set", st["tv"])

            real_state = tmp / "real_state.json"
            real_state.write_text("{}", encoding="utf-8")
            sym_state = tmp / "sym_state.json"
            sym_state.symlink_to(real_state)
            with self.assertRaises(home_devices.DeviceError):
                home_devices.HomeDevicesController(config_path=tmp / "devices.json", state_path=sym_state, run=lambda *a, **k: _ok())

            with self.assertRaises(home_devices.FleetError):
                device_fleet._validate_mirror_command(["/bin/bash", "-c", "evil", "phone-on-portrait.sh"])
            conflict_cfg = tmp / "conflict.json"
            conflict_cfg.write_text(json.dumps({"displays": {"remote_mac": {"ssh_host": "192.0.2.1"}}, "computers": {"remote_mac": {"ssh_host": "192.0.2.2"}}}), encoding="utf-8")
            os.chmod(conflict_cfg, 0o600)
            with self.assertRaises(home_devices.DeviceError):
                home_devices.HomeDevicesController(config_path=conflict_cfg, state_path=tmp / "sc.json", run=lambda *a, **k: _ok())

            ctrl.config["phones"]["badp"] = {"name": "BadPhone", "backend": "unknown_proto"}
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("badp", "home")

            ctrl.config["phones"]["wifi_in_serial"] = {"name": "WiFiSer", "backend": "android_adb", "serial": "192.0.2.99:5555", "model": ""}
            with self.assertRaises(home_devices.FleetError):
                ctrl.android_backend.resolve_serial("wifi_in_serial", ctrl.config["phones"]["wifi_in_serial"], allow_wifi_probe=True)

            ctrl_adb = self._make_ctrl(tmp, lambda a, **k: _ok("List of devices attached\nSER-A\tdevice\n") if a[-1] == "devices" else (_ok("MODEL-A\n") if "ro.product.model" in a else _ok("OK")))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_adb.execute_action("android_primary", "input_text", text="\nleading_newline")

    def test_round3_codex_final_regressions(self):
        from unittest import mock
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)

            sub_dir = tmp / "pubdir"
            sub_dir.mkdir(mode=0o755)
            os.chmod(sub_dir, 0o755)
            cfg_ok = tmp / "cfg_ok.json"
            cfg_ok.write_text("{}", encoding="utf-8")
            os.chmod(cfg_ok, 0o600)
            st_bad = sub_dir / "state.json"
            st_bad.write_text("{}", encoding="utf-8")
            os.chmod(st_bad, 0o600)
            with self.assertRaises(home_devices.DeviceError):
                home_devices.HomeDevicesController(config_path=cfg_ok, state_path=st_bad, run=lambda *a, **k: _ok())

            dir_ok = tmp / "privdir"
            dir_ok.mkdir(mode=0o700)
            st_mode_bad = dir_ok / "state.json"
            st_mode_bad.write_text("{}", encoding="utf-8")
            os.chmod(st_mode_bad, 0o644)
            with self.assertRaises(home_devices.DeviceError):
                home_devices.HomeDevicesController(config_path=cfg_ok, state_path=st_mode_bad, run=lambda *a, **k: _ok())

            st_retry = dir_ok / "retry.json"
            ctrl_r = home_devices.HomeDevicesController(config_path=cfg_ok, state_path=st_retry, run=lambda *a, **k: _ok())
            ctrl_r.state["tv"]["serial"] = "192.0.2.10:5555"
            with mock.patch("home_devices.os.replace", side_effect=OSError("disk hiccup")):
                with self.assertRaises(OSError):
                    ctrl_r._save_state()
            ctrl_r._save_state()
            ctrl_r2 = home_devices.HomeDevicesController(config_path=cfg_ok, state_path=st_retry, run=lambda *a, **k: _ok())
            self.assertEqual(ctrl_r2.state["tv"]["serial"], "192.0.2.10:5555")

            probed: list[str] = []
            cfg_tv = tmp / "tv.json"
            cfg_tv.write_text(json.dumps({"tv": {"subnet": "192.0.2", "subnets": ["192.0.2"], "model": "TV-M"}}), encoding="utf-8")
            os.chmod(cfg_tv, 0o600)
            st_tv = dir_ok / "tv_state.json"
            st_tv.write_text(json.dumps({"tv": {"serial": "198.51.100.77:5555"}}), encoding="utf-8")
            os.chmod(st_tv, 0o600)
            ctrl_tv = home_devices.HomeDevicesController(
                config_path=cfg_tv,
                state_path=st_tv,
                run=lambda *a, **k: _ok(),
                port_open=lambda h, p, _t: (probed.append(f"{h}:{p}") or False),
            )
            ctrl_tv._adb_tv_serial()
            self.assertFalse(any(p.startswith("198.51.100.") for p in probed))

            with self.assertRaises(home_devices.FleetError):
                device_fleet._validate_mirror_command(["scrcpy"])

            ctrl = self._make_ctrl(tmp, lambda *a, **k: _ok("List of devices attached\n"))
            self.assertEqual(ctrl.parse_voice_commands("关掉副屏？，主屏"), [])
            self.assertEqual(ctrl.parse_voice_commands("请别静音电视"), [])
            self.assertEqual(ctrl.parse_voice_commands("输入：, hello", active_target="android_primary"), [("android_primary", "input_text", {"text": ", hello"})])
            bad_cmds = ctrl.parse_voice_commands("输入：\nfoo", active_target="android_primary")
            self.assertEqual(bad_cmds, [("android_primary", "input_text", {"text": "\nfoo"})])
            ctrl_adb2 = self._make_ctrl(tmp, lambda a, **k: _ok("List of devices attached\nSER-A\tdevice\n") if a[-1] == "devices" else (_ok("MODEL-A\n") if "ro.product.model" in a else _ok("OK")))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_adb2.execute_action("android_primary", "input_text", text=bad_cmds[0][2]["text"])

            ctrl.config["phones"]["colon"] = {"name": "Colon", "backend": "android_adb", "serial": "192.0.2.99:5555", "model": "MODEL-A"}
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("colon", "home")

            tv_cfg = tmp / "tv_fb.json"
            tv_cfg.write_text(json.dumps({"tv": {"subnet": "", "subnets": [], "model": "", "miremote_name": "智能电视"}}), encoding="utf-8")
            os.chmod(tv_cfg, 0o600)
            ctrl_fb = home_devices.HomeDevicesController(
                config_path=tv_cfg,
                state_path=tmp / "s_fb.json",
                run=lambda *a, **k: _ok(),
            )
            ctrl_fb._miremote_control_tv = lambda name, op: {"ok": True, "speech": f"fb:{op}"}  # type: ignore[method-assign]
            self.assertEqual(ctrl_fb.execute_action("tv", "unmute")["speech"], "fb:unmute")

            import base64 as _b64
            with self.assertRaises(home_devices.DeviceError):
                ctrl_fail_pb = self._make_ctrl(tmp, lambda argv, **_k: _pb_jxa_reply(argv, fail_snap=True) or _ok())
                ctrl_fail_pb.execute_action("local_mac", "input_text", text="secret")

            rich_items = [
                {
                    "public.utf8-plain-text": _b64.b64encode(b"line1\r\nline2\r").decode("ascii"),
                    "public.png": _b64.b64encode(b"\x89PNG\r\n\x1a\nRICH").decode("ascii"),
                }
            ]
            seen_restore: list[dict] = []
            def cr_run(argv, **kwargs):
                if argv[-1] == device_fleet._JXA_PB_RESTORE:
                    seen_restore.append(json.loads((kwargs.get("input_data") or b"{}").decode("utf-8")))
                pb_res = _pb_jxa_reply(argv, items=rich_items, change_count=41)
                if pb_res is not None:
                    return pb_res
                return _ok()
            ctrl_cr = self._make_ctrl(tmp, cr_run)
            ctrl_cr.execute_action("local_mac", "input_text", text="typed")
            self.assertEqual(seen_restore[-1]["expectedChangeCount"], 42)
            self.assertEqual(seen_restore[-1]["beforeChangeCount"], 41)
            self.assertEqual(seen_restore[-1]["items"], rich_items)

    def test_round4_codex_final_regressions(self):
        import io
        import signal
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            ctrl = self._make_ctrl(tmp, lambda *a, **k: _ok("List of devices attached\n"))

            # 1. Embedded "输入：" inside prose must not trigger input_text, while anchored prefix still works
            self.assertEqual(ctrl.parse_voice_commands("测试说明中写着 iPhone 输入：示例文本"), [])
            self.assertEqual(ctrl.parse_voice_commands("文档上写着远程 Mac 输入：样例内容"), [])
            self.assertEqual(ctrl.parse_voice_commands("主力手机 输入：hello"), [("android_primary", "input_text", {"text": "hello"})])

            # 2. Leading-zero / Unicode cached TV host must fail closed without port probe
            for bad_serial in ("192.0.02.88:5555", "192.0.2.²:5555"):
                probed: list[str] = []
                dir_ok = tmp / f"tv_{len(bad_serial)}"
                dir_ok.mkdir(mode=0o700, exist_ok=True)
                cfg_tv = tmp / f"cfg_tv_{len(bad_serial)}.json"
                cfg_tv.write_text(json.dumps({"tv": {"subnet": "192.0.2", "subnets": ["192.0.2"], "model": "TV-M"}}), encoding="utf-8")
                os.chmod(cfg_tv, 0o600)
                st_tv = dir_ok / "state.json"
                st_tv.write_text(json.dumps({"tv": {"serial": bad_serial}}), encoding="utf-8")
                os.chmod(st_tv, 0o600)
                ctrl_tv = home_devices.HomeDevicesController(
                    config_path=cfg_tv,
                    state_path=st_tv,
                    run=lambda *a, **k: _ok(),
                    port_open=lambda h, p, _t: (probed.append(f"{h}:{p}") or False),
                )
                ctrl_tv._adb_tv_serial()
                self.assertEqual(probed[0], "192.0.2.2:5555")
                self.assertNotIn(bad_serial, probed)

            # 3. Restore failure raises DeviceError on local Mac & iPhone; ownership change skips restore cleanly
            def _restore_fail_run(argv, **kwargs):
                pb_res = _pb_jxa_reply(argv, fail_restore=True)
                if pb_res is not None:
                    return pb_res
                return _ok("com.apple.ScreenContinuity\n")

            ctrl_rf = self._make_ctrl(tmp, _restore_fail_run)
            with self.assertRaises(home_devices.DeviceError):
                ctrl_rf.execute_action("local_mac", "input_text", text="typed")

            ctrl_rf.iphone_backend._verify_frontmost_mirror = lambda: True  # type: ignore[method-assign]
            ctrl_rf.iphone_backend._ensure_frontmost_or_fail = lambda _cfg: None  # type: ignore[method-assign]
            ctrl_rf.iphone_backend._guarded_keystroke = lambda *a, **k: None  # type: ignore[method-assign]
            with self.assertRaises(home_devices.DeviceError):
                ctrl_rf.execute_action("iphone", "input_text", text="typed")

            ctrl_owned = self._make_ctrl(tmp, lambda argv, **_k: _pb_jxa_reply(argv, restore_reason="ownership_changed") or _ok())
            self.assertTrue(ctrl_owned.execute_action("local_mac", "input_text", text="typed")["ok"])

            # 4. SIGTERM during paste OR during restore completes restore & raises SystemExit(143)
            restored: list[bytes] = []
            def _sig_pb(argv, **kwargs):
                if argv[-1] == device_fleet._JXA_PB_RESTORE:
                    restored.append(kwargs.get("input_data"))
                return _pb_jxa_reply(argv)
            with self.assertRaises(SystemExit) as cm:
                with device_fleet._temporary_clipboard(_sig_pb, b"new-clip", lambda _s: None, 0.01):
                    os.kill(os.getpid(), signal.SIGTERM)
            self.assertEqual(cm.exception.code, 143)
            self.assertEqual(len(restored), 1)
            self.assertEqual(json.loads(restored[0].decode("utf-8"))["expectedChangeCount"], 11)

            restored2: list[bytes] = []
            continued = False
            def _sig_during_restore(_s):
                os.kill(os.getpid(), signal.SIGTERM)
            def _sig_pb2(argv, **kwargs):
                if argv[-1] == device_fleet._JXA_PB_RESTORE:
                    restored2.append(kwargs.get("input_data"))
                return _pb_jxa_reply(argv)
            with self.assertRaises(SystemExit) as cm2:
                with device_fleet._temporary_clipboard(_sig_pb2, b"new-clip-2", _sig_during_restore, 0.01):
                    pass
                continued = True
            self.assertFalse(continued)
            self.assertEqual(cm2.exception.code, 143)
            self.assertEqual(len(restored2), 1)

            # 4b. Exception during paste + restore failure propagates FleetError mentioning restore failure
            def _fail_restore_pb(argv, **kwargs):
                return _pb_jxa_reply(argv, fail_restore=True)
            with self.assertRaises(home_devices.FleetError) as cm_both:
                with device_fleet._temporary_clipboard(_fail_restore_pb, b"new", lambda _s: None, 0.01):
                    raise home_devices.FleetError("paste boom")
            self.assertIn("剪贴板恢复失败", cm_both.exception.speech)

            # 4c. SIGTERM during paste OR during restore + restore failure raises CancelledWithRestoreError and aborts chains
            with mock.patch("sys.stderr", io.StringIO()) as err1:
                with self.assertRaises(device_fleet.CancelledWithRestoreError) as cm_r1:
                    with device_fleet._temporary_clipboard(_fail_restore_pb, b"new", lambda _s: None, 0.01):
                        os.kill(os.getpid(), signal.SIGTERM)
                self.assertEqual(cm_r1.exception.code, 143)
                self.assertTrue(cm_r1.exception.restore_failed)
                self.assertIn(device_fleet.CLIPBOARD_RESTORE_FAILED_SENTINEL, err1.getvalue())

            with mock.patch("sys.stderr", io.StringIO()) as err2:
                with self.assertRaises(device_fleet.CancelledWithRestoreError) as cm_r2:
                    with device_fleet._temporary_clipboard(_fail_restore_pb, b"new", _sig_during_restore, 0.01):
                        pass
                self.assertEqual(cm_r2.exception.code, 143)
                self.assertTrue(cm_r2.exception.restore_failed)
                self.assertIn(device_fleet.CLIPBOARD_RESTORE_FAILED_SENTINEL, err2.getvalue())

            # 4d. Failed paste + SIGTERM during restore + failed restore exits 143 and aborts handle_voice chains
            chain_calls2: list[str] = []
            ctrl_chain2 = self._make_ctrl(tmp, lambda argv, **kwargs: _pb_jxa_reply(argv, fail_restore=True) or _ok())
            with mock.patch("sys.stderr", io.StringIO()) as err3, self.assertRaises(device_fleet.CancelledWithRestoreError):
                def _fail_restore_sleep(_d):
                    os.kill(os.getpid(), signal.SIGTERM)
                with device_fleet._temporary_clipboard(_fail_restore_pb, b"new", _fail_restore_sleep, 0.01):
                    raise home_devices.FleetError("paste boom")
            self.assertIn(device_fleet.CLIPBOARD_RESTORE_FAILED_SENTINEL, err3.getvalue())

            chain_calls: list[str] = []
            def _chain_sig_run(argv, **kwargs):
                if argv and argv[-1] == device_fleet._JXA_PB_SET:
                    os.kill(os.getpid(), signal.SIGTERM)
                    return _ok("", returncode=1)
                return _pb_jxa_reply(argv, fail_restore=True) or _ok("", returncode=1)
            ctrl_chain = self._make_ctrl(tmp, _chain_sig_run)
            ctrl_chain.iphone_backend._verify_frontmost_mirror = lambda: True  # type: ignore[method-assign]
            ctrl_chain.iphone_backend._ensure_frontmost_or_fail = lambda _cfg: None  # type: ignore[method-assign]
            ctrl_chain.iphone_backend._guarded_keystroke = lambda *a, **k: chain_calls.append("key")  # type: ignore[method-assign]
            with mock.patch("sys.stderr", io.StringIO()), self.assertRaises(device_fleet.CancelledWithRestoreError):
                ctrl_chain.handle_voice("iPhone 打开微信，然后返回主页", active_target="iphone")
            self.assertEqual(chain_calls, ["key"])

            chain_calls2.clear()
            ctrl_chain2.iphone_backend._verify_frontmost_mirror = lambda: True  # type: ignore[method-assign]
            ctrl_chain2.iphone_backend._ensure_frontmost_or_fail = lambda _cfg: None  # type: ignore[method-assign]
            in_paste = [False]
            ctrl_chain2.iphone_backend.sleep = lambda _d: (os.kill(os.getpid(), signal.SIGTERM) if in_paste[0] else None)  # type: ignore[method-assign]
            def _boom_keystroke(*_a, **_k):
                if len(chain_calls2) == 0:
                    chain_calls2.append("spotlight")
                    return None
                in_paste[0] = True
                raise home_devices.FleetError("paste fail")
            ctrl_chain2.iphone_backend._guarded_keystroke = _boom_keystroke  # type: ignore[method-assign]
            with mock.patch("sys.stderr", io.StringIO()), self.assertRaises(device_fleet.CancelledWithRestoreError):
                ctrl_chain2.handle_voice("iPhone 打开微信，然后返回主页", active_target="iphone")
            self.assertEqual(chain_calls2, ["spotlight"])

            # 5. Chained literal preserves trailing newline; multi-clause chains & !?/！？ delimiters & custom local backend fail closed
            chain_cmds = ctrl.parse_voice_commands("控制 主力手机，然后输入：abc\n")
            self.assertEqual(chain_cmds, [("control_target", "switch", {"text": "android_primary"}), ("android_primary", "input_text", {"text": "abc\n"})])
            ctrl_adb_nl = self._make_ctrl(tmp, lambda a, **k: _ok("List of devices attached\nSER-A\tdevice\n") if a[-1] == "devices" else (_ok("MODEL-A\n") if "ro.product.model" in a else _ok("OK")))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_adb_nl.execute_action("android_primary", "input_text", text=chain_cmds[1][2]["text"])
            self.assertEqual(ctrl.handle_voice("输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            self.assertEqual(ctrl.handle_voice("\n输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            self.assertEqual(ctrl.handle_voice("主力手机 输入：   "), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            self.assertEqual(ctrl.handle_voice("控制 主力手机，然后输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            self.assertEqual(ctrl.handle_voice("打开电视然后关闭空调然后输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            self.assertEqual(ctrl.handle_voice("打开电视再输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            for sep in ("！", "!", "？", "?"):
                self.assertEqual(ctrl.parse_voice_commands(f"打开电视{sep}输入："), [])
                self.assertEqual(ctrl.handle_voice(f"打开电视{sep}输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            for comma_empty in (
                "输入，",
                "输入,",
                "打开电视然后输入，",
                "打开电视,输入,",
                "打开电视之后输入，",
                "打开电视之后输入：",
                "打开电视之后输入:",
                "打开电视之后输入,",
                "打开电视以后输入，",
                "打开电视然后在电视上输入：",
                "打开电视然后在电视上输入:",
                "打开电视然后在电视上输入，",
                "打开电视然后在电视上输入,",
                "控制 主力手机，然后输入，",
                "打开电视？输入，",
            ):
                self.assertEqual(ctrl.parse_voice_commands(comma_empty, active_target="android_primary"), [], comma_empty)
                self.assertEqual(ctrl.handle_voice(comma_empty, active_target="android_primary"), {"matched": True, "ok": False, "speech": "要输入的文本为空"}, comma_empty)
            self.assertEqual(ctrl.parse_voice_commands("打开电视然后在电视上输入：hello", active_target="android_primary"), [])
            self.assertEqual(
                ctrl.handle_voice("打开电视然后在电视上输入：hello", active_target="android_primary"),
                {"matched": True, "ok": False, "speech": "当前未选定可输入的远程设备，已取消输入"},
            )
            self.assertEqual(
                ctrl.parse_voice_commands("打开电视，输入，hello", active_target="android_primary"),
                [("tv", "on", {}), ("android_primary", "input_text", {"text": "hello"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("打开电视！输入：hello，然后关闭空调", active_target="android_primary"),
                [("tv", "on", {}), ("android_primary", "input_text", {"text": "hello，然后关闭空调"})],
            )
            self.assertEqual(ctrl.parse_voice_commands("打开电视?输入：hello", active_target="android_primary"), [("android_primary", "input_text", {"text": "hello"})])
            self.assertEqual(ctrl.parse_voice_commands("打开电视？输入：hello", active_target="android_primary"), [("android_primary", "input_text", {"text": "hello"})])
            self.assertEqual(ctrl.handle_voice("打开电视然后关闭空调然后输入：hello"), {"matched": True, "ok": False, "speech": "当前未选定可输入的远程设备，已取消输入"})
            self.assertEqual(ctrl.handle_voice("输入：hello", active_target="stale_id"), {"matched": True, "ok": False, "speech": "当前未选定可输入的远程设备，已取消输入"})
            ctrl.config["computers"]["my_workstation"] = {"name": "Workstation", "backend": "local"}
            self.assertEqual(ctrl.handle_voice("输入：hello", active_target="my_workstation"), {"matched": True, "ok": False, "speech": "当前未选定可输入的远程设备，已取消输入"})

            # Pre-clear ownership change & pre-paste ownership change abort safely without pasting
            abort_seen: list[str] = []
            def _abort_on_changed(argv, **_k):
                abort_seen.append(argv[-1])
                return _pb_jxa_reply(argv, set_ownership_changed=True) or _ok()
            ctrl_pre = self._make_ctrl(tmp, _abort_on_changed)
            with self.assertRaises(home_devices.DeviceError) as cm_pre:
                ctrl_pre.execute_action("local_mac", "input_text", text="secret")
            self.assertIn("已变更", cm_pre.exception.speech)
            self.assertNotIn(device_fleet._JXA_PB_RESTORE, abort_seen)

            for target_dev in ("local_mac", "remote_mac"):
                ctrl_paste_chg = self._make_ctrl(tmp, lambda argv, **_k: _pb_jxa_reply(argv, paste_ownership_changed=True) or _ok())
                with self.assertRaises(home_devices.DeviceError) as cm_pc:
                    ctrl_paste_chg.execute_action(target_dev, "input_text", text="secret")
                self.assertIn("已变更", cm_pc.exception.speech)

            ip_scripts: list[str] = []
            def _ip_own_run(argv, **_k):
                ip_scripts.append(argv[-1])
                if "ScreenContinuity" in argv[-1]:
                    return _ok("ownership_changed", returncode=1)
                return _pb_jxa_reply(argv) or _ok()
            ctrl_ip_chg = self._make_ctrl(tmp, _ip_own_run)
            ctrl_ip_chg.iphone_backend._verify_frontmost_mirror = lambda: True  # type: ignore[method-assign]
            with self.assertRaises(home_devices.DeviceError) as cm_ipc:
                ctrl_ip_chg.execute_action("iphone", "input_text", text="secret")
            self.assertIn("已变更", cm_ipc.exception.speech)
            self.assertTrue(any("com.viberemote.ephemeral-paste" in s and "AXMenuItemCmdChar" in s for s in ip_scripts))
            self.assertFalse(any('pName is not "iPhone Mirroring"' in s for s in ip_scripts))

            # Spoofed process display name without Apple bundle ID must fail _verify_frontmost_mirror
            ctrl_spoof = self._make_ctrl(tmp, lambda _a, **_k: _ok("not_frontmost"))
            self.assertFalse(ctrl_spoof.iphone_backend._verify_frontmost_mirror())
            ctrl_spoof_echo = self._make_ctrl(tmp, lambda _a, **_k: _ok("iPhone Mirroring\n"))
            self.assertFalse(ctrl_spoof_echo.iphone_backend._verify_frontmost_mirror())

            # Failed clipboard write after clearContents must attempt restore and surface unrecoverable failure
            write_fail_seen: list[tuple[str, dict]] = []
            def _wf_recover_run(argv, input_data=None, **_k):
                res = _pb_jxa_reply(argv, set_write_failed_after_clear=True)
                if argv and argv[-1] == device_fleet._JXA_PB_RESTORE:
                    write_fail_seen.append(("restore", json.loads((input_data or b"{}").decode("utf-8"))))
                return res or _ok()
            ctrl_wf_ok = self._make_ctrl(tmp, _wf_recover_run)
            with self.assertRaises(home_devices.DeviceError) as cm_wf_ok:
                ctrl_wf_ok.execute_action("local_mac", "input_text", text="secret")
            self.assertIn("写入剪贴板失败", cm_wf_ok.exception.speech)
            self.assertNotIn("恢复失败", cm_wf_ok.exception.speech)
            self.assertTrue(write_fail_seen and write_fail_seen[0][1]["failedAfterClear"] is True)
            self.assertEqual(write_fail_seen[0][1]["clearedChangeCount"], 11)

            ctrl_wf_bad = self._make_ctrl(
                tmp,
                lambda argv, **_k: _pb_jxa_reply(argv, set_write_failed_after_clear=True, restore_reason="write_failed_unrecoverable") or _ok(),
            )
            with self.assertRaises(home_devices.DeviceError) as cm_wf_bad:
                ctrl_wf_bad.execute_action("local_mac", "input_text", text="secret")
            self.assertIn("剪贴板恢复失败", cm_wf_bad.exception.speech)

            ctrl_ambig = self._make_ctrl(
                tmp,
                lambda argv, **_k: _pb_jxa_reply(argv, fail_set=True, restore_reason="ambiguous_after_write_error") or _ok(),
            )
            with self.assertRaises(home_devices.DeviceError) as cm_ambig:
                ctrl_ambig.execute_action("local_mac", "input_text", text="secret")
            self.assertIn("剪贴板恢复失败", cm_ambig.exception.speech)

            # SSH remote paste surfaces ownership/incomplete/restore errors cleanly
            ctrl_ssh_own = self._make_ctrl(tmp, lambda argv, **_k: _pb_jxa_reply(argv, paste_ownership_changed=True) or _ok())
            with self.assertRaises(home_devices.DeviceError) as cm_sso:
                ctrl_ssh_own.execute_action("remote_mac", "input_text", text="secret")
            self.assertIn("已变更", cm_sso.exception.speech)

            ctrl_ssh_inc = self._make_ctrl(tmp, lambda argv, **_k: _pb_jxa_reply(argv, remote_incomplete_rep=True) or _ok())
            with self.assertRaises(home_devices.DeviceError) as cm_ssi:
                ctrl_ssh_inc.execute_action("remote_mac", "input_text", text="secret")
            self.assertIn("读取当前剪贴板失败", cm_ssi.exception.speech)

            ctrl_ssh_rf = self._make_ctrl(tmp, lambda argv, **_k: _pb_jxa_reply(argv, remote_restore_failed=True) or _ok())
            with self.assertRaises(home_devices.DeviceError) as cm_ssrf:
                ctrl_ssh_rf.execute_action("remote_mac", "input_text", text="secret")
            self.assertIn("剪贴板恢复失败", cm_ssrf.exception.speech)

            # Non-object JSON ('null', '[]') fails cleanly with FleetError instead of AttributeError
            for bad_json in ("null", "[]"):
                ctrl_bad_ssh = self._make_ctrl(tmp, lambda argv, _bj=bad_json, **_k: _ok(_bj))
                with self.assertRaises(home_devices.DeviceError):
                    ctrl_bad_ssh.execute_action("remote_mac", "input_text", text="secret")
                with self.assertRaises(device_fleet.FleetError):
                    with device_fleet._temporary_clipboard(lambda _a, **_k: _ok(bad_json), b"new", lambda _d: None, 0.0):
                        pass

            # SIGTERM interrupting _JXA_PB_SET sets writeAmbiguous=True and emits restore sentinel on ambiguous_after_write_error
            sig_set_payloads: list[dict] = []
            def _sig_during_set(argv, input_data=None, **_k):
                if argv[-1] == device_fleet._JXA_PB_SNAPSHOT:
                    return _ok(json.dumps({"changeCount": 10, "items": [{"public.utf8-plain-text": "c2F2ZWQ="}]}))
                if argv[-1] == device_fleet._JXA_PB_SET:
                    os.kill(os.getpid(), signal.SIGTERM)
                    return _ok("", returncode=1)
                if argv[-1] == device_fleet._JXA_PB_RESTORE:
                    sig_set_payloads.append(json.loads((input_data or b"{}").decode("utf-8")))
                    return _ok(json.dumps({"restored": False, "reason": "ambiguous_after_write_error"}))
                return _ok()
            with mock.patch("sys.stderr", io.StringIO()) as sig_err, self.assertRaises(device_fleet.CancelledWithRestoreError):
                with device_fleet._temporary_clipboard(_sig_during_set, b"new", lambda _d: None, 0.0):
                    raise AssertionError("must not paste after interrupted set")
            self.assertEqual(len(sig_set_payloads), 1)
            self.assertTrue(sig_set_payloads[0]["writeAmbiguous"])
            self.assertIn(device_fleet.CLIPBOARD_RESTORE_FAILED_SENTINEL, sig_err.getvalue())

            # Android mirror_on and mirror_off fail closed on nonzero subprocess exits
            with tempfile.TemporaryDirectory() as td_m:
                sh_p = Path(td_m) / "phone-on-portrait.sh"
                sh_p.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
                with mock.patch.object(device_fleet, "_validate_mirror_command", return_value=[str(sh_p)]):
                    ctrl_mir = self._make_ctrl(tmp, lambda *_a, **_k: _ok("failed", returncode=23))
                    with self.assertRaises(home_devices.DeviceError):
                        ctrl_mir.execute_action("android_primary", "mirror_on")
                    with self.assertRaises(home_devices.DeviceError):
                        ctrl_mir.execute_action("android_primary", "mirror_off")
                    ctrl_mir.config["phones"]["android_primary"]["mirror_off_cmd"] = ["fixture-off"]
                    with self.assertRaises(home_devices.DeviceError):
                        ctrl_mir.execute_action("android_primary", "mirror_off")

            # Android unlock_wake (including 2nd swipe step), set_volume (including later step), and iPhone close/power (both quit and open) fail closed on nonzero exits
            ctrl_fail_all = self._make_ctrl(tmp, lambda a, **_k: _ok("List of devices attached\nSER-A\tdevice\n") if a[-1] == "devices" else (_ok("MODEL-A\n") if "ro.product.model" in a else (_ok("Physical size: 1080x2340\n") if "wm" in a else _ok("err", returncode=1))))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_fail_all.execute_action("android_primary", "unlock_wake")
            ctrl_fail_swipe = self._make_ctrl(tmp, lambda a, **_k: _ok("List of devices attached\nSER-A\tdevice\n") if a[-1] == "devices" else (_ok("MODEL-A\n") if "ro.product.model" in a else (_ok("Physical size: 1080x2340\n") if "wm" in a else (_ok() if ("keyevent" in a and "224" in a) else _ok("swipe err", returncode=1)))))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_fail_swipe.execute_action("android_primary", "unlock_wake")
            with self.assertRaises(home_devices.DeviceError):
                ctrl_fail_all.execute_action("android_primary", "set_volume", value=40)
            vol_step = [0]
            def _later_vol_fail(a, **_k):
                if a[-1] == "devices":
                    return _ok("List of devices attached\nSER-A\tdevice\n")
                if "ro.product.model" in a:
                    return _ok("MODEL-A\n")
                if "keyevent" in a:
                    vol_step[0] += 1
                    return _ok() if vol_step[0] < 16 else _ok("vol err", returncode=1)
                return _ok()
            ctrl_fail_later_vol = self._make_ctrl(tmp, _later_vol_fail)
            with self.assertRaises(home_devices.DeviceError):
                ctrl_fail_later_vol.execute_action("android_primary", "set_volume", value=40)
            with self.assertRaises(home_devices.DeviceError):
                ctrl_fail_all.execute_action("iphone", "close")
            ctrl_ip_pwr = self._make_ctrl(tmp, lambda a, **_k: _ok("connected\n") if "AXMenuItemCmdChar" in " ".join(a) else _ok("err", returncode=1))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_ip_pwr.execute_action("iphone", "power")
            ctrl_ip_open_fail = self._make_ctrl(tmp, lambda a, **_k: _ok("not_running\n") if "AXMenuItemCmdChar" in " ".join(a) else _ok("err", returncode=1))
            with self.assertRaises(home_devices.DeviceError):
                ctrl_ip_open_fail.execute_action("iphone", "power")

            # SIGTERM sent to worker kills entire process group (even a SIGTERM-ignoring grandchild after direct child exits)
            started_file = tmp / "grandchild.started"
            marker_file = tmp / "survived.marker"
            grandchild_py = (
                "import signal, time, pathlib; "
                "signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                f"pathlib.Path({repr(str(started_file))}).write_text('started'); "
                "time.sleep(0.45); "
                f"pathlib.Path({repr(str(marker_file))}).write_text('ran')"
            )
            direct_child_py = (
                "import subprocess, sys; "
                f"p = subprocess.Popen([sys.executable, '-c', {repr(grandchild_py)}]); "
                "p.wait()"
            )
            child_code = "\n".join(
                [
                    "import sys",
                    f"sys.path.insert(0, {repr(str(ROOT / 'worker'))})",
                    "import device_fleet",
                    "with device_fleet.worker_sigterm_guard():",
                    f"    device_fleet._default_run([sys.executable, '-c', {repr(direct_child_py)}], timeout=5.0)",
                ]
            )
            worker_proc = subprocess.Popen(
                [sys.executable, "-c", child_code],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                stdin=subprocess.DEVNULL,
            )
            import time as _t_cancel
            try:
                deadline = _t_cancel.monotonic() + 3.0
                while not started_file.exists() and _t_cancel.monotonic() < deadline:
                    if worker_proc.poll() is not None:
                        err_txt = worker_proc.stderr.read() if worker_proc.stderr else ""
                        self.fail(f"worker exited unexpectedly before grandchild started: rc={worker_proc.returncode}, stderr={err_txt!r}")
                    _t_cancel.sleep(0.02)
                self.assertTrue(started_file.exists(), "grandchild did not start within 3s")
                worker_proc.terminate()
                worker_rc = worker_proc.wait(timeout=3.0)
            finally:
                if worker_proc.poll() is None:
                    worker_proc.kill()
                    worker_proc.wait(timeout=2.0)
                if worker_proc.stdout:
                    worker_proc.stdout.close()
                if worker_proc.stderr:
                    worker_proc.stderr.close()
            self.assertIn(worker_rc, (143, -signal.SIGTERM))
            _t_cancel.sleep(0.55)
            self.assertFalse(marker_file.exists(), "grandchild subprocess survived worker SIGTERM")

            # 6. CLI voice --text-stdin reads multiline input without leaking CLI args
            captured: list[tuple[str, str | None]] = []
            fake_ctrl = mock.Mock()
            fake_ctrl.handle_voice.side_effect = lambda t, active_target=None: (
                captured.append((t, active_target)) or {"ok": True, "matched": True, "speech": "ok"}
            )
            with mock.patch("home_devices.HomeDevicesController", return_value=fake_ctrl), mock.patch(
                "sys.stdin", io.StringIO("输入：line1\nline2")
            ), mock.patch("builtins.print"):
                rc = home_devices.main(["voice", "--text-stdin", "--active-target", "android_primary"])
            self.assertEqual(rc, 0)
            self.assertEqual(captured, [("输入：line1\nline2", "android_primary")])

    @unittest.skipUnless(
        sys.platform == "darwin" and Path(device_fleet.OSASCRIPT_BIN).exists(),
        "macOS osascript NSPasteboard test only runs on macOS",
    )
    def test_real_jxa_unique_pasteboard_invariants(self):
        # 7. Real JXA unique-pasteboard verification exercising production JXA scripts end-to-end (zero touch on host generalPasteboard)
        scripts_json = json.dumps(
            {
                "snap": device_fleet._JXA_PB_SNAPSHOT,
                "set": device_fleet._JXA_PB_SET,
                "paste": device_fleet._JXA_MAC_OWNED_PASTE,
                "restore": device_fleet._JXA_PB_RESTORE,
                "remote": device_fleet._JXA_MAC_REMOTE_PASTE,
            }
        )
        jxa_probe = f"""
        (() => {{
          ObjC.import("AppKit"); ObjC.import("Foundation");
          const SCRIPTS = {scripts_json};
          const uniqPb = $.NSPasteboard.pasteboardWithUniqueName;
          if (!uniqPb || uniqPb.isNil()) {{
            return JSON.stringify({{sandboxUnavailable: true}});
          }}
          let keystrokes = 0;
          const runProd = (scriptSrc, stdinObj, writeMode, customPb, onKeystroke) => {{
            const tgtPb = customPb || uniqPb;
            const stdinStr = stdinObj === undefined ? "" : JSON.stringify(stdinObj);
            let writeCalls = 0;
            globalThis.__pbProxy = writeMode ? new Proxy(tgtPb, {{
              get(target, prop) {{
                if (prop === "writeObjects") {{
                  return (...args) => {{
                    writeCalls += 1;
                    if (writeMode === "false") return false;
                    if (writeMode === "throw") throw new Error("bridge_boom");
                    if (writeMode === "throw_once" && writeCalls === 1) throw new Error("bridge_boom_once");
                    return target.writeObjects(...args);
                  }};
                }}
                return target[prop];
              }}
            }}) : tgtPb;
            globalThis.__stdinData = $(stdinStr).dataUsingEncoding($.NSUTF8StringEncoding);
            globalThis.__sysEvents = {{
              keystroke: () => {{
                keystrokes += 1;
                if (onKeystroke) onKeystroke();
              }}
            }};
            const patched = scriptSrc
              .replaceAll("$.NSPasteboard.generalPasteboard", "__pbProxy")
              .replaceAll("$.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile", "__stdinData")
              .replaceAll('Application("System Events")', "__sysEvents");
            return eval(patched);
          }};
          const seedTwoItems = () => {{
            const i0 = $.NSPasteboardItem.alloc.init;
            i0.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("aXRlbTBcbg==", 0), "public.utf8-plain-text");
            i0.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("cG5nMA==", 0), "public.png");
            const i1 = $.NSPasteboardItem.alloc.init;
            i1.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("aXRlbTE=", 0), "public.utf8-plain-text");
            i1.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("e1xcrtf1fQ==", 0), "public.rtf");
            const seedArr = $.NSMutableArray.alloc.init;
            seedArr.addObject(i0);
            seedArr.addObject(i1);
            uniqPb.clearContents;
            uniqPb.writeObjects(seedArr);
          }};
          // 7a. Two-item, multi-UTI full round trip
          seedTwoItems();
          const snap1 = JSON.parse(runProd(SCRIPTS.snap));
          const set1 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: snap1.changeCount, textB64: "bmV3dHh0", markerToken: "tok1"}}));
          const paste1 = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: set1.changeCount, markerToken: "tok1"}}));
          const rest1 = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: set1.changeCount, beforeChangeCount: snap1.changeCount, markerToken: "tok1", items: snap1.items}}));
          const afterSnap1 = JSON.parse(runProd(SCRIPTS.snap));
          const markerLeft1 = uniqPb.stringForType("com.viberemote.ephemeral-paste");

          // 7b. Independent marker mismatch vs count mismatch
          seedTwoItems();
          const snap2 = JSON.parse(runProd(SCRIPTS.snap));
          const set2 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: snap2.changeCount, textB64: "bmV3dHh0", markerToken: "tok2"}}));
          const ksBeforeMismatch = keystrokes;
          const badMarkerPaste = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: set2.changeCount, markerToken: "wrong-tok"}}));
          const badMarkerRest = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: set2.changeCount, beforeChangeCount: snap2.changeCount, markerToken: "wrong-tok", items: snap2.items}}));
          const badCountPaste = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: set2.changeCount + 99, markerToken: "tok2"}}));
          const badCountRest = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: set2.changeCount + 99, beforeChangeCount: snap2.changeCount, markerToken: "tok2", items: snap2.items}}));
          const mismatchKeystrokes = keystrokes - ksBeforeMismatch;

          // 7c. Failed writeObjects (false & thrown exception) after clear -> recoverable vs unrecoverable race
          seedTwoItems();
          const snap3 = JSON.parse(runProd(SCRIPTS.snap));
          const setFail3 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: snap3.changeCount, textB64: "bmV3dHh0", markerToken: "tok3"}}, "throw"));
          const restRec3 = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: null, beforeChangeCount: snap3.changeCount, clearedChangeCount: setFail3.clearedCount, failedAfterClear: true, markerToken: "tok3", items: snap3.items}}));
          const afterSnap3 = JSON.parse(runProd(SCRIPTS.snap));
          const setFail4 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: afterSnap3.changeCount, textB64: "bmV3dHh0", markerToken: "tok4"}}, "false"));
          uniqPb.setStringForType("raced-external", $.NSPasteboardTypeString);
          const restRace4 = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: null, beforeChangeCount: afterSnap3.changeCount, clearedChangeCount: setFail4.clearedCount, failedAfterClear: true, markerToken: "tok4", items: afterSnap3.items}}));
          const racedText = ObjC.unwrap(uniqPb.stringForType("public.utf8-plain-text"));

          // 7d. Incomplete representation fails closed on both snapshot and remote paste (strict 4-key contract)
          const emptyPb = $.NSPasteboard.pasteboardWithUniqueName;
          emptyPb.declareTypesOwner($.NSArray.arrayWithObject("public.utf8-plain-text"), null);
          let snapIncErr = "";
          try {{
            runProd(SCRIPTS.snap, undefined, false, emptyPb);
          }} catch (e) {{
            snapIncErr = String(e && e.message ? e.message : e);
          }}
          const remoteIncRawOut = runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-inc", delayMs: 10}}, false, emptyPb);
          const remoteIncRes = JSON.parse(remoteIncRawOut);

          // 7e. Self-contained _JXA_MAC_REMOTE_PASTE restores 2 items / 4 UTIs, emits strict 4 keys, recovers thrown writeObjects, and handles restore failure
          seedTwoItems();
          const keyBeforeRemote = keystrokes;
          const remoteRawOut = runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-ssh", delayMs: 10}});
          const remoteKeystrokes = keystrokes - keyBeforeRemote;
          const remoteRes = JSON.parse(remoteRawOut);
          const afterRemoteSnap = JSON.parse(runProd(SCRIPTS.snap));
          const markerLeftRemote = uniqPb.stringForType("com.viberemote.ephemeral-paste");

          seedTwoItems();
          const remoteThrowRecRes = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-to", delayMs: 10}}, "throw_once"));
          const afterRemoteThrowRecSnap = JSON.parse(runProd(SCRIPTS.snap));

          seedTwoItems();
          const remoteThrowBothRes = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-tb", delayMs: 10}}, "throw"));

          seedTwoItems();
          const remoteRaceRes = JSON.parse(
            runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-race", delayMs: 10}}, false, uniqPb, () => {{
              uniqPb.clearContents;
              uniqPb.setStringForType("external-ssh-race", $.NSPasteboardTypeString);
            }})
          );
          const remoteRaceText = ObjC.unwrap(uniqPb.stringForType("public.utf8-plain-text"));

          return JSON.stringify({{
            snap1Count: snap1.items.length,
            snap1Items: snap1.items,
            set1, paste1, rest1,
            afterSnap1Items: afterSnap1.items,
            markerLeft1Nil: (!markerLeft1 || markerLeft1.isNil()),
            badMarkerPaste, badMarkerRest, badCountPaste, badCountRest,
            mismatchKeystrokes,
            setFail3, restRec3, afterSnap3Items: afterSnap3.items,
            restRace4, racedText,
            snapIncErr, remoteIncRes,
            remoteRawOut, remoteRes,
            remoteKeystrokes,
            afterRemoteItems: afterRemoteSnap.items,
            markerLeftRemoteNil: (!markerLeftRemote || markerLeftRemote.isNil()),
            remoteThrowRecRes,
            afterRemoteThrowRecItems: afterRemoteThrowRecSnap.items,
            remoteThrowBothRes,
            remoteRaceRes, remoteRaceText,
          }});
        }})()
        """
        proc_jxa = subprocess.run(
            [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", jxa_probe],
            capture_output=True,
            text=True,
            timeout=8.0,
            stdin=subprocess.DEVNULL,
        )
        self.assertEqual(proc_jxa.returncode, 0, proc_jxa.stderr)
        jxa_res = json.loads(proc_jxa.stdout)
        if jxa_res.get("sandboxUnavailable"):
            self.skipTest("NSPasteboard.pasteboardWithUniqueName unavailable in restricted macOS sandbox")
        expected_two_items = [
            {"public.utf8-plain-text": "aXRlbTBcbg==", "public.png": "cG5nMA=="},
            {"public.utf8-plain-text": "aXRlbTE=", "public.rtf": "e1xcrtf1fQ=="},
        ]
        self.assertEqual(jxa_res["snap1Count"], 2)
        for idx, exp_item in enumerate(expected_two_items):
            for uti, val in exp_item.items():
                self.assertEqual(jxa_res["snap1Items"][idx][uti], val)
        self.assertEqual(jxa_res["paste1"], {"pasted": True})
        self.assertEqual(jxa_res["rest1"], {"restored": True})
        self.assertEqual(jxa_res["afterSnap1Items"], jxa_res["snap1Items"])
        self.assertTrue(jxa_res["markerLeft1Nil"])
        self.assertEqual(jxa_res["badMarkerPaste"], {"pasted": False, "reason": "ownership_changed"})
        self.assertEqual(jxa_res["badMarkerRest"], {"restored": False, "reason": "ownership_changed"})
        self.assertEqual(jxa_res["badCountPaste"], {"pasted": False, "reason": "ownership_changed"})
        self.assertEqual(jxa_res["badCountRest"], {"restored": False, "reason": "ownership_changed"})
        self.assertEqual(jxa_res["mismatchKeystrokes"], 0)
        self.assertEqual(jxa_res["setFail3"]["reason"], "write_failed_after_clear")
        self.assertEqual(jxa_res["restRec3"], {"restored": True})
        self.assertEqual(jxa_res["afterSnap3Items"], jxa_res["snap1Items"])
        self.assertEqual(jxa_res["restRace4"], {"restored": False, "reason": "write_failed_unrecoverable"})
        self.assertEqual(jxa_res["racedText"], "raced-external")
        self.assertIn("incomplete_representation:public.utf8-plain-text", jxa_res["snapIncErr"])
        for r_key in ("remoteIncRes", "remoteRes", "remoteThrowRecRes", "remoteThrowBothRes", "remoteRaceRes"):
            self.assertEqual(set(jxa_res[r_key].keys()), {"pasted", "restored", "reason", "restoreReason"}, r_key)
        self.assertEqual(jxa_res["remoteIncRes"], {"pasted": False, "restored": True, "reason": "incomplete_representation", "restoreReason": None})
        self.assertEqual(jxa_res["remoteRes"], {"pasted": True, "restored": True, "reason": None, "restoreReason": None})
        self.assertEqual(jxa_res["remoteKeystrokes"], 1)
        self.assertEqual(jxa_res["afterRemoteItems"], jxa_res["snap1Items"])
        self.assertTrue(jxa_res["markerLeftRemoteNil"])
        self.assertNotIn("aXRlbTBcbg==", jxa_res["remoteRawOut"])
        self.assertNotIn("cG5nMA==", jxa_res["remoteRawOut"])
        self.assertEqual(
            jxa_res["remoteThrowRecRes"],
            {"pasted": False, "restored": True, "reason": "write_failed_after_clear", "restoreReason": None},
        )
        self.assertEqual(jxa_res["afterRemoteThrowRecItems"], jxa_res["snap1Items"])
        self.assertEqual(
            jxa_res["remoteThrowBothRes"],
            {"pasted": False, "restored": False, "reason": "write_failed_after_clear", "restoreReason": "pb_restore_failed"},
        )
        self.assertEqual(
            jxa_res["remoteRaceRes"],
            {"pasted": True, "restored": False, "reason": None, "restoreReason": "ownership_changed"},
        )
        self.assertEqual(jxa_res["remoteRaceText"], "external-ssh-race")

    @unittest.skipUnless(
        sys.platform == "darwin" and Path(device_fleet.OSASCRIPT_BIN).exists(),
        "macOS osascript JXA test only runs on macOS",
    )
    def test_jxa_production_scripts_in_memory_objc(self):
        # Executes all 5 production JXA scripts with real NSPasteboardItem/NSData/NSArray objects without pboard Mach IPC.
        scripts_json = json.dumps(
            {
                "snap": device_fleet._JXA_PB_SNAPSHOT,
                "set": device_fleet._JXA_PB_SET,
                "paste": device_fleet._JXA_MAC_OWNED_PASTE,
                "restore": device_fleet._JXA_PB_RESTORE,
                "remote": device_fleet._JXA_MAC_REMOTE_PASTE,
            }
        )
        jxa_mem_probe = f"""
        (() => {{
          ObjC.import("AppKit"); ObjC.import("Foundation");
          const SCRIPTS = {scripts_json};
          let memCount = 0;
          let memItems = $.NSMutableArray.alloc.init;
          let keystrokes = 0;
          const makeMemPb = (writeMode, onKeystroke) => {{
            let writeCalls = 0;
            return {{
              get changeCount() {{ return String(memCount); }},
              get pasteboardItems() {{ return memItems; }},
              get clearContents() {{
                memCount += 1;
                memItems = $.NSMutableArray.alloc.init;
                return memCount;
              }},
              writeObjects: (arr) => {{
                writeCalls += 1;
                if (writeMode === "false") return false;
                if (writeMode === "throw") throw new Error("bridge_boom");
                if (writeMode === "throw_once" && writeCalls === 1) throw new Error("bridge_boom_once");
                memCount += 1;
                const nextArr = $.NSMutableArray.alloc.init;
                for (let i = 0; i < Number(arr.count); i++) nextArr.addObject(arr.objectAtIndex(i));
                memItems = nextArr;
                return true;
              }},
              stringForType: (uti) => {{
                if (Number(memItems.count) === 0) return null;
                return memItems.objectAtIndex(0).stringForType(uti);
              }},
              setStringForType: (s, uti) => {{
                memCount += 1;
                const it = $.NSPasteboardItem.alloc.init;
                it.setStringForType(s, uti);
                const nextArr = $.NSMutableArray.alloc.init;
                nextArr.addObject(it);
                memItems = nextArr;
                return true;
              }},
            }};
          }};
          const runProd = (scriptSrc, stdinObj, writeMode, customPb, onKeystroke) => {{
            const stdinStr = stdinObj === undefined ? "" : JSON.stringify(stdinObj);
            globalThis.__pbProxy = customPb || makeMemPb(writeMode, onKeystroke);
            globalThis.__stdinData = $(stdinStr).dataUsingEncoding($.NSUTF8StringEncoding);
            globalThis.__sysEvents = {{
              keystroke: () => {{
                keystrokes += 1;
                if (onKeystroke) onKeystroke();
              }}
            }};
            const patched = scriptSrc
              .replaceAll("$.NSPasteboard.generalPasteboard", "__pbProxy")
              .replaceAll("$.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile", "__stdinData")
              .replaceAll('Application("System Events")', "__sysEvents");
            return eval(patched);
          }};
          const seedTwoItems = () => {{
            const i0 = $.NSPasteboardItem.alloc.init;
            i0.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("aXRlbTBcbg==", 0), "public.utf8-plain-text");
            i0.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("cG5nMA==", 0), "public.png");
            const i1 = $.NSPasteboardItem.alloc.init;
            i1.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("aXRlbTE=", 0), "public.utf8-plain-text");
            i1.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions("e1xcrtf1fQ==", 0), "public.rtf");
            const arr = $.NSMutableArray.alloc.init;
            arr.addObject(i0);
            arr.addObject(i1);
            makeMemPb().clearContents;
            makeMemPb().writeObjects(arr);
          }};
          seedTwoItems();
          const snap1 = JSON.parse(runProd(SCRIPTS.snap));
          const set1 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: snap1.changeCount, textB64: "bmV3dHh0", markerToken: "tok1"}}));
          const paste1 = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: set1.changeCount, markerToken: "tok1"}}));
          const rest1 = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: set1.changeCount, beforeChangeCount: snap1.changeCount, markerToken: "tok1", items: snap1.items}}));
          const afterSnap1 = JSON.parse(runProd(SCRIPTS.snap));
          const markerLeft1 = makeMemPb().stringForType("com.viberemote.ephemeral-paste");

          seedTwoItems();
          const snap2 = JSON.parse(runProd(SCRIPTS.snap));
          const set2 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: snap2.changeCount, textB64: "bmV3dHh0", markerToken: "tok2"}}));
          const ks0 = keystrokes;
          const badMarkerPaste = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: set2.changeCount, markerToken: "wrong-tok"}}));
          const badMarkerRest = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: set2.changeCount, beforeChangeCount: snap2.changeCount, markerToken: "wrong-tok", items: snap2.items}}));
          const badCountPaste = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: set2.changeCount + 99, markerToken: "tok2"}}));
          const badCountRest = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: set2.changeCount + 99, beforeChangeCount: snap2.changeCount, markerToken: "tok2", items: snap2.items}}));
          const mismatchKeystrokes = keystrokes - ks0;

          seedTwoItems();
          const snap3 = JSON.parse(runProd(SCRIPTS.snap));
          const setFail3 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: snap3.changeCount, textB64: "bmV3dHh0", markerToken: "tok3"}}, "throw"));
          const restRec3 = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: null, beforeChangeCount: snap3.changeCount, clearedChangeCount: setFail3.clearedCount, failedAfterClear: true, markerToken: "tok3", items: snap3.items}}));
          const afterSnap3 = JSON.parse(runProd(SCRIPTS.snap));
          const setFail4 = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: afterSnap3.changeCount, textB64: "bmV3dHh0", markerToken: "tok4"}}, "false"));
          makeMemPb().setStringForType("raced-external", "public.utf8-plain-text");
          const restRace4 = JSON.parse(runProd(SCRIPTS.restore, {{expectedChangeCount: null, beforeChangeCount: afterSnap3.changeCount, clearedChangeCount: setFail4.clearedCount, failedAfterClear: true, markerToken: "tok4", items: afterSnap3.items}}));

          const incArr = {{
            count: 1,
            objectAtIndex: () => ({{
              types: {{ count: 1, objectAtIndex: () => $("public.utf8-plain-text") }},
              dataForType: () => null,
            }}),
          }};
          const incPb = {{ get changeCount() {{ return "7"; }}, get pasteboardItems() {{ return incArr; }} }};
          let snapIncErr = "";
          try {{ runProd(SCRIPTS.snap, undefined, false, incPb); }}
          catch (e) {{ snapIncErr = String(e && e.message ? e.message : e); }}
          const remoteIncRes = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-inc", delayMs: 10}}, false, incPb));

          seedTwoItems();
          const remoteRawOut = runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-ssh", delayMs: 10}});
          const remoteRes = JSON.parse(remoteRawOut);
          const afterRemoteSnap = JSON.parse(runProd(SCRIPTS.snap));
          seedTwoItems();
          const remoteThrowRecRes = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-to", delayMs: 10}}, "throw_once"));
          const afterRemoteThrowRecSnap = JSON.parse(runProd(SCRIPTS.snap));
          seedTwoItems();
          const remoteThrowBothRes = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-tb", delayMs: 10}}, "throw"));
          seedTwoItems();
          const remoteRaceRes = JSON.parse(
            runProd(SCRIPTS.remote, {{textB64: "c3NoLXR4dA==", markerToken: "tok-race", delayMs: 10}}, false, null, () => {{
              makeMemPb().setStringForType("external-ssh-race", "public.utf8-plain-text");
            }})
          );

          return JSON.stringify({{
            snap1Items: snap1.items,
            paste1, rest1,
            afterSnap1Items: afterSnap1.items,
            markerLeft1Nil: (!markerLeft1 || markerLeft1.isNil()),
            badMarkerPaste, badMarkerRest, badCountPaste, badCountRest, mismatchKeystrokes,
            setFail3, restRec3, afterSnap3Items: afterSnap3.items, restRace4,
            snapIncErr, remoteIncRes,
            remoteRawOut, remoteRes, afterRemoteItems: afterRemoteSnap.items,
            remoteThrowRecRes, afterRemoteThrowRecItems: afterRemoteThrowRecSnap.items,
            remoteThrowBothRes, remoteRaceRes,
          }});
        }})()
        """
        proc = subprocess.run(
            [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", jxa_mem_probe],
            capture_output=True,
            text=True,
            timeout=8.0,
            stdin=subprocess.DEVNULL,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        res = json.loads(proc.stdout)
        self.assertEqual(len(res["snap1Items"]), 2)
        self.assertEqual(res["afterSnap1Items"], res["snap1Items"])
        self.assertTrue(res["markerLeft1Nil"])
        self.assertEqual(res["badMarkerPaste"], {"pasted": False, "reason": "ownership_changed"})
        self.assertEqual(res["badMarkerRest"], {"restored": False, "reason": "ownership_changed"})
        self.assertEqual(res["badCountPaste"], {"pasted": False, "reason": "ownership_changed"})
        self.assertEqual(res["badCountRest"], {"restored": False, "reason": "ownership_changed"})
        self.assertEqual(res["mismatchKeystrokes"], 0)
        self.assertEqual(res["setFail3"]["reason"], "write_failed_after_clear")
        self.assertEqual(res["restRec3"], {"restored": True})
        self.assertEqual(res["afterSnap3Items"], res["snap1Items"])
        self.assertEqual(res["restRace4"], {"restored": False, "reason": "write_failed_unrecoverable"})
        self.assertIn("incomplete_representation:public.utf8-plain-text", res["snapIncErr"])
        for r_key in ("remoteIncRes", "remoteRes", "remoteThrowRecRes", "remoteThrowBothRes", "remoteRaceRes"):
            self.assertEqual(set(res[r_key].keys()), {"pasted", "restored", "reason", "restoreReason"}, r_key)
        self.assertEqual(res["remoteIncRes"], {"pasted": False, "restored": True, "reason": "incomplete_representation", "restoreReason": None})
        self.assertEqual(res["remoteRes"], {"pasted": True, "restored": True, "reason": None, "restoreReason": None})
        self.assertEqual(res["afterRemoteItems"], res["snap1Items"])
        self.assertNotIn("aXRlbTBcbg==", res["remoteRawOut"])
        self.assertEqual(res["remoteThrowRecRes"], {"pasted": False, "restored": True, "reason": "write_failed_after_clear", "restoreReason": None})
        self.assertEqual(res["afterRemoteThrowRecItems"], res["snap1Items"])
        self.assertEqual(res["remoteThrowBothRes"], {"pasted": False, "restored": False, "reason": "write_failed_after_clear", "restoreReason": "pb_restore_failed"})
        self.assertEqual(res["remoteRaceRes"], {"pasted": True, "restored": False, "reason": None, "restoreReason": "ownership_changed"})

    def test_sigterm_spawn_and_restore_concurrency_invariants(self):
        import os as _os
        import signal
        import threading as _threading
        from unittest import mock

        class _FakeProc:
            def __init__(self, pid: int, stdout_bytes: bytes = b"{}", on_comm=None):
                self.pid = pid
                self._stdout = stdout_bytes
                self._on_comm = on_comm
                self.returncode: int | None = None
                self.comm_called = False

            def poll(self):
                return self.returncode

            def terminate(self):
                if self.returncode is None:
                    self.returncode = -signal.SIGTERM

            def kill(self):
                if self.returncode is None:
                    self.returncode = -signal.SIGKILL

            def wait(self, timeout=None):
                if self.returncode is None:
                    self.returncode = 0
                return self.returncode

            def communicate(self, input=None, timeout=None):
                self.comm_called = True
                if self._on_comm is not None:
                    self._on_comm(self)
                if self.returncode is None:
                    self.returncode = 0
                return (self._stdout, b"")

        # Case 1: Main-thread SIGTERM right after Popen registration / before communicate still kills + unregisters proc
        killed_pids: list[int] = []
        created_procs: list[_FakeProc] = []

        def _fake_kill(proc, grace=0.15, *, reap=True):
            killed_pids.append(proc.pid)
            proc.returncode = -signal.SIGTERM

        # 1a: SIGTERM delivered inside communicate (after registration, before child exits)
        with mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            def _comm_sig(_p):
                _os.kill(_os.getpid(), signal.SIGTERM)

            def _spawn_1a(*args, **kwargs):
                p = _FakeProc(pid=424201, on_comm=_comm_sig)
                created_procs.append(p)
                return p

            with self.assertRaises(SystemExit) as cm1a:
                with device_fleet.worker_sigterm_guard():
                    with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_spawn_1a):
                        device_fleet._default_run(["fake-cmd"], timeout=1.0)
            self.assertEqual(cm1a.exception.code, 143)
            self.assertIn(424201, killed_pids)
            self.assertEqual(len(device_fleet._ACTIVE_CHILD_PROCS), 0)
            self.assertFalse(device_fleet._SHUTTING_DOWN)
            self.assertFalse(device_fleet._DEFERRED_SIGTERM)

        # 1b: SIGTERM delivered immediately after Popen inside _IN_CHILD_SPAWN (deferred until registration completes)
        killed_pids.clear()
        with mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            def _spawn_sig(*args, **kwargs):
                self.assertTrue(device_fleet._IN_CHILD_SPAWN)
                _os.kill(_os.getpid(), signal.SIGTERM)
                return _FakeProc(pid=424202)

            with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_spawn_sig):
                with self.assertRaises(SystemExit) as cm1b:
                    with device_fleet.worker_sigterm_guard():
                        device_fleet._default_run(["fake-cmd"], timeout=1.0)
                self.assertEqual(cm1b.exception.code, 143)
        self.assertEqual(killed_pids, [424202])
        self.assertEqual(len(device_fleet._ACTIVE_CHILD_PROCS), 0)
        self.assertFalse(device_fleet._IN_CHILD_SPAWN)
        self.assertFalse(device_fleet._DEFERRED_SIGTERM)
        self.assertFalse(device_fleet._SHUTTING_DOWN)

        # Case 2: Background thread spawning via Popen while main thread shuts down aborts before communicate & reaps proc
        killed_pids.clear()
        in_popen = _threading.Event()
        allow_return = _threading.Event()
        bg_errors: list[BaseException] = []
        bg_procs: list[_FakeProc] = []

        def _bg_popen(*args, **kwargs):
            in_popen.set()
            allow_return.wait(timeout=2.0)
            p = _FakeProc(pid=424203)
            bg_procs.append(p)
            return p

        def _bg_worker():
            try:
                device_fleet._default_run(["fake-bg"], timeout=1.0)
            except BaseException as exc:
                bg_errors.append(exc)

        with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_bg_popen), \
             mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            with device_fleet.worker_sigterm_guard():
                t = _threading.Thread(target=_bg_worker, daemon=True)
                t.start()
                self.assertTrue(in_popen.wait(timeout=2.0))
                try:
                    _os.kill(_os.getpid(), signal.SIGTERM)
                except SystemExit as main_exit:
                    self.assertEqual(main_exit.code, 143)
                self.assertTrue(device_fleet._SHUTTING_DOWN)
                allow_return.set()
                t.join(timeout=2.0)
                self.assertFalse(t.is_alive())
        self.assertEqual(len(bg_errors), 1)
        self.assertIsInstance(bg_errors[0], SystemExit)
        self.assertEqual(bg_errors[0].code, 143)
        self.assertEqual(len(bg_procs), 1)
        self.assertFalse(bg_procs[0].comm_called)
        self.assertEqual(killed_pids, [424203])
        self.assertEqual(len(device_fleet._ACTIVE_CHILD_PROCS), 0)
        self.assertFalse(device_fleet._SHUTTING_DOWN)

        # Case 3: Deferred SIGTERM during _JXA_PB_SET followed by Popen OSError STILL executes _JXA_PB_RESTORE
        call_stages: list[str] = []
        restore_deferred_state: list[tuple[int, bool]] = []

        def _clipboard_popen(argv, *args, **kwargs):
            script = argv[-1] if argv else ""
            if script == device_fleet._JXA_PB_SNAPSHOT:
                call_stages.append("snap")
                snap_json = json.dumps({"changeCount": 10, "items": [{"types": [{"uti": "public.utf8-plain-text", "dataB64": "b2xk"}]}]}).encode("utf-8")
                return _FakeProc(pid=424210, stdout_bytes=snap_json)
            if script == device_fleet._JXA_PB_SET:
                call_stages.append("set")
                self.assertTrue(device_fleet._IN_CHILD_SPAWN)
                _os.kill(_os.getpid(), signal.SIGTERM)
                raise OSError("simulated Popen spawn failure after SIGTERM")
            if script == device_fleet._JXA_PB_RESTORE:
                call_stages.append("restore")
                restore_deferred_state.append((device_fleet._IN_CLIPBOARD_RESTORE, device_fleet._DEFERRED_SIGTERM))
                return _FakeProc(pid=424211, stdout_bytes=b'{"restored": true}')
            raise AssertionError(f"unexpected script call: {argv!r}")

        with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_clipboard_popen), \
             mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            with self.assertRaises(SystemExit) as cm3:
                with device_fleet.worker_sigterm_guard():
                    with device_fleet._temporary_clipboard(device_fleet._default_run, b"new-text", lambda _d: None, 0.0):
                        pass
            self.assertEqual(cm3.exception.code, 143)
        self.assertEqual(call_stages, ["snap", "set", "restore"])
        self.assertEqual(restore_deferred_state, [(1, False)])
        self.assertEqual(device_fleet._IN_CLIPBOARD_RESTORE, 0)
        self.assertFalse(device_fleet._DEFERRED_SIGTERM)
        self.assertFalse(device_fleet._SHUTTING_DOWN)
        self.assertEqual(len(device_fleet._ACTIVE_CHILD_PROCS), 0)

        def _make_in_memory_ctrl(run_fn):
            cfg = home_devices._deep_merge(
                home_devices.DEFAULT_CONFIG,
                {
                    "phones": {
                        "primary_phone": {
                            "name": "Primary Android",
                            "backend": "android_adb",
                            "serial": "SER-A",
                            "wifi_hosts": ["192.0.2.10:5555"],
                            "model": "MODEL-A",
                            "screen_size": [1080, 2340],
                            "nav_mode": "swipe",
                            "aliases": ["主力手机"],
                        },
                        "iphone": {
                            "name": "iPhone",
                            "backend": "iphone_mirroring",
                            "app_name": "iPhone Mirroring",
                            "bundle_id": "com.apple.ScreenContinuity",
                            "aliases": ["iphone", "苹果手机"],
                        },
                    },
                    "computers": {},
                    "mijia": {"auth_path": "/nonexistent/mijia-auth.json"},
                },
            )
            with mock.patch.object(home_devices.HomeDevicesController, "_load_or_init_config", return_value=cfg), \
                 mock.patch.object(home_devices.HomeDevicesController, "_load_state", return_value={"displays": {}, "ac": {}, "tv": {}, "phone_nav_mode": {}}):
                return home_devices.HomeDevicesController(
                    config_path=Path("/nonexistent/devices.json"),
                    state_path=Path("/nonexistent/device-state.json"),
                    run=run_fn,
                    port_open=lambda _h, _p, _t: False,
                    sleep=lambda _s: None,
                    captures_dir=Path("/nonexistent/captures"),
                )

        # Case 4: Unregistered ThreadPoolExecutor worker started before SIGTERM aborts even after guard exits
        killed_pids.clear()
        orphan_started = _threading.Event()
        orphan_allow_return = _threading.Event()
        orphan_errors: list[BaseException] = []
        orphan_procs: list[_FakeProc] = []
        orphan_threads: list[_threading.Thread] = []

        def _orphan_popen(*args, **kwargs):
            if orphan_threads and _threading.current_thread() is orphan_threads[0]:
                orphan_started.set()
                orphan_allow_return.wait(timeout=2.0)
                p = _FakeProc(pid=424230)
                orphan_procs.append(p)
                return p
            return _FakeProc(pid=424231)

        orig_tpe = home_devices.concurrent.futures.ThreadPoolExecutor
        test_case = self

        class _RacingPool(orig_tpe):
            def submit(self, fn, *args, **kwargs):
                if len(args) >= 2 and getattr(args[1], "__name__", "") == "_probe_phone" and not orphan_threads:
                    def _orphan_runner():
                        try:
                            fn(*args, **kwargs)
                        except BaseException as exc:
                            orphan_errors.append(exc)

                    t = _threading.Thread(target=_orphan_runner, daemon=True)
                    orphan_threads.append(t)
                    t.start()  # Not registered in pool._threads, simulating t.start() before _threads.add(t)
                    test_case.assertTrue(orphan_started.wait(timeout=2.0))
                    _os.kill(_os.getpid(), signal.SIGTERM)
                return super().submit(fn, *args, **kwargs)

        ctrl4 = _make_in_memory_ctrl(device_fleet._default_run)
        with mock.patch.object(home_devices.concurrent.futures, "ThreadPoolExecutor", _RacingPool), \
             mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_orphan_popen), \
             mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            with self.assertRaises(SystemExit) as cm4:
                with device_fleet.worker_sigterm_guard():
                    ctrl4.status()
            self.assertEqual(cm4.exception.code, 143)
            # Guard has now exited and restored module-level _SHUTTING_DOWN=False.
            self.assertFalse(device_fleet._SHUTTING_DOWN)
            orphan_allow_return.set()
            orphan_threads[0].join(timeout=2.0)
            self.assertFalse(orphan_threads[0].is_alive())
        self.assertEqual(len(orphan_errors), 1)
        self.assertIsInstance(orphan_errors[0], SystemExit)
        self.assertEqual(orphan_errors[0].code, 143)
        self.assertEqual(len(orphan_procs), 1)
        self.assertFalse(orphan_procs[0].comm_called)
        self.assertIn(424230, killed_pids)
        self.assertEqual(len(device_fleet._ACTIVE_CHILD_PROCS), 0)

        # Case 5: Popen OSError after deferred SIGTERM exits 143 instead of continuing compound voice chain
        spawn_attempts: list[int] = []

        def _failing_spawn_with_sig(*args, **kwargs):
            spawn_attempts.append(1)
            self.assertTrue(device_fleet._IN_CHILD_SPAWN)
            _os.kill(_os.getpid(), signal.SIGTERM)
            raise OSError("simulated Popen spawn failure after deferred SIGTERM")

        ctrl5 = _make_in_memory_ctrl(device_fleet._default_run)
        with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_failing_spawn_with_sig), \
             mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            with self.assertRaises(SystemExit) as cm5:
                with device_fleet.worker_sigterm_guard():
                    ctrl5.handle_voice("解锁主力手机，切换到苹果手机")
            self.assertEqual(cm5.exception.code, 143)
        self.assertEqual(len(spawn_attempts), 1)
        self.assertFalse(device_fleet._DEFERRED_SIGTERM)
        self.assertFalse(device_fleet._SHUTTING_DOWN)
        self.assertEqual(len(device_fleet._ACTIVE_CHILD_PROCS), 0)

        # Case 6: SIGTERM arriving at outer finally entry ("if attempted_write:" before _IN_CLIPBOARD_RESTORE += 1) still runs restore
        import linecache as _linecache

        for raise_in_body in (False, True):
            stages6: list[str] = []
            fired6: list[str] = []

            def _pb_popen_case6(argv, *args, **kwargs):
                script = argv[-1] if argv else ""
                if script == device_fleet._JXA_PB_SNAPSHOT:
                    stages6.append("snapshot")
                    snap_json = json.dumps({"changeCount": 10, "items": []}).encode("utf-8")
                    return _FakeProc(pid=424240, stdout_bytes=snap_json)
                if script == device_fleet._JXA_PB_SET:
                    stages6.append("set")
                    return _FakeProc(pid=424241, stdout_bytes=json.dumps({"wrote": True, "changeCount": 11}).encode("utf-8"))
                if script == device_fleet._JXA_PB_RESTORE:
                    stages6.append("restore")
                    return _FakeProc(pid=424242, stdout_bytes=b'{"restored": true}')
                raise AssertionError(f"unexpected script: {argv!r}")

            prev_trace = sys.gettrace()

            def _trace_finally_entry(frame, event, _arg):
                if event == "call":
                    if frame.f_code.co_name == "_temporary_clipboard":
                        frame.f_trace_lines = True
                    return _trace_finally_entry
                if event == "line" and frame.f_code.co_name == "_temporary_clipboard":
                    src = _linecache.getline(frame.f_code.co_filename, frame.f_lineno).strip()
                    if src == "if attempted_write:" and not fired6:
                        fired6.append(src)
                        sys.settrace(prev_trace)
                        _os.kill(_os.getpid(), signal.SIGTERM)
                        return None
                return _trace_finally_entry

            with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_pb_popen_case6), \
                 mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
                with self.assertRaises(SystemExit) as cm6:
                    with device_fleet.worker_sigterm_guard():
                        sys.settrace(_trace_finally_entry)
                        try:
                            with device_fleet._temporary_clipboard(device_fleet._default_run, b"temp", lambda _d: None, 0.0):
                                if raise_in_body:
                                    raise RuntimeError("body error before finally")
                        finally:
                            sys.settrace(prev_trace)
                self.assertEqual(cm6.exception.code, 143)
            self.assertEqual(fired6, ["if attempted_write:"])
            self.assertEqual(stages6, ["snapshot", "set", "restore"])
            self.assertEqual(device_fleet._IN_CLIPBOARD_RESTORE, 0)
            self.assertFalse(device_fleet._DEFERRED_SIGTERM)
            self.assertFalse(device_fleet._SHUTTING_DOWN)
            self.assertEqual(len(device_fleet._ACTIVE_CHILD_PROCS), 0)

        # Case 7: SIGTERM during setter recovery bookkeeping preserves complete restore payload and blocks yield on normal success
        for target_src in ("cleared_change_count = raw_cleared", "failed_after_clear = True"):
            stages7: list[str] = []
            fired7: list[str] = []
            restore_inputs7: list[dict] = []

            def _pb_popen_case7_fail(argv, *args, **kwargs):
                script = argv[-1] if argv else ""
                if script == device_fleet._JXA_PB_SNAPSHOT:
                    stages7.append("snapshot")
                    return _FakeProc(pid=424250, stdout_bytes=json.dumps({"changeCount": 10, "items": []}).encode("utf-8"))
                if script == device_fleet._JXA_PB_SET:
                    stages7.append("set")
                    reply = {"wrote": False, "reason": "write_failed_after_clear", "clearedCount": 11}
                    return _FakeProc(pid=424251, stdout_bytes=json.dumps(reply).encode("utf-8"))
                if script == device_fleet._JXA_PB_RESTORE:
                    stages7.append("restore")

                    class _RestoreFakeProc(_FakeProc):
                        def communicate(self, input=None, timeout=None):
                            restore_inputs7.append(json.loads(input.decode("utf-8")))
                            return super().communicate(input=input, timeout=timeout)

                    return _RestoreFakeProc(pid=424252, stdout_bytes=b'{"restored": true}')
                raise AssertionError(f"unexpected script: {argv!r}")

            prev_trace7 = sys.gettrace()

            def _trace_bookkeeping(frame, event, _arg):
                if event == "call":
                    if frame.f_code.co_name == "_temporary_clipboard":
                        frame.f_trace_lines = True
                    return _trace_bookkeeping
                if event == "line" and frame.f_code.co_name == "_temporary_clipboard":
                    src = _linecache.getline(frame.f_code.co_filename, frame.f_lineno).strip()
                    if src == target_src and not fired7:
                        fired7.append(src)
                        sys.settrace(prev_trace7)
                        _os.kill(_os.getpid(), signal.SIGTERM)
                        return None
                return _trace_bookkeeping

            with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_pb_popen_case7_fail), \
                 mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
                with self.assertRaises(SystemExit) as cm7:
                    with device_fleet.worker_sigterm_guard():
                        sys.settrace(_trace_bookkeeping)
                        try:
                            with device_fleet._temporary_clipboard(device_fleet._default_run, b"temp", lambda _d: None, 0.0):
                                self.fail("yield body must not run after write_failed_after_clear")
                        finally:
                            sys.settrace(prev_trace7)
                self.assertEqual(cm7.exception.code, 143)
            self.assertEqual(fired7, [target_src])
            self.assertEqual(stages7, ["snapshot", "set", "restore"])
            self.assertEqual(len(restore_inputs7), 1)
            self.assertTrue(restore_inputs7[0]["failedAfterClear"])
            self.assertEqual(restore_inputs7[0]["clearedChangeCount"], 11)
            self.assertFalse(restore_inputs7[0]["writeAmbiguous"])
            self.assertEqual(device_fleet._IN_CLIPBOARD_RESTORE, 0)
            self.assertFalse(device_fleet._DEFERRED_SIGTERM)
            self.assertFalse(device_fleet._SHUTTING_DOWN)

        # Normal success: SIGTERM at expected_change_count = cc aborts before entering yield and restores with expectedChangeCount=11
        stages7_ok: list[str] = []
        fired7_ok: list[str] = []
        restore_inputs7_ok: list[dict] = []
        body_entered = False

        class _RestoreOkProc(_FakeProc):
            def communicate(self, input=None, timeout=None):
                restore_inputs7_ok.append(json.loads(input.decode("utf-8")))
                return super().communicate(input=input, timeout=timeout)

        def _pb_popen_case7_ok(argv, *args, **kwargs):
            script = argv[-1] if argv else ""
            if script == device_fleet._JXA_PB_SNAPSHOT:
                stages7_ok.append("snapshot")
                return _FakeProc(pid=424260, stdout_bytes=json.dumps({"changeCount": 10, "items": []}).encode("utf-8"))
            if script == device_fleet._JXA_PB_SET:
                stages7_ok.append("set")
                return _FakeProc(pid=424261, stdout_bytes=json.dumps({"wrote": True, "changeCount": 11}).encode("utf-8"))
            if script == device_fleet._JXA_PB_RESTORE:
                stages7_ok.append("restore")
                return _RestoreOkProc(pid=424262, stdout_bytes=b'{"restored": true}')
            raise AssertionError(f"unexpected script: {argv!r}")

        prev_trace7_ok = sys.gettrace()

        def _trace_normal_setter(frame, event, _arg):
            if event == "call":
                if frame.f_code.co_name == "_temporary_clipboard":
                    frame.f_trace_lines = True
                return _trace_normal_setter
            if event == "line" and frame.f_code.co_name == "_temporary_clipboard":
                src = _linecache.getline(frame.f_code.co_filename, frame.f_lineno).strip()
                if src == "expected_change_count = cc" and not fired7_ok:
                    fired7_ok.append(src)
                    sys.settrace(prev_trace7_ok)
                    _os.kill(_os.getpid(), signal.SIGTERM)
                    return None
            return _trace_normal_setter

        with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_pb_popen_case7_ok), \
             mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            with self.assertRaises(SystemExit) as cm7_ok:
                with device_fleet.worker_sigterm_guard():
                    sys.settrace(_trace_normal_setter)
                    try:
                        with device_fleet._temporary_clipboard(device_fleet._default_run, b"temp", lambda _d: None, 0.0):
                            body_entered = True
                    finally:
                        sys.settrace(prev_trace7_ok)
            self.assertEqual(cm7_ok.exception.code, 143)
        self.assertFalse(body_entered)
        self.assertEqual(fired7_ok, ["expected_change_count = cc"])
        self.assertEqual(stages7_ok, ["snapshot", "set", "restore"])
        self.assertEqual(len(restore_inputs7_ok), 1)
        self.assertEqual(restore_inputs7_ok[0]["expectedChangeCount"], 11)
        self.assertFalse(restore_inputs7_ok[0]["writeAmbiguous"])
        self.assertEqual(device_fleet._IN_CLIPBOARD_RESTORE, 0)
        self.assertFalse(device_fleet._DEFERRED_SIGTERM)
        self.assertFalse(device_fleet._SHUTTING_DOWN)

        # Ownership changed: SIGTERM right after completed setter result skips restore and exits 143 cleanly
        stages7_own: list[str] = []
        fired7_own: list[str] = []

        def _pb_popen_case7_own(argv, *args, **kwargs):
            script = argv[-1] if argv else ""
            if script == device_fleet._JXA_PB_SNAPSHOT:
                stages7_own.append("snapshot")
                return _FakeProc(pid=424270, stdout_bytes=json.dumps({"changeCount": 10, "items": [{"types": [{"uti": "public.utf8-plain-text", "dataB64": "b2xk"}]}]}).encode("utf-8"))
            if script == device_fleet._JXA_PB_SET:
                stages7_own.append("set")
                return _FakeProc(pid=424271, stdout_bytes=json.dumps({"wrote": False, "reason": "ownership_changed"}).encode("utf-8"))
            if script == device_fleet._JXA_PB_RESTORE:
                stages7_own.append("restore")
                return _FakeProc(pid=424272, stdout_bytes=b'{"restored": true}')
            raise AssertionError(f"unexpected script: {argv!r}")

        prev_trace7_own = sys.gettrace()

        def _trace_own_setter(frame, event, _arg):
            if event == "call":
                if frame.f_code.co_name == "_temporary_clipboard":
                    frame.f_trace_lines = True
                return _trace_own_setter
            if event == "line" and frame.f_code.co_name == "_temporary_clipboard":
                src = _linecache.getline(frame.f_code.co_filename, frame.f_lineno).strip()
                if src == "if set_proc.returncode != 0:" and not fired7_own:
                    fired7_own.append(src)
                    sys.settrace(prev_trace7_own)
                    _os.kill(_os.getpid(), signal.SIGTERM)
                    return None
            return _trace_own_setter

        with mock.patch.object(device_fleet.subprocess, "Popen", side_effect=_pb_popen_case7_own), \
             mock.patch.object(device_fleet, "_kill_proc_tree", side_effect=_fake_kill):
            with self.assertRaises(SystemExit) as cm7_own:
                with device_fleet.worker_sigterm_guard():
                    sys.settrace(_trace_own_setter)
                    try:
                        with device_fleet._temporary_clipboard(device_fleet._default_run, b"temp", lambda _d: None, 0.0):
                            self.fail("yield body must not run after ownership_changed")
                    finally:
                        sys.settrace(prev_trace7_own)
            self.assertEqual(cm7_own.exception.code, 143)
        self.assertEqual(fired7_own, ["if set_proc.returncode != 0:"])
        self.assertEqual(stages7_own, ["snapshot", "set"])
        self.assertEqual(device_fleet._IN_CLIPBOARD_RESTORE, 0)
        self.assertFalse(device_fleet._DEFERRED_SIGTERM)
        self.assertFalse(device_fleet._SHUTTING_DOWN)

    def test_applescript_compilation_and_sysfs_battery_fallback(self):
        # 1. Older Android devices lacking dumpsys battery service fall back to sysfs capacity/status (strict bounds)
        def _sysfs_battery_run(argv: list[str], **_k):
            cmd = " ".join(argv)
            if "dumpsys battery" in cmd:
                return _ok("Can't find service: battery\n")
            if "/sys/class/power_supply/Battery" in cmd:
                return _ok("CAP=84\r\nSTAT=Charging\r\n")
            if cmd.endswith("devices"):
                return _ok("List of devices attached\nSER-B\tdevice\n")
            if "ro.product.model" in cmd:
                return _ok("MODEL-B\n")
            if "dumpsys power" in cmd:
                return _ok("  mWakefulness=Awake\n")
            return _ok()

        backend = device_fleet.AndroidPhoneBackend(run=_sysfs_battery_run)
        info = backend._battery_info("SER-B")
        self.assertEqual(info, {"level": 84, "charging": True})
        st = backend.status("android_secondary", {"name": "Phone B", "serial": "SER-B", "model": "MODEL-B"})
        self.assertEqual(st, {"online": True, "transport": "usb", "name": "Phone B", "battery": 84, "awake": True})

        for rc, sysfs_out, expected in (
            (0, "CAP=100\nSTAT=Full\n", {"level": 100, "charging": True}),
            (0, "CAP=65\nSTAT=Discharging\n", {"level": 65, "charging": False}),
            (0, "CAP=101\nSTAT=Discharging\n", {"level": None, "charging": False}),
            (0, "CAP=84invalid\nSTAT=Discharging\n", {"level": None, "charging": False}),
            (0, "CAP=84\nSTAT=Charging invalid\n", {"level": 84, "charging": False}),
            (1, "CAP=84\nSTAT=Charging\n", {"level": None, "charging": False}),
        ):
            def _case_run(argv: list[str], _rc=rc, _out=sysfs_out, **_k):
                if argv[-2:] == ["dumpsys", "battery"]:
                    return _ok("Can't find service: battery\n")
                return _ok(_out, returncode=_rc)

            self.assertEqual(device_fleet.AndroidPhoneBackend(run=_case_run)._battery_info("SER-B"), expected, sysfs_out)

        # 2. All System Events IPhoneMirrorBackend AppleScript templates compile cleanly without LaunchServices lookup
        if sys.platform == "darwin" and Path(device_fleet.OSASCRIPT_BIN).exists():
            captured: dict[str, str] = {}

            def _capture_osa(argv: list[str], **_k):
                if argv and argv[0] == device_fleet.OSASCRIPT_BIN and "-e" in argv and "-l" not in argv:
                    captured[f"s{len(captured)}"] = argv[argv.index("-e") + 1]
                return _ok(f"{device_fleet.IPHONE_MIRROR_BUNDLE_ID}\n")

            ip = device_fleet.IPhoneMirrorBackend(run=_capture_osa, sleep=lambda _d: None)
            cfg = {"name": "iPhone"}
            ip.status("iphone", cfg)
            ip._verify_frontmost_mirror()
            ip._guarded_keystroke('keystroke "1" using {command down}', menu_char="1")
            ip._guarded_keystroke('keystroke "v" using {command down}', menu_char="v", ownership=(10, "a" * 32))
            ip._guarded_keystroke("key code 36")
            ip._guarded_keystroke("key code 36", ownership=(10, "a" * 32))
            self.assertEqual(len(captured), 6)
            for tag, script in captured.items():
                wrapped = f"script _verify_compile\n{script}\nend script"
                proc = subprocess.run(
                    [device_fleet.OSASCRIPT_BIN, "-l", "AppleScript", "-e", wrapped],
                    capture_output=True,
                    text=True,
                    timeout=4.0,
                    stdin=subprocess.DEVNULL,
                )
                self.assertEqual(proc.returncode, 0, f"{tag} AppleScript syntax error: {proc.stderr}\n{script}")

    def test_mac_app_input_text_focus_paste_and_guards(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            calls: list[list[str]] = []
            paste_payloads: list[dict] = []
            front_app = "Notes"
            front_bid = "com.apple.Notes"
            front_pid = 1001

            def _app_run(argv: list[str], **kwargs):
                calls.append(list(argv))
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_OWNED_PASTE]:
                    payload = json.loads((kwargs.get("input_data") or b"{}").decode("utf-8"))
                    paste_payloads.append(payload)
                    expected = [x.lower() for x in (payload.get("expectedAppNames") or [])]
                    if (expected and front_app.lower() not in expected) or (payload.get("expectedPid") and payload["expectedPid"] != front_pid):
                        return _ok(json.dumps({"pasted": False, "reason": "focus_changed"}))
                    if payload.get("submitReturn"):
                        return _ok(json.dumps({"pasted": True, "submitted": True}))
                    return _ok(json.dumps({"pasted": True}))
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_PREPARE_INPUT]:
                    payload = json.loads((kwargs.get("input_data") or b"{}").decode("utf-8"))
                    prepare_payloads.append(payload)
                    is_term = (payload.get("appName") == "Orca") or bool(payload.get("allowTerminalGroup"))
                    return _ok(json.dumps({
                        "ok": True,
                        "surface": "terminal" if is_term else "text",
                        "focus": {"role": "AXTextField", "subrole": "", "id": "f1", "desc": "Terminal input" if is_term else "", "title": "", "placeholder": "", "pos": "10,20", "size": "200,30", "isTerminal": is_term, "hasWin": True, "winTitle": front_app, "winSubrole": "AXStandardWindow", "winId": "", "winPos": "0,0", "winSize": "1200,800"},
                    }))
                pb = _pb_jxa_reply(argv)
                if pb is not None:
                    return pb
                if argv == [device_fleet.OSASCRIPT_BIN, "-e", device_fleet._AS_MAC_PROBE_FRONTMOST]:
                    return _ok(f"{front_app}\t{front_bid}\t{front_pid}\n")
                return _ok("ok\n")

            prepare_payloads: list[dict] = []
            ctrl = self._make_ctrl(tmp, _app_run)
            res_notes = ctrl.execute_action("local_mac", "app_input_text", app="Notes", text="明天上午开会", field="new")
            # Notes is recognised by its canonical name / bundle id, so the localized "备忘录" gets the same checks.
            self.assertTrue(prepare_payloads[-1]["isNotes"])
            self.assertTrue(res_notes["ok"])
            self.assertIn("Notes", res_notes["speech"])
            self.assertTrue(any(c == [device_fleet.OPEN_BIN, "-a", "Notes"] for c in calls))
            self.assertEqual(paste_payloads[-1]["expectedPid"], 1001)
            self.assertEqual(paste_payloads[-1]["expectedBundleID"], "com.apple.Notes")
            self.assertTrue(paste_payloads[-1]["requireEditableFocus"])
            self.assertEqual(paste_payloads[-1]["expectedFocus"]["winTitle"], "Notes")

            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("local_mac", "app_input_text", app="Safari", text="x", field="new")
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("local_mac", "app_input_text", app="Notes", text="x", field="address")

            front_app = "Safari"
            front_bid = "com.apple.Safari"
            front_pid = 2002
            calls.clear()
            res_safari = ctrl.execute_action("local_mac", "app_input_text", app="Safari", text="Claude Code", field="address", submit=True)
            self.assertTrue(res_safari["ok"])
            self.assertTrue(paste_payloads[-1].get("submitReturn"))

            # Fail closed if another app steals focus before paste
            def _stolen_run(argv: list[str], **kwargs):
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_OWNED_PASTE]:
                    return _ok(json.dumps({"pasted": False, "reason": "focus_changed"}))
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_PREPARE_INPUT]:
                    return _ok(json.dumps({"ok": True, "surface": "text", "focus": {"role": "AXTextArea", "subrole": "", "id": "note", "desc": "", "title": "", "placeholder": "", "pos": "10,20", "size": "200,30", "isTerminal": False, "hasWin": True, "winTitle": "Notes", "winSubrole": "AXStandardWindow", "winId": "", "winPos": "0,0", "winSize": "1200,800"}}))
                pb = _pb_jxa_reply(argv)
                if pb is not None:
                    return pb
                if argv == [device_fleet.OSASCRIPT_BIN, "-e", device_fleet._AS_MAC_PROBE_FRONTMOST]:
                    return _ok("Notes\tcom.apple.Notes\t1001\n")
                return _ok("OK\n")

            ctrl_stolen = self._make_ctrl(tmp, _stolen_run)
            with self.assertRaises(home_devices.DeviceError) as cm_stolen:
                ctrl_stolen.execute_action("local_mac", "app_input_text", app="Notes", text="stolen")
            self.assertIn("未能聚焦", cm_stolen.exception.speech)

            # Verify _JXA_MAC_PREPARE_INPUT failure aborts BEFORE paste or Return
            fail_calls: list[list[str]] = []

            def _prep_fail_run(argv: list[str], **kwargs):
                fail_calls.append(list(argv))
                if argv == [device_fleet.OSASCRIPT_BIN, "-e", device_fleet._AS_MAC_PROBE_FRONTMOST]:
                    return _ok("Safari\tcom.apple.Safari\t2002\n")
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_PREPARE_INPUT]:
                    return _ok(json.dumps({"ok": False, "reason": "no_editable_focus"}))
                pb = _pb_jxa_reply(argv)
                if pb is not None:
                    return pb
                return _ok("OK\n")

            ctrl_prep_fail = self._make_ctrl(tmp, _prep_fail_run)
            with self.assertRaises(home_devices.DeviceError) as cm_prep:
                ctrl_prep_fail.execute_action("local_mac", "app_input_text", app="Safari", text="bad", field="address", submit=True)
            self.assertIn("准备输入框失败", cm_prep.exception.speech)
            self.assertFalse(any(device_fleet._JXA_MAC_OWNED_PASTE in c for c in fail_calls))

            # Verify paste_unverified aborts with explicit error rather than claiming success
            def _unverified_paste_run(argv: list[str], **kwargs):
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_OWNED_PASTE]:
                    return _ok(json.dumps({"pasted": True, "submitted": False, "reason": "paste_unverified"}))
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_PREPARE_INPUT]:
                    return _ok(json.dumps({"ok": True, "surface": "text", "focus": {"role": "AXTextField", "subrole": "", "id": "addr", "desc": "", "title": "", "placeholder": "", "pos": "10,20", "size": "200,30", "isTerminal": False, "hasWin": True, "winTitle": "Safari", "winSubrole": "AXStandardWindow", "winId": "", "winPos": "0,0", "winSize": "1200,800"}}))
                pb = _pb_jxa_reply(argv)
                if pb is not None:
                    return pb
                if argv == [device_fleet.OSASCRIPT_BIN, "-e", device_fleet._AS_MAC_PROBE_FRONTMOST]:
                    return _ok("Safari\tcom.apple.Safari\t2002\n")
                return _ok("OK\n")

            ctrl_unv = self._make_ctrl(tmp, _unverified_paste_run)
            with self.assertRaises(home_devices.DeviceError) as cm_unv:
                ctrl_unv.execute_action("local_mac", "app_input_text", app="Safari", text="Claude Code", field="address", submit=True)
            self.assertIn("未确认内容写入", cm_unv.exception.speech)

            # Browser submit with a field other than address/search is refused before anything runs.
            submit_calls: list[list[str]] = []
            ctrl_field = self._make_ctrl(tmp, lambda argv, **kw: submit_calls.append(argv) or _ok("OK\n"))
            for bad_field in ("chat", "body"):
                with self.assertRaises(home_devices.DeviceError) as cm_field:
                    ctrl_field.execute_action("local_mac", "app_input_text", app="Safari", text="hi", field=bad_field, submit=True)
                self.assertIn("不支持直接提交", cm_field.exception.speech)
            self.assertEqual(submit_calls, [])

            # Verify terminal target flattens newlines AND tabs in app_input_text, whereas composer (ChatGPT) preserves newlines
            recorded_pastes: list[str] = []

            def _surface_run(argv: list[str], **kwargs):
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_PB_SET]:
                    payload = json.loads((kwargs.get("input_data") or b"{}").decode("utf-8"))
                    if payload.get("textB64"):
                        recorded_pastes.append(base64.b64decode(payload["textB64"]).decode("utf-8"))
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_OWNED_PASTE]:
                    return _ok(json.dumps({"pasted": True}))
                if argv == [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", device_fleet._JXA_MAC_PREPARE_INPUT]:
                    payload = json.loads((kwargs.get("input_data") or b"{}").decode("utf-8"))
                    is_term = payload.get("appName") == "Orca"
                    return _ok(json.dumps({"ok": True, "surface": "terminal" if is_term else "text", "focus": {"role": "AXTextArea", "subrole": "", "id": "ed", "desc": "Terminal input" if is_term else "", "title": "", "placeholder": "", "pos": "10,20", "size": "200,30", "isTerminal": is_term, "hasWin": True, "winTitle": front_app, "winSubrole": "AXStandardWindow", "winId": "", "winPos": "0,0", "winSize": "1200,800"}}))
                pb = _pb_jxa_reply(argv)
                if pb is not None:
                    return pb
                if argv == [device_fleet.OSASCRIPT_BIN, "-e", device_fleet._AS_MAC_PROBE_FRONTMOST]:
                    return _ok(f"{front_app}\t{front_bid}\t{front_pid}\n")
                return _ok("OK\n")

            front_app = "Orca"
            front_bid = "com.stablyai.orca"
            front_pid = 3003
            ctrl_surface = self._make_ctrl(tmp, _surface_run)
            res_term = ctrl_surface.execute_action("local_mac", "app_input_text", app="Orca", text="line1\tcol2\nline2")
            self.assertTrue(res_term["ok"])
            self.assertEqual(recorded_pastes[-1], "line1 col2 line2")

            front_app = "ChatGPT"
            front_bid = "com.openai.chat"
            front_pid = 4004
            res_chat = ctrl_surface.execute_action("local_mac", "app_input_text", app="ChatGPT", text="para1\npara2")
            self.assertTrue(res_chat["ok"])
            self.assertEqual(recorded_pastes[-1], "para1\npara2")

            # Generic "Electron" fallback process name must not be trusted for VS Code
            self.assertNotIn("Electron", device_fleet.MAC_APP_FALLBACK_NAMES.get("Visual Studio Code", []))

            # Verify _AS_MAC_PROBE_FRONTMOST compiles cleanly as AppleScript
            if sys.platform == "darwin" and Path(device_fleet.OSASCRIPT_BIN).exists():
                wrapped = f"script _verify_probe_frontmost\n{device_fleet._AS_MAC_PROBE_FRONTMOST}\nend script"
                proc = subprocess.run(
                    [device_fleet.OSASCRIPT_BIN, "-l", "AppleScript", "-e", wrapped],
                    capture_output=True, text=True, timeout=4.0, stdin=subprocess.DEVNULL,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_jxa_prepare_and_paste_same_pid_element_and_clipboard_guards(self):
        if sys.platform != "darwin" or not Path(device_fleet.OSASCRIPT_BIN).exists():
            self.skipTest("macOS osascript required")
        scripts_json = json.dumps(
            {
                "set": device_fleet._JXA_PB_SET,
                "prepare": device_fleet._JXA_MAC_PREPARE_INPUT,
                "paste": device_fleet._JXA_MAC_OWNED_PASTE,
                "remote": device_fleet._JXA_MAC_REMOTE_PASTE,
            }
        )
        jxa_harness = f"""
        (() => {{
          ObjC.import("AppKit"); ObjC.import("Foundation");
          const SCRIPTS = {scripts_json};
          const uniqPb = $.NSPasteboard.pasteboardWithUniqueName;
          if (!uniqPb || uniqPb.isNil()) return JSON.stringify({{sandboxUnavailable: true}});

          const makeAttr = (val, isSettable) => ({{
            value: () => val,
            settable: () => !!isSettable,
          }});
          const makeElem = (spec, winObj, ancChain) => ({{
            role: () => spec.role,
            subrole: () => spec.subrole || "",
            description: () => spec.desc || "",
            title: () => spec.title || "",
            position: () => spec.pos || [10, 20],
            size: () => spec.size || [200, 30],
            attributes: {{
              byName: (n) => {{
                if (n === "AXRole") return makeAttr(spec.role, false);
                if (n === "AXSubrole") return makeAttr(spec.subrole || "", false);
                if (n === "AXDescription") return makeAttr(spec.desc || "", false);
                if (n === "AXTitle") return makeAttr(spec.title || "", false);
                if (n === "AXIdentifier") return makeAttr(spec.id || "", false);
                if (n === "AXPlaceholderValue") return makeAttr(spec.placeholder || "", false);
                if (n === "AXPosition") return makeAttr(spec.pos || [10, 20], false);
                if (n === "AXSize") return makeAttr(spec.size || [200, 30], false);
                if (n === "AXEditable") return makeAttr(spec.editable === true, false);
                if (n === "AXEnabled") return makeAttr(spec.enabled !== false, false);
                if (n === "AXValue") return makeAttr(spec.val !== undefined ? spec.val : "v", spec.valSettable === true);
                if (n === "AXSelectedText") return makeAttr("", spec.selSettable === true);
                if (n === "AXWindow") return makeAttr(winObj, false);
                if (n === "AXParent" && ancChain) return makeAttr(ancChain, false);
                return null;
              }}
            }}
          }});
          const makeBox = (spec, parentObj, childrenCount) => ({{
            role: () => spec.role,
            subrole: () => "",
            description: () => spec.desc || "",
            title: () => spec.title || "",
            position: () => spec.pos || [0, 0],
            size: () => spec.size || [1200, 800],
            uiElements: childrenCount ? () => new Array(childrenCount).fill(null) : () => [],
            attributes: {{
              byName: (n) => {{
                if (n === "AXRole") return makeAttr(spec.role, false);
                if (n === "AXIdentifier") return makeAttr(spec.id || "", false);
                if (n === "AXPosition") return makeAttr(spec.pos || [0, 0], false);
                if (n === "AXSize") return makeAttr(spec.size || [1200, 800], false);
                if (n === "AXParent" && parentObj) return makeAttr(parentObj, false);
                return null;
              }}
            }}
          }});
          const makeWin = (wSpec) => ({{
            title: () => wSpec.title || "Main",
            subrole: () => wSpec.subrole || "AXStandardWindow",
            position: () => wSpec.pos || [0, 0],
            size: () => wSpec.size || [1200, 800],
            attributes: {{
              byName: (n) => {{
                if (n === "AXTitle") return makeAttr(wSpec.title || "Main", false);
                if (n === "AXSubrole") return makeAttr(wSpec.subrole || "AXStandardWindow", false);
                if (n === "AXIdentifier") return makeAttr(wSpec.id || "", false);
                if (n === "AXPosition") return makeAttr(wSpec.pos || [0, 0], false);
                if (n === "AXSize") return makeAttr(wSpec.size || [1200, 800], false);
                return null;
              }}
            }}
          }});

          const winA = makeWin({{title: "WinA", pos: [0, 0], size: [1200, 800]}});
          const browserToolbar = makeBox({{role: "AXToolbar", pos: [0, 0], size: [1200, 80]}}, null, 0);
          const webAreaBox = makeBox({{role: "AXWebArea", pos: [0, 80], size: [1200, 720]}}, null, 0);
          const fieldA = makeElem({{role: "AXTextField", id: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", pos: [10, 20], size: [300, 28], editable: true, val: "", valSettable: true, selSettable: true}}, winA, browserToolbar);
          const fieldAApplied = makeElem({{role: "AXTextField", id: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", pos: [10, 20], size: [300, 28], editable: true, val: "hello", valSettable: true, selSettable: true}}, winA, browserToolbar);
          const fieldAManualOld = makeElem({{role: "AXTextField", id: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", pos: [10, 20], size: [300, 28], editable: true, val: "old hello", valSettable: true, selSettable: true}}, winA, browserToolbar);
          const fieldASubstringDrift = makeElem({{role: "AXTextField", id: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", pos: [10, 20], size: [300, 28], editable: true, val: "old hello updated", valSettable: true, selSettable: true}}, winA, browserToolbar);
          const fieldB = makeElem({{role: "AXTextField", id: "search", pos: [500, 20], size: [220, 28], editable: true, valSettable: true, selSettable: true}}, winA);
          const readonlyField = makeElem({{role: "AXTextField", id: "ro", pos: [10, 90], size: [200, 24], editable: false, valSettable: false, selSettable: false}}, winA);
          const commentArea = makeElem({{role: "AXTextArea", id: "comment-input", desc: "Comment", pos: [100, 350], size: [500, 120], editable: true, valSettable: true, selSettable: true}}, winA, webAreaBox);
          const topWebSearch = makeElem({{role: "AXTextField", placeholder: "Search", pos: [10, 95], size: [260, 28], editable: true, valSettable: true, selSettable: true}}, winA, webAreaBox);
          const searchField = makeElem({{role: "AXSearchField", desc: "Search messages", pos: [10, 50], size: [220, 26], editable: true, valSettable: true, selSettable: true}}, winA);
          const groupTitleField = makeElem({{role: "AXTextField", desc: "群名称", pos: [300, 90], size: [200, 24], editable: true, valSettable: true, selSettable: true}}, winA);
          const chatComposer = makeElem({{role: "AXTextArea", id: "chat-input", pos: [260, 620], size: [500, 80], editable: true, valSettable: true, selSettable: true}}, winA);
          const browserTabSearch = makeElem({{role: "AXTextField", id: "tab-search", desc: "Search tabs", pos: [900, 20], size: [180, 28], editable: true, valSettable: true, selSettable: true}}, winA, browserToolbar);
          const unlabeledBioArea = makeElem({{role: "AXTextArea", id: "profile-bio", desc: "About me", pos: [200, 200], size: [400, 100], editable: true, valSettable: true, selSettable: true}}, winA);
          const notesBodyArea = makeElem({{role: "AXTextArea", id: "note-body", desc: "备忘录正文", pos: [200, 200], size: [400, 300], editable: true, valSettable: true, selSettable: true}}, winA);
          const pane1Box = makeBox({{role: "AXGroup", id: "pane-left", pos: [20, 400], size: [440, 260]}}, winA, 1);
          const pane2Box = makeBox({{role: "AXGroup", id: "pane-right", pos: [500, 400], size: [440, 260]}}, winA, 1);
          const paneUnreadableBox = Object.assign({{}}, pane1Box, {{uiElements: () => {{ throw new Error("ax_unreadable"); }}}});
          const sharedOuterGroup = makeBox({{role: "AXGroup", id: "", pos: [0, 350], size: [1000, 350]}}, null, 2);
          const makePaneElem = (spec, paneBox) => ({{
            role: () => spec.role,
            subrole: () => "",
            description: () => spec.desc || "",
            title: () => spec.title || "",
            position: () => spec.pos,
            size: () => spec.size,
            attributes: {{
              byName: (n) => {{
                if (n === "AXRole") return makeAttr(spec.role, false);
                if (n === "AXSubrole") return makeAttr("", false);
                if (n === "AXDescription") return makeAttr(spec.desc || "", false);
                if (n === "AXTitle") return makeAttr(spec.title || "", false);
                if (n === "AXIdentifier") return makeAttr(spec.id || "", false);
                if (n === "AXPlaceholderValue") return makeAttr("", false);
                if (n === "AXPosition") return makeAttr(spec.pos, false);
                if (n === "AXSize") return makeAttr(spec.size, false);
                if (n === "AXEditable") return makeAttr(spec.editable === true, false);
                if (n === "AXEnabled") return makeAttr(true, false);
                if (n === "AXValue") return makeAttr(spec.val !== undefined ? spec.val : "v", spec.valSettable === true);
                if (n === "AXSelectedText") return makeAttr("", spec.selSettable === true);
                if (n === "AXWindow") return makeAttr(winA, false);
                if (n === "AXParent") return makeAttr(paneBox, false);
                return null;
              }}
            }}
          }});
          const orcaPane1Start = makePaneElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [35, 620], size: [9, 18], val: "", valSettable: true, selSettable: true}}, pane1Box);
          const orcaPane1Moved = makePaneElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [75, 620], size: [9, 18], val: "hello", valSettable: true, selSettable: true}}, pane1Box);
          const orcaPane2Moved = makePaneElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [520, 620], size: [9, 18], valSettable: true, selSettable: true}}, pane2Box);
          const sharedPane1Caret = makePaneElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [35, 620], size: [9, 18], valSettable: true, selSettable: true}}, sharedOuterGroup);
          const sharedPane2Caret = makePaneElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [520, 620], size: [9, 18], valSettable: true, selSettable: true}}, sharedOuterGroup);
          const noParentStart = makeElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [35, 620], size: [9, 18], valSettable: true, selSettable: true}}, winA);
          const noParentMoved = makeElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [75, 620], size: [9, 18], valSettable: true, selSettable: true}}, winA);
          const unreadablePaneCaret = makePaneElem({{role: "AXTextField", desc: "Terminal input", title: "Terminal input", pos: [35, 620], size: [9, 18], valSettable: true, selSettable: true}}, paneUnreadableBox);
          const vsTermGroup = makeElem({{role: "AXGroup", id: "xterm-term-1", desc: "Terminal input", title: "Terminal input", pos: [20, 400], size: [900, 260], editable: false}}, winA);
          const notesExistingNonEmpty = makeElem({{role: "AXTextArea", id: "note-body", desc: "备忘录正文", pos: [200, 200], size: [400, 300], editable: true, val: "existing old note", valSettable: true, selSettable: true}}, winA);
          const notesFreshEmpty = makeElem({{role: "AXTextArea", id: "note-body", desc: "备忘录正文", pos: [200, 200], size: [400, 300], editable: true, val: "", valSettable: true, selSettable: true}}, winA);
          const winNewNote = makeWin({{title: "New Note", pos: [20, 20], size: [1200, 800]}});
          const notesFreshEmptyNewWin = makeElem({{role: "AXTextArea", id: "note-body-2", desc: "备忘录正文", pos: [200, 200], size: [400, 300], editable: true, val: "", valSettable: true, selSettable: true}}, winNewNote);
          const researchTitleField = makeElem({{role: "AXTextField", id: "research-title", desc: "Research Title", pos: [200, 90], size: [300, 28], editable: true, valSettable: true, selSettable: true}}, winA);
          const plainGroup = makeElem({{role: "AXGroup", desc: "Sidebar", pos: [0, 40], size: [200, 700], editable: false}}, winA);
          const spotlightField = makeElem({{role: "AXTextField", id: "SPOTLIGHT_TEXT_FIELD", pos: [300, 120], size: [400, 32], editable: true, valSettable: true, selSettable: true}}, winA);

          let activeProc = {{
            name: "Safari",
            bundleIdentifier: "com.apple.Safari",
            unixId: 2002,
            elem: fieldA,
            win: winA,
            wins: [winA],
          }};
          let events = [];
          let onNextPaste = null;
          let onNextKeystrokeN = null;

          const spotlightProc = {{
            name: () => "Spotlight",
            bundleIdentifier: () => "com.apple.Spotlight",
            unixId: () => 9009,
            windows: () => [winA],
            attributes: {{
              byName: (n) => {{
                if (n === "AXFocusedUIElement") return makeAttr(spotlightField, false);
                if (n === "AXFocusedWindow") return makeAttr(winA, false);
                return null;
              }}
            }}
          }};
          const runProd = (scriptSrc, stdinObj) => {{
            globalThis.__pbProxy = uniqPb;
            globalThis.__stdinData = $(JSON.stringify(stdinObj)).dataUsingEncoding($.NSUTF8StringEncoding);
            const mkProc = () => ({{
              name: () => activeProc.name,
              bundleIdentifier: () => activeProc.bundleIdentifier,
              unixId: () => activeProc.unixId,
              windows: () => activeProc.wins || [activeProc.win],
              attributes: {{
                byName: (n) => {{
                  if (n === "AXFocusedUIElement") return makeAttr(activeProc.elem, false);
                  if (n === "AXFocusedWindow") return makeAttr(activeProc.win, false);
                  return null;
                }}
              }}
            }});
            globalThis.__sysEvents = {{
              processes: {{
                whose: (q) => () => (q && q.name === "Spotlight" ? [spotlightProc] : [mkProc()]),
              }},
              keystroke: (ch) => {{
                events.push("ks:" + ch);
                if (onNextPaste && ch === "v") {{
                  const cb = onNextPaste; onNextPaste = null; cb();
                }}
                if (onNextKeystrokeN && ch === "n") {{
                  const cbN = onNextKeystrokeN; onNextKeystrokeN = null; cbN();
                }}
              }},
              keyCode: (code) => {{ events.push("kc:" + code); }},
            }};
            const patched = scriptSrc
              .replaceAll("$.NSPasteboard.generalPasteboard", "__pbProxy")
              .replaceAll("$.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile", "__stdinData")
              .replaceAll('Application("System Events")', "__sysEvents");
            return eval(patched);
          }};

          const seedClipboard = (tok) => {{
            const s = JSON.parse(runProd(SCRIPTS.set, {{beforeChangeCount: Number(uniqPb.changeCount), textB64: "aGVsbG8=", markerToken: tok}}));
            return s.changeCount;
          }};

          // 1. Same-PID switch between Prepare (fieldA) and Paste (fieldB) -> focus_changed, 0 keystrokes
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: fieldA, win: winA}};
          const prepA = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Safari", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", allowTerminalGroup: false}}));
          const cc1 = seedClipboard("tok-switch1");
          activeProc.elem = fieldB;
          events = [];
          const switchBeforePaste = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc1, markerToken: "tok-switch1", expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepA.focus, requireEditableFocus: true, submitReturn: true}}));
          const switchBeforePasteEvents = events.slice();

          // 2. Same-PID switch between Cmd+V (fieldA) and submitReturn (fieldB) -> pasted: true, submitted: false, 0 keyCode(36)
          activeProc.elem = fieldA;
          const cc2 = seedClipboard("tok-switch2");
          events = [];
          onNextPaste = () => {{ activeProc.elem = fieldB; }};
          const switchBeforeReturn = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc2, markerToken: "tok-switch2", expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepA.focus, requireEditableFocus: true, submitReturn: true}}));
          const switchBeforeReturnEvents = events.slice();

          // 3. Read-only AXTextField rejected by both Prepare and Paste
          activeProc.elem = readonlyField;
          const prepReadonly = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Safari", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", allowTerminalGroup: false}}));
          const cc3 = seedClipboard("tok-ro");
          const pasteReadonly = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc3, markerToken: "tok-ro", expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", requireEditableFocus: true}}));

          // 4. VS Code integrated terminal AXGroup ("Terminal input") passes Prepare & Paste, refuses opaque submitReturn without readable AXValue, while plain AXGroup fails
          activeProc = {{name: "Code", bundleIdentifier: "com.microsoft.VSCode", unixId: 5005, elem: vsTermGroup, win: winA}};
          const prepVsTerm = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Visual Studio Code", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Code"], expectedPid: 5005, expectedBundleID: "com.microsoft.VSCode", allowTerminalGroup: false}}));
          const cc4 = seedClipboard("tok-vsterm");
          events = [];
          const pasteVsTerm = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc4, expectedText: "hello", markerToken: "tok-vsterm", expectedAppNames: ["Code"], expectedPid: 5005, expectedBundleID: "com.microsoft.VSCode", expectedFocus: prepVsTerm.focus, requireEditableFocus: true, submitReturn: true}}));
          const pasteVsTermEvents = events.slice();
          activeProc.elem = plainGroup;
          const prepPlainGroup = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Visual Studio Code", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Code"], expectedPid: 5005, expectedBundleID: "com.microsoft.VSCode", allowTerminalGroup: false}}));

          // 4b. field="new" rejects existing non-empty doc OR unchanged already-empty doc if Cmd+N fails, accepts real newly created doc; non-browser search rejects "research-title" & accepts AXSearchField
          activeProc = {{name: "Notes", bundleIdentifier: "com.apple.Notes", unixId: 1001, elem: notesExistingNonEmpty, win: winA, wins: [winA]}};
          const prepNewNotCreated = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "new", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));
          activeProc = {{name: "Notes", bundleIdentifier: "com.apple.Notes", unixId: 1001, elem: notesFreshEmpty, win: winA, wins: [winA]}};
          const prepNewEmptyUnchanged = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "new", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));
          const prepNonBrowserSearchFail = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "search", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));
          activeProc.elem = researchTitleField;
          const prepNonBrowserTitleSubstring = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "search", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));
          const prepNonBrowserAddressFail = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "address", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));
          activeProc = {{name: "Notes", bundleIdentifier: "com.apple.Notes", unixId: 1001, elem: notesFreshEmpty, win: winA, wins: [winA]}};
          onNextKeystrokeN = () => {{ activeProc.elem = notesFreshEmptyNewWin; activeProc.win = winNewNote; activeProc.wins = [winA, winNewNote]; }};
          const prepNewOk = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "new", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));
          activeProc = {{name: "Notes", bundleIdentifier: "com.apple.Notes", unixId: 1001, elem: searchField, win: winA, wins: [winA]}};
          const prepNonBrowserSearchOk = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "search", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));

          // 4c. Local & remote paste with submitReturn=true abort Return if AXValue is unchanged OR substring-drifted ("old hello" -> "old hello updated"), and send Return on exact match
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: fieldA, win: winA, wins: [winA]}};
          const cc4c = seedClipboard("tok-unv-local");
          events = [];
          const localPasteUnchanged = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc4c, expectedText: "hello", markerToken: "tok-unv-local", expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepA.focus, requireEditableFocus: true, submitReturn: true, isFullReplace: true}}));
          const localPasteUnchangedEvents = events.slice();
          events = [];
          const remotePasteUnchanged = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "aGVsbG8=", markerToken: "tok-unv-ssh", delayMs: 10, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepA.focus, requireEditableFocus: true, submitReturn: true, isFullReplace: true}}));
          const remotePasteUnchangedEvents = events.slice();

          const prepOldHello = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Safari", fieldHint: "address", isBrowser: true, isSubmit: true, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", allowTerminalGroup: false}}));
          activeProc.elem = fieldAManualOld;
          const prepOldFocus = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Safari", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", allowTerminalGroup: false}}));
          const cc4Sub = seedClipboard("tok-sub-local");
          events = [];
          onNextPaste = () => {{ activeProc.elem = fieldASubstringDrift; }};
          const localPasteSubstringReject = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc4Sub, expectedText: "hello", markerToken: "tok-sub-local", expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepOldFocus.focus, requireEditableFocus: true, submitReturn: true}}));
          const localPasteSubstringEvents = events.slice();
          activeProc.elem = fieldAManualOld;
          events = [];
          onNextPaste = () => {{ activeProc.elem = fieldASubstringDrift; }};
          const remotePasteSubstringReject = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "aGVsbG8=", markerToken: "tok-sub-ssh", delayMs: 10, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepOldFocus.focus, requireEditableFocus: true, submitReturn: true}}));
          const remotePasteSubstringEvents = events.slice();

          activeProc.elem = fieldA;
          const cc4d = seedClipboard("tok-ok-local");
          events = [];
          onNextPaste = () => {{ activeProc.elem = fieldAApplied; }};
          const localPasteApplied = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc4d, expectedText: "hello", markerToken: "tok-ok-local", expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepA.focus, requireEditableFocus: true, submitReturn: true, isFullReplace: true}}));
          const localPasteAppliedEvents = events.slice();

          // 5. Clipboard replaced DURING checkTargetFocus() -> ownership_changed BEFORE Cmd+V in both local AND remote paste!
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: fieldA, win: winA}};
          const raceWin = Object.assign({{}}, winA, {{
            attributes: {{
              byName: (n) => {{
                if (n === "AXTitle") {{
                  uniqPb.clearContents;
                  uniqPb.setStringForType("foreign-stolen", $.NSPasteboardTypeString);
                }}
                return winA.attributes.byName(n);
              }}
            }}
          }});
          const raceField = Object.assign({{}}, fieldA, {{
            attributes: {{
              byName: (n) => (n === "AXWindow" ? makeAttr(raceWin, false) : fieldA.attributes.byName(n))
            }}
          }});
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: raceField, win: raceWin}};
          const cc5 = seedClipboard("tok-race-local");
          events = [];
          const localFocusRace = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc5, markerToken: "tok-race-local", expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepA.focus, requireEditableFocus: true, submitReturn: true}}));
          const localFocusRaceEvents = events.slice();

          events = [];
          const remoteFocusRace = JSON.parse(runProd(SCRIPTS.remote, {{textB64: "aGVsbG8=", markerToken: "tok-race-ssh", delayMs: 10, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", expectedFocus: prepA.focus, requireEditableFocus: true, submitReturn: true}}));
          const remoteFocusRaceEvents = events.slice();

          // 6. Browser address & search Cmd+L reject AXWebArea inputs (comment + top in-page Search); chat rejects group title and accepts AXTextArea
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: commentArea, win: winA}};
          const prepBrowserComment = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Safari", fieldHint: "search", isBrowser: true, isSubmit: true, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", allowTerminalGroup: false}}));
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: topWebSearch, win: winA}};
          const prepBrowserTopWeb = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Safari", fieldHint: "address", isBrowser: true, isSubmit: true, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", allowTerminalGroup: false}}));
          activeProc = {{name: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", unixId: 6006, elem: searchField, win: winA}};
          const prepChatSearch = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "WeChat", fieldHint: "chat", isBrowser: false, isSubmit: false, expectedAppNames: ["WeChat"], expectedPid: 6006, expectedBundleID: "com.tencent.xinWeChat", allowTerminalGroup: false}}));
          activeProc = {{name: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", unixId: 6006, elem: groupTitleField, win: winA}};
          const prepChatTitle = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "WeChat", fieldHint: "chat", isBrowser: false, isSubmit: false, expectedAppNames: ["WeChat"], expectedPid: 6006, expectedBundleID: "com.tencent.xinWeChat", allowTerminalGroup: false}}));
          activeProc = {{name: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", unixId: 6006, elem: chatComposer, win: winA}};
          const prepChatOk = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "WeChat", fieldHint: "chat", isBrowser: false, isSubmit: false, expectedAppNames: ["WeChat"], expectedPid: 6006, expectedBundleID: "com.tencent.xinWeChat", allowTerminalGroup: false}}));
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: browserTabSearch, win: winA}};
          const prepBrowserTabSearch = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Safari", fieldHint: "address", isBrowser: true, isSubmit: true, expectedAppNames: ["Safari"], expectedPid: 2002, expectedBundleID: "com.apple.Safari", allowTerminalGroup: false}}));
          activeProc = {{name: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", unixId: 6006, elem: unlabeledBioArea, win: winA}};
          const prepChatBio = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "WeChat", fieldHint: "chat", isBrowser: false, isSubmit: false, expectedAppNames: ["WeChat"], expectedPid: 6006, expectedBundleID: "com.tencent.xinWeChat", allowTerminalGroup: false}}));
          activeProc = {{name: "Notes", bundleIdentifier: "com.apple.Notes", unixId: 1001, elem: unlabeledBioArea, win: winA}};
          const prepBodyBio = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "body", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));
          activeProc = {{name: "Notes", bundleIdentifier: "com.apple.Notes", unixId: 1001, elem: notesBodyArea, win: winA}};
          const prepBodyOk = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Notes", fieldHint: "body", isBrowser: false, isSubmit: false, expectedAppNames: ["Notes"], expectedPid: 1001, expectedBundleID: "com.apple.Notes", allowTerminalGroup: false}}));

          // 7. Spotlight rejected when Safari is frontmost even though Spotlight AX element exists
          activeProc = {{name: "Safari", bundleIdentifier: "com.apple.Safari", unixId: 2002, elem: fieldA, win: winA}};
          const prepSpotlightBg = JSON.parse(runProd(SCRIPTS.prepare, {{isSpotlight: true}}));
          const cc6 = seedClipboard("tok-sp-bg");
          events = [];
          const pasteSpotlightBg = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc6, markerToken: "tok-sp-bg", expectedAppNames: ["Spotlight"], requireSpotlightFocus: true, requireEditableFocus: true, submitReturn: true}}));
          const pasteSpotlightBgEvents = events.slice();

          // 8. Terminal split-pane binding: identifiable pane submits same-pane move, while shared outer ancestor & moved no-parent abort Return; stationary no-parent succeeds
          activeProc = {{name: "Orca", bundleIdentifier: "com.stablyai.orca", unixId: 3003, elem: orcaPane1Start, win: winA}};
          const prepOrca1 = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Orca", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", allowTerminalGroup: false}}));
          const cc7 = seedClipboard("tok-orca-same");
          events = [];
          onNextPaste = () => {{ activeProc.elem = orcaPane1Moved; }};
          const orcaSamePaneSubmit = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc7, expectedText: "hello", markerToken: "tok-orca-same", expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", expectedFocus: prepOrca1.focus, requireEditableFocus: true, submitReturn: true}}));
          const orcaSamePaneEvents = events.slice();

          activeProc.elem = orcaPane1Start;
          const cc8 = seedClipboard("tok-orca-split");
          events = [];
          onNextPaste = () => {{ activeProc.elem = orcaPane2Moved; }};
          const orcaSplitSwitch = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc8, markerToken: "tok-orca-split", expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", expectedFocus: prepOrca1.focus, requireEditableFocus: true, submitReturn: true}}));
          const orcaSplitSwitchEvents = events.slice();

          activeProc.elem = sharedPane1Caret;
          const prepShared = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Orca", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", allowTerminalGroup: false}}));
          const cc9 = seedClipboard("tok-orca-shared");
          events = [];
          onNextPaste = () => {{ activeProc.elem = sharedPane2Caret; }};
          const orcaSharedAncestorSwitch = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc9, markerToken: "tok-orca-shared", expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", expectedFocus: prepShared.focus, requireEditableFocus: true, submitReturn: true}}));
          const orcaSharedAncestorEvents = events.slice();

          activeProc.elem = noParentStart;
          const prepNoParent = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Orca", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", allowTerminalGroup: false}}));
          const cc10 = seedClipboard("tok-np-stay");
          events = [];
          const orcaNoParentStationary = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc10, markerToken: "tok-np-stay", expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", expectedFocus: prepNoParent.focus, requireEditableFocus: true, submitReturn: true}}));
          activeProc.elem = noParentStart;
          const cc12 = seedClipboard("tok-np-move");
          events = [];
          onNextPaste = () => {{ activeProc.elem = noParentMoved; }};
          const orcaNoParentMoved = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc12, markerToken: "tok-np-move", expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", expectedFocus: prepNoParent.focus, requireEditableFocus: true, submitReturn: true}}));

          activeProc.elem = unreadablePaneCaret;
          const prepUnreadable = JSON.parse(runProd(SCRIPTS.prepare, {{appName: "Orca", fieldHint: "", isBrowser: false, isSubmit: false, expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", allowTerminalGroup: false}}));
          const cc13 = seedClipboard("tok-unreadable");
          events = [];
          const orcaUnreadablePaneSubmit = JSON.parse(runProd(SCRIPTS.paste, {{expectedChangeCount: cc13, markerToken: "tok-unreadable", expectedAppNames: ["Orca"], expectedPid: 3003, expectedBundleID: "com.stablyai.orca", expectedFocus: prepUnreadable.focus, requireEditableFocus: true, submitReturn: true}}));
          const orcaUnreadablePaneEvents = events.slice();

          return JSON.stringify({{
            prepAOk: prepA.ok,
            switchBeforePaste,
            switchBeforePasteEvents,
            switchBeforeReturn,
            switchBeforeReturnEvents,
            prepReadonly,
            pasteReadonly,
            prepVsTerm,
            pasteVsTerm,
            pasteVsTermEvents,
            prepPlainGroup,
            prepNewNotCreated,
            prepNewEmptyUnchanged,
            prepNonBrowserSearchFail,
            prepNonBrowserTitleSubstring,
            prepNonBrowserAddressFail,
            prepNewOk: prepNewOk.ok,
            prepNonBrowserSearchOk: prepNonBrowserSearchOk.ok,
            localPasteUnchanged,
            localPasteUnchangedEvents,
            remotePasteUnchanged,
            remotePasteUnchangedEvents,
            localPasteSubstringReject,
            localPasteSubstringEvents,
            remotePasteSubstringReject,
            remotePasteSubstringEvents,
            localPasteApplied,
            localPasteAppliedEvents,
            localFocusRace,
            localFocusRaceEvents,
            remoteFocusRace,
            remoteFocusRaceEvents,
            prepBrowserComment,
            prepBrowserTopWeb,
            prepChatSearch,
            prepChatTitle,
            prepChatOk: prepChatOk.ok,
            prepBrowserTabSearch,
            prepChatBio,
            prepBodyBio,
            prepBodyOk: prepBodyOk.ok,
            prepSpotlightBg,
            pasteSpotlightBg,
            pasteSpotlightBgEvents,
            orcaSamePaneSubmit,
            orcaSamePaneEvents,
            orcaSplitSwitch,
            orcaSplitSwitchEvents,
            orcaSharedAncestorSwitch,
            orcaSharedAncestorEvents,
            orcaNoParentStationary,
            orcaNoParentMoved,
            orcaUnreadablePaneIdentifiable: prepUnreadable.focus ? prepUnreadable.focus.paneIdentifiable : null,
            orcaUnreadablePaneSubmit,
            orcaUnreadablePaneEvents,
          }});
        }})()
        """
        proc = subprocess.run(
            [device_fleet.OSASCRIPT_BIN, "-l", "JavaScript", "-e", jxa_harness],
            capture_output=True, text=True, timeout=10.0, stdin=subprocess.DEVNULL,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        res = json.loads(proc.stdout)
        if res.get("sandboxUnavailable"):
            self.skipTest("NSPasteboard.pasteboardWithUniqueName unavailable in restricted macOS sandbox")
        self.assertTrue(res["prepAOk"])
        self.assertEqual(res["switchBeforePaste"], {"pasted": False, "reason": "focus_changed"})
        self.assertEqual(res["switchBeforePasteEvents"], [])
        self.assertEqual(res["switchBeforeReturn"], {"pasted": True, "submitted": False, "reason": "focus_changed"})
        self.assertEqual(res["switchBeforeReturnEvents"], ["ks:v"])
        self.assertFalse(res["prepReadonly"]["ok"])
        self.assertEqual(res["pasteReadonly"], {"pasted": False, "reason": "focus_changed"})
        self.assertTrue(res["prepVsTerm"]["ok"])
        self.assertEqual(res["prepVsTerm"]["surface"], "terminal")
        self.assertEqual(res["pasteVsTerm"], {"pasted": True, "submitted": False, "reason": "paste_unverified"})
        self.assertEqual(res["pasteVsTermEvents"], ["ks:v"])
        self.assertFalse(res["prepPlainGroup"]["ok"])
        self.assertEqual(res["prepNewNotCreated"], {"ok": False, "reason": "new_document_not_created"})
        self.assertEqual(res["prepNewEmptyUnchanged"], {"ok": False, "reason": "new_document_not_created"})
        self.assertEqual(res["prepNonBrowserSearchFail"], {"ok": False, "reason": "search_field_not_focused"})
        self.assertEqual(res["prepNonBrowserTitleSubstring"], {"ok": False, "reason": "search_field_not_focused"})
        self.assertEqual(res["prepNonBrowserAddressFail"], {"ok": False, "reason": "unsupported_field"})
        self.assertTrue(res["prepNewOk"])
        self.assertTrue(res["prepNonBrowserSearchOk"])
        self.assertEqual(res["localPasteUnchanged"], {"pasted": True, "submitted": False, "reason": "paste_unverified"})
        self.assertEqual(res["localPasteUnchangedEvents"], ["ks:v"])
        self.assertFalse(res["remotePasteUnchanged"]["submitted"])
        self.assertEqual(res["remotePasteUnchanged"]["reason"], "paste_unverified")
        self.assertEqual(res["remotePasteUnchangedEvents"], ["ks:v"])
        self.assertEqual(res["localPasteSubstringReject"], {"pasted": True, "submitted": False, "reason": "paste_unverified"})
        self.assertEqual(res["localPasteSubstringEvents"], ["ks:v"])
        self.assertFalse(res["remotePasteSubstringReject"]["submitted"])
        self.assertEqual(res["remotePasteSubstringReject"]["reason"], "paste_unverified")
        self.assertEqual(res["remotePasteSubstringEvents"], ["ks:v"])
        self.assertEqual(res["localPasteApplied"], {"pasted": True, "submitted": True})
        self.assertEqual(res["localPasteAppliedEvents"], ["ks:v", "kc:36"])
        self.assertEqual(res["localFocusRace"], {"pasted": False, "reason": "ownership_changed"})
        self.assertEqual(res["localFocusRaceEvents"], [])
        self.assertEqual(res["remoteFocusRace"]["pasted"], False)
        self.assertEqual(res["remoteFocusRace"]["submitted"], False)
        self.assertEqual(res["remoteFocusRace"]["reason"], "ownership_changed")
        self.assertEqual(res["remoteFocusRaceEvents"], [])
        self.assertEqual(res["prepBrowserComment"], {"ok": False, "reason": "address_bar_not_focused"})
        self.assertEqual(res["prepBrowserTopWeb"], {"ok": False, "reason": "address_bar_not_focused"})
        self.assertEqual(res["prepChatSearch"], {"ok": False, "reason": "wrong_field_focused"})
        self.assertEqual(res["prepChatTitle"], {"ok": False, "reason": "wrong_field_focused"})
        self.assertTrue(res["prepChatOk"])
        self.assertEqual(res["prepBrowserTabSearch"], {"ok": False, "reason": "address_bar_not_focused"})
        self.assertEqual(res["prepChatBio"], {"ok": False, "reason": "wrong_field_focused"})
        self.assertEqual(res["prepBodyBio"], {"ok": False, "reason": "wrong_field_focused"})
        self.assertTrue(res["prepBodyOk"])
        self.assertFalse(res["prepSpotlightBg"]["ok"])
        self.assertEqual(res["pasteSpotlightBg"], {"pasted": False, "reason": "focus_changed"})
        self.assertEqual(res["pasteSpotlightBgEvents"], [])
        self.assertEqual(res["orcaSamePaneSubmit"], {"pasted": True, "submitted": True})
        self.assertEqual(res["orcaSamePaneEvents"], ["ks:v", "kc:36"])
        self.assertEqual(res["orcaSplitSwitch"], {"pasted": True, "submitted": False, "reason": "focus_changed"})
        self.assertEqual(res["orcaSplitSwitchEvents"], ["ks:v"])
        self.assertEqual(res["orcaSharedAncestorSwitch"], {"pasted": True, "submitted": False, "reason": "focus_changed"})
        self.assertEqual(res["orcaSharedAncestorEvents"], ["ks:v"])
        self.assertEqual(res["orcaNoParentStationary"], {"pasted": True, "submitted": False, "reason": "focus_changed"})
        self.assertEqual(res["orcaNoParentMoved"], {"pasted": True, "submitted": False, "reason": "focus_changed"})
        self.assertFalse(res["orcaUnreadablePaneIdentifiable"])
        self.assertEqual(res["orcaUnreadablePaneSubmit"], {"pasted": True, "submitted": False, "reason": "focus_changed"})
        self.assertEqual(res["orcaUnreadablePaneEvents"], ["ks:v"])

    def test_android_voice_enhancements_and_miremote_restore(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_s:
            tmp = Path(tmp_s)
            calls: list[list[str]] = []
            xml_dump_box = [
                '<hierarchy rotation="0">'
                '<node text="选集" content-desc="" clickable="true" enabled="true" bounds="[100,200][300,400]" />'
                '<node text="跳过" content-desc="" clickable="true" enabled="true" bounds="[800,100][1000,200]" />'
                '</hierarchy>'
            ]
            fail_restore_box = [False]
            fail_dump_rc_box = [0]

            def fake_run(argv: list[str], **_kwargs):
                calls.append(list(argv))
                if argv[-1] == "devices":
                    return _ok("List of devices attached\nSER-A\tdevice\n")
                if "ro.product.model" in argv:
                    return _ok("MODEL-A\n")
                if "media" in argv and "--set" in argv:
                    return _ok("[v] Connecting to AudioService\n[v] will set volume\n")
                if "screen_brightness" in argv and "get" in argv:
                    return _ok("128\n")
                if "dumpsys" in argv and "activities" in argv:
                    return _ok("mResumedActivity: ActivityRecord{abc u0 com.phoenix.read/com.dragon.read.component.shortvideo.impl.ShortSeriesActivity t1}\n")
                if len(argv) >= 5 and argv[3] == "shell" and "/data/local/tmp/vr_tap_" in argv[4]:
                    if fail_dump_rc_box[0]:
                        return _ok(xml_dump_box[0], returncode=fail_dump_rc_box[0])
                    return _ok(xml_dump_box[0])
                if "am" in argv and "start" in argv and fail_restore_box[0]:
                    raise subprocess.TimeoutExpired(argv, 4.0)
                return _ok("OK\n")

            ctrl = self._make_ctrl(tmp, fake_run)
            ctrl.config["phones"]["android_primary"]["aliases"].append("手机")
            ctrl.config["phones"]["android_primary"]["apps"]["红果短剧"] = "com.phoenix.read"

            # Natural phone aliases beat generic fallback while iPhone still wins by longest match
            self.assertEqual(ctrl.parse_voice_commands("手机打开红果短剧"), [("android_primary", "open_app", {"app": "红果短剧"})])
            self.assertEqual(ctrl.parse_voice_commands("苹果手机打开微信"), [("iphone", "open_app", {"app": "微信"})])
            self.assertEqual(ctrl.parse_voice_commands("手机下一集"), [("android_primary", "scroll_down", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机上一集"), [("android_primary", "scroll_up", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机点赞"), [("android_primary", "double_tap", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机别双击"), [])
            self.assertEqual(ctrl.parse_voice_commands("手机取消点赞"), [])
            self.assertEqual(ctrl.parse_voice_commands("手机点一下选集"), [("android_primary", "tap_text", {"text": "选集"})])
            self.assertEqual(ctrl.parse_voice_commands("手机点击确认"), [("android_primary", "tap_text", {"text": "确认"})])
            self.assertEqual(ctrl.parse_voice_commands("手机确认"), [("android_primary", "ok", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机打开通知栏"), [("android_primary", "notifications", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机收起通知栏"), [("android_primary", "collapse_panels", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机亮度调到 60"), [("android_primary", "brightness", {"value": 60})])
            self.assertEqual(ctrl.parse_voice_commands("手机调亮一点"), [("android_primary", "brightness_up", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机关闭当前应用"), [("android_primary", "close_app", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机关闭微信应用"), [("android_primary", "close_app", {"app": "微信"})])
            # Questions and settings phrases must NEVER execute force-stop; read-only status questions still match.
            self.assertEqual(ctrl.parse_voice_commands("手机关闭当前应用吗？"), [])
            self.assertEqual(ctrl.parse_voice_commands("手机关闭当前应用会不会丢数据"), [])
            self.assertEqual(ctrl.parse_voice_commands("手机关闭当前应用的通知"), [])
            self.assertEqual(ctrl.parse_voice_commands("手机关闭当前应用的锁屏通知"), [])
            self.assertEqual(ctrl.parse_voice_commands("手机锁屏"), [("android_primary", "sleep", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机屏幕熄屏"), [("android_primary", "sleep", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机屏幕亮屏"), [("android_primary", "wake", {})])
            self.assertEqual(ctrl.parse_voice_commands("手机当前应用是什么？"), [("android_primary", "current_app", {})])
            self.assertEqual(ctrl.parse_voice_commands("查看设备状态"), [("system", "status", {})])
            self.assertEqual(ctrl.parse_voice_commands("设备在线吗？"), [("system", "status", {})])

            # Fast media volume uses single ADB call instead of 30 keyevents
            calls.clear()
            r_vol = ctrl.execute_action("android_primary", "set_volume", value=40)
            self.assertTrue(r_vol["ok"])
            self.assertTrue(any("media" in c and "--set" in c for c in calls))
            self.assertFalse(any("keyevent" in c for c in calls))

            # tap_text uses atomic /data/local/tmp dump with trap + verified rm, and resolves clickable node (200, 300)
            calls.clear()
            r_tap = ctrl.execute_action("android_primary", "tap_text", text="选集")
            self.assertTrue(r_tap["ok"])
            self.assertTrue(any("tap" in c and "200" in c and "300" in c for c in calls))
            shell_dumps = [c[4] for c in calls if len(c) >= 5 and c[3] == "shell" and "/data/local/tmp/vr_tap_" in c[4]]
            self.assertEqual(len(shell_dumps), 1)
            self.assertIn("trap cleanup EXIT HUP INT TERM", shell_dumps[0])
            self.assertNotIn("/sdcard/", shell_dumps[0])

            # tap_text rejects ambiguous matches, disabled nodes, focusable-only labels, and nodes without clickable=true
            xml_dump_box[0] = (
                '<hierarchy rotation="0">'
                '<node text="确认删除" clickable="true" enabled="true" bounds="[100,200][300,400]" />'
                '<node text="确认付款" clickable="true" enabled="true" bounds="[400,200][600,400]" />'
                '<node text="灰色按钮" clickable="true" enabled="false" bounds="[100,500][300,600]" />'
                '<node text="纯标题" clickable="false" focusable="true" enabled="true" bounds="[100,700][300,800]" />'
                '<node text="无属性节点" enabled="true" bounds="[100,900][300,1000]" />'
                '</hierarchy>'
            )
            for bad_label in ("确认", "灰色按钮", "纯标题", "无属性节点"):
                with self.assertRaises(home_devices.DeviceError, msg=bad_label):
                    ctrl.execute_action("android_primary", "tap_text", text=bad_label)

            # tap_text aborts without tapping if remote cleanup returns exit 4
            calls.clear()
            xml_dump_box[0] = (
                '<hierarchy rotation="0">'
                '<node text="选集" clickable="true" enabled="true" bounds="[100,200][300,400]" />'
                '</hierarchy>'
            )
            fail_dump_rc_box[0] = 4
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("android_primary", "tap_text", text="选集")
            fail_dump_rc_box[0] = 0
            self.assertFalse(any("tap" in c for c in calls))

            # double_tap taps center twice
            calls.clear()
            r_dt = ctrl.execute_action("android_primary", "double_tap")
            self.assertTrue(r_dt["ok"])
            self.assertEqual(sum(1 for c in calls if "tap" in c), 2)

            # Brightness set & relative increase
            calls.clear()
            r_b = ctrl.execute_action("android_primary", "brightness", value=50)
            self.assertTrue(r_b["ok"])
            self.assertTrue(any("screen_brightness" in c and "128" in c for c in calls))

            # Safe close_app refuses protected packages and stops normal foreground app
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("android_primary", "close_app", app="com.android.systemui")
            calls.clear()
            r_close = ctrl.execute_action("android_primary", "close_app")
            self.assertTrue(r_close["ok"])
            self.assertTrue(any("force-stop" in c and "com.phoenix.read" in c for c in calls))

            # MiRemote foreground capture & restore (and restore timeout never raises out of finally)
            ctrl.config["android_ir_serial"] = "SER-A"
            comp = ctrl._capture_ir_bridge_foreground_component("SER-A")
            self.assertEqual(comp, "com.phoenix.read/com.dragon.read.component.shortvideo.impl.ShortSeriesActivity")
            calls.clear()
            self.assertTrue(ctrl._restore_ir_bridge_foreground_component("SER-A", comp))
            self.assertTrue(any("am" in c and "start" in c and comp in c for c in calls))
            fail_restore_box[0] = True
            self.assertFalse(ctrl._restore_ir_bridge_foreground_component("SER-A", comp))
            fail_restore_box[0] = False


if __name__ == "__main__":
    unittest.main()
