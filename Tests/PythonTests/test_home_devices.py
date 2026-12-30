import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "worker"))

import home_devices  # noqa: E402
import ir_protocols  # noqa: E402


def _ok(stdout: str = "", returncode: int = 0) -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(args=[], returncode=returncode, stdout=stdout, stderr="")


class IRProtocolTests(unittest.TestCase):
    def test_xiaomi_tv_ir_keys_valid_even_positive_pulses(self):
        for key in ("power", "home", "ok", "up", "down", "left", "right", "more"):
            freq, pattern = ir_protocols.encode_xiaomi_tv_ir(key)
            self.assertEqual(freq, 38000)
            self.assertEqual(len(pattern) % 2, 0)
            self.assertTrue(all(isinstance(x, int) and x > 0 for x in pattern))

    def test_aux_ac_state_checksum_and_pulse_length(self):
        state = ir_protocols.build_aux_ac_state(power=True, mode="cool", temp=26, fan="auto")
        self.assertEqual(len(state), 13)
        self.assertEqual(state[0], 0xC3)
        self.assertEqual(state[12], sum(state[:12]) & 0xFF)
        self.assertEqual(state[9], 1 << 5)

        state_off = ir_protocols.build_aux_ac_state(power=False, mode="heat", temp=40, fan="high")
        self.assertEqual(state_off[9], 0)
        # Max temp clamps to 32 -> (32 - 8) << 3 = 24 << 3 = 192
        self.assertEqual((state_off[1] >> 3) & 0x1F, 24)
        self.assertEqual(state_off[12], sum(state_off[:12]) & 0xFF)

        freq, pattern = ir_protocols.encode_aux_ac_ir(power=True, mode="cool", temp=26)
        self.assertEqual(freq, 38000)
        self.assertEqual(len(pattern), 2 + 13 * 16 + 2)
        self.assertTrue(all(x > 0 for x in pattern))

    def test_panasonic_ac_27_byte_checksum_fan_temp_and_sections(self):
        state = ir_protocols.build_panasonic_ac_state(power=True, mode="cool", temp=24, fan="auto")
        self.assertEqual(len(state), 27)
        self.assertEqual(state[:4], bytes([0x02, 0x20, 0xE0, 0x04]))
        self.assertEqual(state[13], (3 << 4) | 1)
        self.assertEqual(state[14], 24 << 1)
        self.assertEqual(state[26], (0xF4 + sum(state[:26])) & 0xFF)

        fan_state = ir_protocols.build_panasonic_ac_state(power=True, mode="fan", temp=18)
        self.assertEqual(fan_state[14], 27 << 1)  # Fan mode enforces 27C per IRremoteESP8266

        freq, pattern = ir_protocols.encode_panasonic_ac_ir(power=False, mode="heat", temp=22)
        self.assertEqual(freq, 36700)
        # Section 1 (8 bytes) + Section 2 (19 bytes)
        self.assertEqual(len(pattern), (2 + 8 * 16 + 2) + (2 + 19 * 16 + 2))
        self.assertTrue(all(x > 0 for x in pattern))


class HomeDevicesControllerTests(unittest.TestCase):
    def _make_controller(self, tmp: Path, run_fn, port_open_fn=None, mijia_fn=None):
        cfg_path = tmp / "devices.json"
        if not cfg_path.exists():
            cfg_path.write_text(
                json.dumps(
                    {
                        "android_ir_serial": "TESTDEVICE0001",
                        "displays": {
                            "remote_mac": {
                                "ssh_host": "192.0.2.50",
                                "host_key_alias": "remote-mac.local",
                            }
                        },
                    }
                ),
                encoding="utf-8",
            )
        os.chmod(cfg_path, 0o600)
        return home_devices.HomeDevicesController(
            config_path=cfg_path,
            state_path=tmp / "device-state.json",
            run=run_fn,
            port_open=port_open_fn or (lambda _h, _p, _t: False),
            mijia_runner=mijia_fn,
            sleep=lambda _s: None,
        )

    def test_voice_parser_covers_all_devices_and_ignores_unrelated(self):
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())

            expected = [
                ("打开智能电视", ("tv", "on", {})),
                ("关电视", ("tv", "off", {})),
                ("电视投屏主机", ("tv", "stream_primary", {})),
                ("电视投屏笔记本", ("tv", "stream_secondary", {})),
                ("电视退出投屏", ("tv", "home", {})),
                ("关闭副屏", ("secondary", "off", {})),
                ("打开副屏", ("secondary", "on", {})),
                ("主屏黑屏", ("primary", "off", {})),
                ("打开主屏", ("primary", "on", {})),
                ("本机双屏息屏", ("local_all", "off", {})),
                ("远程 Mac 息屏", ("remote_mac", "off", {})),
                ("唤醒远程 Mac", ("remote_mac", "on", {})),
                ("远程 Mac 屏幕亮度调到 60%", ("remote_mac", "brightness", {"value": 60})),
                ("打开奥克斯空调制冷26度", ("ac_aux", "cool", {"mode": "cool", "temp": 26})),
                ("松下 1 空调制热 24 度", ("ac_panasonic_1", "heat", {"mode": "heat", "temp": 24})),
                ("松下2空调调到25度", ("ac_panasonic_2", "set_temp", {"mode": None, "temp": 25})),
                ("关闭全部空调", ("ac_all", "off", {})),
                ("主屏亮度调到80", ("primary", "brightness", {"value": 80})),
                ("关闭远程Mac。", ("remote_mac", "off", {})),
                ("把Air电脑打开一下", ("remote_mac", "on", {})),
                ("帮我把副屏关掉吧", ("secondary", "off", {})),
                ("关闭电脑屏幕", ("local_all", "off", {})),
                ("帮我把智能电视打开一下", ("tv", "on", {})),
                ("把电视声音调大一点", ("tv", "volume_up", {})),
                ("电视切换输入源", ("tv", "source", {})),
                ("把松下 1 的空调关一下", ("ac_panasonic_1", "off", {})),
            ]
            for text, want in expected:
                self.assertEqual(ctrl.parse_voice_command(text), want, msg=text)

            for non_device in ("今天天气怎么样", "放一首周杰伦", "帮我查明天日程", "把电脑屏幕截图发我"):
                self.assertIsNone(ctrl.parse_voice_command(non_device), msg=non_device)
                self.assertEqual(ctrl.handle_voice(non_device), {"matched": False})

    def test_displays_tv_remote_and_ac_execution_paths(self):
        calls: list[list[str]] = []

        def fake_run(argv: list[str], **_kwargs) -> subprocess.CompletedProcess[str]:
            calls.append(list(argv))
            joined = " ".join(argv)
            if "get" in argv and "-name=Primary Monitor" in argv and "-vcp=luminance" in argv:
                return _ok("75")
            if "pm" in argv and "com.viberemote.ir" in argv:
                return _ok("package:/data/app/base.apk")
            if "content" in argv and "status" in argv:
                return _ok('Result: Bundle[{json={"ok":true,"has_ir":true,"ranges":[[38000,38000]]}}]')
            if "content" in argv and "transmit" in argv:
                return _ok('Result: Bundle[{json={"ok":true,"freq":38000,"pulses":96}}]')
            if "getprop" in argv and "ro.product.model" in argv:
                return _ok("SmartTV-Test")
            if "dumpsys" in argv and "power" in argv:
                return _ok("mWakefulness=Awake")
            if "adb" in argv[0] and "connect" in argv:
                return _ok(f"connected to {argv[2]}")
            if "echo" in argv and "ok" in argv:
                return _ok("ok")
            if "-brightness=0.00" in joined or "-brightness=1.00" in joined or "luminance" in joined or "inputSelect" in joined:
                return _ok("OK")
            return _ok("OK")

        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), fake_run)

            # 1. Secondary monitor off (input 17) & on (input 15)
            self.assertTrue(ctrl.execute_action("secondary", "off")["ok"])
            self.assertIn([home_devices.BETTER_DISPLAY_BIN, "set", "-name=Secondary Monitor", "-ddc", "-vcp=inputSelect", "-value=17"], calls)
            self.assertTrue(ctrl.execute_action("secondary", "on")["ok"])
            self.assertIn([home_devices.BETTER_DISPLAY_BIN, "set", "-name=Secondary Monitor", "-ddc", "-vcp=inputSelect", "-value=15"], calls)

            # 2. Primary monitor dim blackout saves 75% and restores 75%
            self.assertTrue(ctrl.execute_action("primary", "off")["ok"])
            self.assertEqual(ctrl.state["displays"]["primary_saved_luminance"], 75)
            primary_on = ctrl.execute_action("primary", "on")
            self.assertTrue(primary_on["ok"])
            self.assertIn("75%", primary_on["speech"])
            self.assertIn([home_devices.BETTER_DISPLAY_BIN, "set", "-name=Primary Monitor", "-ddc", "-vcp=luminance", "-value=75"], calls)

            # 3. Remote Mac off/on/brightness via fixed SSH argv
            self.assertTrue(ctrl.execute_action("remote_mac", "off")["ok"])
            self.assertTrue(ctrl.execute_action("remote_mac", "on")["ok"])
            self.assertTrue(ctrl.execute_action("remote_mac", "brightness", value=50)["ok"])
            self.assertTrue(any("-brightness=0.50" in c for c in calls if home_devices.SSH_BIN in c[0]))

            # 4. Smart TV standby (port closed) falls back cleanly to Android IR wake
            tv_on = ctrl.execute_action("tv", "on")
            self.assertTrue(tv_on["ok"])
            self.assertIn("红外", tv_on["speech"])

            # 5. Same controller with ADB open wakes/controls TV via ADB without IR
            calls.clear()
            ctrl_adb = self._make_controller(
                Path(td),
                fake_run,
                port_open_fn=lambda host, port, _t: host == "192.0.2.88" and port == 5555,
            )
            ctrl_adb.config["tv"]["subnet"] = "192.0.2"
            ctrl_adb.config["tv"]["model"] = "SmartTV-Test"
            self.assertTrue(ctrl_adb.execute_action("tv", "stream_primary")["ok"])
            self.assertTrue(any("com.limelight.unofficial/com.limelight.ShortcutTrampoline" in c for c in calls))

            # 6. AUX & Panasonic AC stepping + Android IR transmit
            calls.clear()
            res_aux = ctrl.execute_action("ac_aux", "cool", temp=25)
            self.assertTrue(res_aux["ok"])
            self.assertIn("25°C", res_aux["speech"])
            res_up = ctrl.execute_action("ac_aux", "temp_up")
            self.assertIn("26°C", res_up["speech"])
            res_p1 = ctrl.execute_action("ac_panasonic_1", "heat", temp=23)
            self.assertTrue(res_p1["ok"])
            self.assertIn("制热 23°C", res_p1["speech"])
            res_all = ctrl.execute_action("ac_all", "off")
            self.assertTrue(res_all["ok"])
            self.assertIn("3 台空调", res_all["speech"])

            # 7. Mijia cloud AC without auth/did gives explicit setup guidance
            ctrl.config["air_conditioners"]["ac_panasonic_2"]["backend"] = "mijia"
            with self.assertRaises(home_devices.DeviceError) as cm:
                ctrl.execute_action("ac_panasonic_2", "on")
            self.assertIn("mijia-login", cm.exception.speech)

    def test_failed_ir_transmit_does_not_mutate_ac_state(self):
        def failing_ir_run(argv: list[str], **_kwargs) -> subprocess.CompletedProcess[str]:
            if "transmit" in argv or "TRANSMIT" in argv:
                return _ok("Error: device offline", returncode=1)
            return _ok()

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            ctrl = self._make_controller(tmp, failing_ir_run)
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("ac_aux", "cool", temp=22)
            self.assertEqual(ctrl.state["ac"], {})
            self.assertFalse((tmp / "device-state.json").exists())

    def test_standalone_hvac_voice_and_custom_devices_and_miremote(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            screen = {"mode": "自动", "temp": 24, "power": False, "fan": "风速 中", "sweep": "自动风向"}
            activity = {"name": "HoriWidgetMainActivityV2"}

            def make_list_xml() -> str:
                return (
                    "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>"
                    "<hierarchy rotation=\"0\">"
                    "<node text=\"房间空调 1\" resource-id=\"com.duokan.phone.remotecontroller:id/title\" "
                    "content-desc=\"\" clickable=\"false\" bounds=\"[234,1296][594,1357]\" />"
                    "</hierarchy>"
                )

            def make_ac_xml() -> str:
                pwr_desc = "开关打开状态" if screen["power"] else "开关关闭状态"
                return (
                    "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>"
                    "<hierarchy rotation=\"0\">"
                    "<node text=\"房间空调 1\" resource-id=\"com.duokan.phone.remotecontroller:id/tv_title\" bounds=\"[135,104][940,284]\" />"
                    f"<node text=\"\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_command_power\" content-desc=\"{pwr_desc}\" clickable=\"true\" bounds=\"[0,1028][539,1355]\" />"
                    "<node text=\"模式\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_command_model\" content-desc=\"\" clickable=\"true\" bounds=\"[541,1028][1080,1355]\" />"
                    "<node text=\"风速\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_command_wind_speed\" content-desc=\"\" clickable=\"true\" bounds=\"[0,1357][359,1684]\" />"
                    "<node text=\"风向\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_command_wind_direct\" content-desc=\"\" clickable=\"true\" bounds=\"[361,1357][720,1684]\" />"
                    "<node text=\"扫风\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_command_sweep_wind\" content-desc=\"\" clickable=\"true\" bounds=\"[722,1357][1080,1684]\" />"
                    "<node text=\"\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_command_heat_down\" content-desc=\"制冷减\" clickable=\"true\" bounds=\"[0,1686][360,2012]\" />"
                    "<node text=\"\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_command_heat_up\" content-desc=\"制冷加\" clickable=\"true\" bounds=\"[720,1686][1080,2012]\" />"
                    f"<node text=\"{screen['temp']}\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_state_degree\" content-desc=\"\" bounds=\"[329,400][693,775]\" />"
                    f"<node text=\"{screen['mode']}\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_state_model\" content-desc=\"\" bounds=\"[762,688][858,745]\" />"
                    f"<node text=\"{screen['fan']}\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_state_wind_speed\" content-desc=\"\" bounds=\"[156,870][274,919]\" />"
                    f"<node text=\"{screen['sweep']}\" resource-id=\"com.duokan.phone.remotecontroller:id/ac_state_sweep_wind\" content-desc=\"\" bounds=\"[876,870][1020,919]\" />"
                    "</hierarchy>"
                )

            calls: list[list[str]] = []

            def fake_run(argv: list[str], **_kwargs) -> subprocess.CompletedProcess[str]:
                calls.append(list(argv))
                joined = " ".join(argv)
                if "content" in argv and "transmit" in argv:
                    return _ok('Result: Bundle[{json={"ok":true,"freq":38000,"pulses":4}}]')
                if "dumpsys" in joined:
                    return _ok(f"mResumedActivity: ActivityRecord{{1 u0 com.duokan.phone.remotecontroller/.{activity['name']} t1}}")
                if "HoriWidgetMainActivityV2" in joined:
                    activity["name"] = "HoriWidgetMainActivityV2"
                    return _ok("Starting")
                if "uiautomator dump" in joined:
                    return _ok(make_list_xml() if activity["name"] == "HoriWidgetMainActivityV2" else make_ac_xml())
                if "input" in joined and "tap" in joined:
                    x, y = int(argv[-2]), int(argv[-1])
                    if activity["name"] == "HoriWidgetMainActivityV2":
                        activity["name"] = "ACRCActivityKK"
                    elif x < 540 and 1028 <= y <= 1355:
                        screen["power"] = not screen["power"]
                    elif x >= 540 and 1028 <= y <= 1355:
                        modes = ["自动", "制冷", "除湿", "送风", "制热"]
                        screen["mode"] = modes[(modes.index(screen["mode"]) + 1) % len(modes)]
                    elif x < 360 and 1357 <= y <= 1684:
                        fans = ["风速 自动", "风速 低", "风速 中", "风速 高"]
                        screen["fan"] = fans[(fans.index(screen["fan"]) + 1) % len(fans)]
                    elif 361 <= x <= 720 and 1357 <= y <= 1684:
                        screen["sweep"] = "手动风向"
                    elif x < 360 and y >= 1686:
                        screen["temp"] -= 1
                    elif x >= 720 and y >= 1686:
                        screen["temp"] += 1
                    return _ok()
                return _ok()

            cfg_path = tmp / "devices.json"
            cfg_path.write_text(
                json.dumps(
                    {
                        "android_ir_serial": "DEMO_SERIAL_01",
                        "power_target": "ac_panasonic_1",
                        "air_conditioners": {
                            "ac_panasonic_1": {
                                "name": "松下空调 1",
                                "brand": "panasonic",
                                "backend": "android_miremote",
                                "miremote_name": "房间空调 1",
                            }
                        },
                        "custom_devices": {
                            "fan_living": {
                                "name": "客厅风扇",
                                "backend": "raw_ir",
                                "aliases": ["风扇", "电风扇"],
                                "actions": {
                                    "on": {"freq": 38000, "pattern": [9000, 4500, 560, 560]},
                                    "off": {"freq": 38000, "pattern": [9000, 4500, 560, 1690]},
                                },
                            },
                            "bad_hook": {
                                "name": "无效钩子",
                                "backend": "http_webhook",
                                "aliases": ["测试钩子"],
                                "actions": {"on": {"url": "file:///etc/passwd", "method": "GET"}},
                            },
                        },
                    },
                    ensure_ascii=False,
                ),
                encoding="utf-8",
            )
            ctrl = self._make_controller(tmp, fake_run)

            cases = [
                ("制冷26度", ("ac_panasonic_1", "cool", {"mode": "cool", "temp": 26})),
                ("制热24度", ("ac_panasonic_1", "heat", {"mode": "heat", "temp": 24})),
                ("切换制热", ("ac_panasonic_1", "heat", {"mode": "heat"})),
                ("切换风速", ("ac_panasonic_1", "fan_speed", {"fan": "cycle"})),
                ("高风", ("ac_panasonic_1", "fan_speed", {"fan": "high"})),
                ("低风", ("ac_panasonic_1", "fan_speed", {"fan": "low"})),
                ("打开扫风", ("ac_panasonic_1", "swing", {"swing": "on"})),
                ("调风向", ("ac_panasonic_1", "swing", {"swing": "direct"})),
                ("打开客厅风扇", ("fan_living", "on", {})),
                ("关电风扇", ("fan_living", "off", {})),
            ]
            for text, want in cases:
                self.assertEqual(ctrl.parse_voice_command(text), want, msg=text)

            fan_res = ctrl.handle_voice("打开客厅风扇")
            self.assertTrue(fan_res["matched"] and fan_res["ok"])
            self.assertTrue(any("pattern_csv:s:9000,4500,560,560" in c for c in calls))

            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("bad_hook", "on")

            res = ctrl.execute_action("ac_panasonic_1", "cool", temp=26, fan="high", swing="direct")
            self.assertTrue(res["ok"])
            self.assertTrue(screen["power"])
            self.assertEqual(screen["mode"], "制冷")
            self.assertEqual(screen["temp"], 26)
            self.assertEqual(screen["fan"], "风速 高")
            self.assertEqual(screen["sweep"], "手动风向")
            self.assertTrue(ctrl.execute_action("power", "toggle")["ok"])
            self.assertFalse(screen["power"])

    def test_broadlink_packet_encoding_and_ac_backend(self):
        pkt = home_devices.pulses_to_broadlink_packet([9000, 4500, 560, 1690])
        self.assertEqual(pkt[:2], b"\x26\x00")
        body_len = int.from_bytes(pkt[2:4], "little")
        self.assertEqual(len(pkt), 4 + body_len)
        self.assertEqual(pkt[-2:], b"\x0d\x05")

        sent: list[tuple[str, int, str]] = []
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            ctrl = home_devices.HomeDevicesController(
                config_path=tmp / "devices.json",
                state_path=tmp / "device-state.json",
                run=lambda _a, **_k: _ok(),
                port_open=lambda *_a: False,
                broadlink_runner=lambda cfg, pulses, label: (sent.append((cfg["broadlink_host"], len(pulses), label)) or {"ok": True}),
                sleep=lambda _s: None,
            )
            ctrl.config["air_conditioners"]["ac_aux"]["backend"] = "broadlink"
            ctrl.config["air_conditioners"]["ac_aux"]["broadlink_host"] = "192.0.2.99"
            res = ctrl.execute_action("ac_aux", "cool", temp=25)
            self.assertTrue(res["ok"])
            self.assertIn("Wi-Fi 红外", res["speech"])
            self.assertEqual(sent[0][0], "192.0.2.99")
            self.assertGreater(sent[0][1], 50)

    def test_compound_multi_device_homophones_correction_and_followup_context(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            calls: list[list[str]] = []

            def fake_run(cmd: list[str], timeout: float = 8.0) -> subprocess.CompletedProcess[str]:
                calls.append(cmd)
                if "betterdisplaycli" in cmd[0] and "get" in cmd:
                    return _ok("1.00")
                return _ok()

            ctrl = home_devices.HomeDevicesController(
                config_path=tmp / "devices.json",
                state_path=tmp / "device-state.json",
                run=fake_run,
                port_open=lambda *_a: False,
                sleep=lambda _s: None,
            )
            ctrl.config["displays"]["remote_mac"]["ssh_host"] = "remote-mac.local"
            ctrl.config["displays"]["remote_mac"]["host_key_alias"] = "remote-mac.local"

            self.assertEqual(
                ctrl.parse_voice_commands("关闭横屏，两个和竖屏，还有远程Mac三个屏幕。"),
                [("primary", "off", {}), ("secondary", "off", {}), ("remote_mac", "off", {})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("还有横屏、竖屏，全部都关闭。"),
                [("primary", "off", {}), ("secondary", "off", {})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("树屏没有关。"),
                [("secondary", "off", {})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("把三个屏幕都打开"),
                [("primary", "on", {}), ("secondary", "on", {}), ("remote_mac", "on", {})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("打开松下 1 空调制冷26度，再把主屏关了"),
                [("ac_panasonic_1", "cool", {"mode": "cool", "temp": 26}), ("primary", "off", {})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("把松下1空调和奥克斯空调都关了"),
                [("ac_panasonic_1", "off", {}), ("ac_aux", "off", {})],
            )

            # Without recent display context, bare "树屏。" does not fire
            self.assertEqual(ctrl.parse_voice_commands("树屏。"), [])

            # Executing primary off records display context, so follow-up "树屏。" shuts down secondary
            res_multi = ctrl.handle_voice("还有横屏，全部都关闭。")
            self.assertTrue(res_multi["matched"] and res_multi["ok"])
            res_followup = ctrl.handle_voice("树屏。")
            self.assertTrue(res_followup["matched"] and res_followup["ok"])
            self.assertEqual(ctrl.state.get("last_display_op", {}).get("op"), "off")


    def test_input_method_operations_never_type_text(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in (
                "在主力手机输入法切换到英文", "切到主力手机然后输入法切换到英文",
                "去备忘录输入法切换到英文", "去备忘录输入法换成英文", "在主力手机输入法的设置改成英文",
            ):
                with self.subTest(phrase=phrase):
                    ctrl.handle_voice(phrase, require_complete=True)
                    ctrl.execute_action.assert_not_called()
            ctrl.handle_voice("去备忘录输入法律常识", require_complete=True)
            ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text", app="Notes", text="法律常识")

    def test_strict_shared_display_action_and_recent_named_followup(self):
        from unittest.mock import Mock, call, patch
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, expected in (
                ("还有横屏，全部都关闭", [call("primary", "off")]),
                ("还有横屏、竖屏，全部都关闭", [call("primary", "off"), call("secondary", "off")]),
                ("关闭横屏，两个和竖屏", [call("primary", "off"), call("secondary", "off")]),
            ):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, expected)
            for phrase in ("横屏，空调，全部都关闭", "关闭可以吗，横屏", "横屏，禁止关闭"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice(phrase, require_complete=True)
                ctrl.execute_action.assert_not_called()
            ctrl.state["last_display_op"] = {"op": "off", "ts": 100}
            with patch("home_devices.time.time", return_value=120):
                ctrl.execute_action.reset_mock()
                self.assertTrue(ctrl.handle_voice("树屏。", require_complete=True)["ok"])
                ctrl.execute_action.assert_called_once_with("secondary", "off")
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("树屏，打开备忘录", require_complete=True)
                ctrl.execute_action.assert_not_called()
            with patch("home_devices.time.time", return_value=146):
                ctrl.handle_voice("树屏。", require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_input_method_questions_and_operations_never_write_without_input_colon(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in ("去备忘录输入法的设置在哪？", "在主力手机输入法切换到英文？",
                           "切到主力手机然后输入法切换不了怎么办"):
                with self.subTest(phrase=phrase):
                    self.assertEqual(ctrl.handle_voice(phrase, require_complete=True), {"matched": False, "question": True})
            for prefix in ("去备忘录", "在主力手机", "切到主力手机然后"):
                for separator in (":", "："):
                    with self.subTest(prefix=prefix, separator=separator):
                        self.assertFalse(ctrl.handle_voice(prefix + "输入法切换" + separator + "英文",
                                                           require_complete=True)["ok"])
            for tail in ("，切换到英文", "换到英文", "切成拼音", "换成中文", "打开", "禁用", "启用",
                         "调成英文", "改为拼音", "设为默认", "卸载"):
                for prefix in ("去备忘录", "在主力手机", "切到主力手机然后"):
                    with self.subTest(prefix=prefix, tail=tail):
                        ctrl.handle_voice(prefix + "输入法" + tail, require_complete=True)
                        ctrl.execute_action.assert_not_called()
            ctrl.execute_action.assert_not_called()
            ctrl.handle_voice("去备忘录输入：法切换：英文", require_complete=True)
            ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text", app="Notes", text="法切换：英文")

    def test_strict_request_contains_no_implicit_display_action_and_checks_count(self):
        from unittest.mock import Mock, patch
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.state["last_display_op"] = {"op": "off", "ts": 100}
            with patch("home_devices.time.time", return_value=120):
                for phrase in ("树屏，然后在主力手机输入：测试", "主屏，然后去备忘录输入：你好"):
                    with self.subTest(phrase=phrase):
                        self.assertFalse(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                        ctrl.execute_action.assert_not_called()
                for phrase in ("横屏，空调，全部都关闭", "横屏，然后空调"):
                    with self.subTest(phrase=phrase):
                        result = ctrl.handle_voice(phrase, require_complete=True)
                        self.assertTrue(result.get("partial"))
                        self.assertFalse(result.get("can_use_home_voice", False))
                        ctrl.execute_action.assert_not_called()
                for phrase in ("横屏，竖屏，三个都关闭", "横屏、横屏，两块都关闭", "横屏和竖屏三个都关闭", "树屏两块"):
                    with self.subTest(phrase=phrase):
                        self.assertFalse(ctrl.handle_voice(phrase, require_complete=True).get("ok", False))
                        ctrl.execute_action.assert_not_called()

    def test_input_method_boundary_fails_closed_on_all_targets(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for prefix in ("去备忘录", "在主力手机", "切到主力手机然后"):
                for tail in ("法，怎么切换？", "法，的设置在哪？", "法的快捷键是什么？"):
                    with self.subTest(prefix=prefix, tail=tail):
                        self.assertEqual(ctrl.handle_voice(prefix + "输入" + tail, require_complete=True),
                                         {"matched": False, "question": True})
                for tail in ("法，添加英文", "法添加英文", "法换一下", "法的快捷键：英语"):
                    with self.subTest(prefix=prefix, tail=tail):
                        self.assertFalse(ctrl.handle_voice(prefix + "输入" + tail, require_complete=True)["ok"])
            ctrl.execute_action.assert_not_called()
            for dictated in ("法庭", "法国", "法治建设", "法官的工作是什么？"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("去备忘录输入" + dictated, require_complete=True)
                ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text", app="Notes", text=dictated)

    def test_strict_number_counts_distinct_physical_screens(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in ("双屏、远程Mac，2个都关闭", "横屏和竖屏三个都关", "双屏和横屏三个都关"):
                with self.subTest(phrase=phrase):
                    self.assertFalse(ctrl.handle_voice(phrase, require_complete=True).get("ok", False))
                    ctrl.execute_action.assert_not_called()
            for phrase, expected in (
                ("双屏、远程Mac，三个都关闭", [call("primary", "off"), call("secondary", "off"), call("remote_mac", "off")]),
                ("横屏、双屏，2个都关闭", [call("primary", "off"), call("secondary", "off")]),
                ("横屏和双屏两个都关", [call("primary", "off"), call("secondary", "off")]),
            ):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, expected)

    def test_display_noun_qualifies_named_screen_without_expanding_targets(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for command, operation in (("关闭", "off"), ("打开", "on")):
                for phrase, targets in (
                    (command + "横屏显示器", ["primary"]),
                    (command + "竖屏屏幕", ["secondary"]),
                    (command + "远程Mac的显示器", ["remote_mac"]),
                    (command + "横屏和远程Mac两个显示器", ["primary", "remote_mac"]),
                    (command + "两块屏和远程Mac", ["primary", "secondary", "remote_mac"]),
                    ("两块屏幕和远程Mac三个都" + command, ["primary", "secondary", "remote_mac"]),
                    ("横屏和远程Mac两块屏都" + command, ["primary", "remote_mac"]),
                ):
                    with self.subTest(phrase=phrase):
                        ctrl.execute_action.reset_mock()
                        self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                        self.assertEqual(ctrl.execute_action.call_args_list, [call(t, operation) for t in targets])
            ctrl.execute_action.reset_mock()
            self.assertTrue(ctrl.handle_voice("关闭横屏显示器，然后打开远程Mac屏幕", require_complete=True)["ok"])
            self.assertEqual(ctrl.execute_action.call_args_list, [call("primary", "off"), call("remote_mac", "on")])
            for phrase in ("横屏、两个显示器都关闭", "横屏和远程Mac三个屏幕都关"):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertFalse(ctrl.handle_voice(phrase, require_complete=True).get("ok", False))
                    ctrl.execute_action.assert_not_called()

    def test_explicit_display_groups_survive_named_targets_and_pauses(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for word, op in (("关闭", "off"), ("打开", "on")):
                expected = [call(target, op) for target in ("primary", "secondary", "remote_mac")]
                for group in ("电脑屏幕", "双屏", "全屋屏幕", "所有屏幕", "全部屏幕", "本机双屏"):
                    for phrase in (word + "远程Mac和" + group, word + group + "和远程Mac",
                                   "远程Mac、" + group + "都" + word, word + "远程Mac、" + group):
                        with self.subTest(phrase=phrase):
                            ctrl.execute_action.reset_mock()
                            self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                            self.assertCountEqual(ctrl.execute_action.call_args_list, expected)
                for phrase in (word + "横屏，全部屏幕和远程Mac", word + "横屏、双屏和远程Mac",
                               "横屏、双屏和远程Mac三个都" + word):
                    with self.subTest(phrase=phrase):
                        ctrl.execute_action.reset_mock()
                        self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                        self.assertCountEqual(ctrl.execute_action.call_args_list, expected)

    def test_independent_comma_actions_and_scoped_all_local_screens(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, expected in (
                ("关闭远程Mac和电脑屏幕，打开横屏", [call("remote_mac", "off"), call("primary", "off"),
                                                  call("secondary", "off"), call("primary", "on")]),
                ("关闭远程Mac和电脑屏幕，打开电视", [call("remote_mac", "off"), call("primary", "off"),
                                                  call("secondary", "off"), call("tv", "on")]),
                ("打开横屏，关闭远程Mac和电脑屏幕", [call("primary", "on"), call("remote_mac", "off"),
                                                  call("primary", "off"), call("secondary", "off")]),
            ):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, expected)
            for noun in ("所有屏幕", "全部屏幕", "所有显示器", "全部显示器"):
                for verb, op in (("关闭", "off"), ("打开", "on")):
                    local = "本机的" + noun
                    for phrase, expected in (
                        (verb + local, [call("local_all", op)]),
                        (verb + "远程Mac和" + local, [call("remote_mac", op), call("primary", op), call("secondary", op)]),
                    ):
                        with self.subTest(phrase=phrase):
                            ctrl.execute_action.reset_mock()
                            self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                            self.assertEqual(ctrl.execute_action.call_args_list, expected)

            for phrase in ("关闭本机的所有屏幕三个", "关闭远程Mac和电脑屏幕，无法确定目标"):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertFalse(ctrl.handle_voice(phrase, require_complete=True).get("ok", False))
                    ctrl.execute_action.assert_not_called()

    def test_scoped_computer_screen_operands_and_join_words(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for verb, op in (("关闭", "off"), ("打开", "on")):
                cases = [
                    ("远程电脑屏幕", ("remote_mac",)),
                    ("远程电脑的屏幕", ("remote_mac",)),
                    ("远程电脑屏幕及横屏", ("remote_mac", "primary")),
                    ("横屏和远程电脑屏幕", ("primary", "remote_mac")),
                ]
                for local in ("Studio双屏", "Mac Studio 双屏", "Mac Studio的所有屏幕",
                              "Studio 的全部显示器", "Mac Studio的显示器", "Mac Studio 的屏",
                              "本机电脑屏幕", "本机电脑的屏幕", "本机的显示器", "本机屏幕", "Studio显示器"):
                    cases.extend((
                        (local, ("local_all",)),
                        ("远程Mac和" + local, ("remote_mac", "primary", "secondary")),
                        (local + "及远程电脑屏幕", ("primary", "secondary", "remote_mac")),
                    ))
                for join in ("及", "以及", "和", "与", "跟", "连同", "加上"):
                    cases.append(("远程Mac" + join + "电脑屏幕", ("remote_mac", "primary", "secondary")))
                for phrase, targets in cases:
                    with self.subTest(phrase=verb + phrase):
                        ctrl.execute_action.reset_mock()
                        self.assertTrue(ctrl.handle_voice(verb + phrase, require_complete=True)["ok"])
                        self.assertEqual(ctrl.execute_action.call_args_list, [call(target, op) for target in targets])
            for phrase in ("关闭远程Mac Studio双屏", "关闭本机电脑屏幕三个"):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertFalse(ctrl.handle_voice(phrase, require_complete=True).get("ok", False))
                    ctrl.execute_action.assert_not_called()

    def test_strict_display_sequences_preserve_repeated_actions_and_reject_mixed_targets(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, expected in (
                ("打开横屏，关闭远程Mac和电脑屏幕，打开横屏",
                 [call("primary", "on"), call("remote_mac", "off"), call("primary", "off"),
                  call("secondary", "off"), call("primary", "on")]),
                ("关闭本机所有屏幕，打开横屏，关闭本机所有屏幕",
                 [call("local_all", "off"), call("primary", "on"), call("local_all", "off")]),
            ):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, expected)
            for verb in ("开", "关闭"):
                for targets in ("本机所有屏幕和电视", "电视和本机所有屏幕",
                                "Mac Studio 双屏及电视", "横屏跟电视", "电视和本机显示器",
                                "本机屏幕以及空调"):
                    with self.subTest(phrase=verb + targets):
                        ctrl.execute_action.reset_mock()
                        self.assertFalse(ctrl.handle_voice(verb + targets, require_complete=True).get("ok", False))
                        ctrl.execute_action.assert_not_called()
            ctrl.execute_action.reset_mock()
            self.assertTrue(ctrl.handle_voice("去备忘录输入：关闭本机所有屏幕和电视", require_complete=True)["ok"])
            ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text",
                                                       app="Notes", text="关闭本机所有屏幕和电视")

    def test_repeated_display_predicate_retains_the_explicit_scope(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for word, op, short in (("打开", "on", "开"), ("关闭", "off", "关")):
                for text in (word + "横屏和远程Mac两个屏幕都" + short,
                             word + "横屏和远程Mac，两个屏幕都" + word,
                             word + "横屏和远程Mac都" + word):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(text, require_complete=True)["ok"], text)
                    self.assertEqual(ctrl.execute_action.call_args_list, [call("primary", op), call("remote_mac", op)])
                for text in (word + "横屏，两个屏幕都" + word, word + "横屏和竖屏，三个显示器都" + word,
                             word + "本机所有屏幕和电视静音", word + "本机所有屏幕和电视调大音量",
                             word + "本机所有屏幕和远程Mac亮度调到60%",
                             "打开电视，" + word + "横屏，两个屏幕都" + word):
                    ctrl.execute_action.reset_mock()
                    self.assertFalse(ctrl.handle_voice(text, require_complete=True)["ok"], text)
                    ctrl.execute_action.assert_not_called()
            for text in ("关闭横屏和竖屏都打开", "关闭远程Mac和横屏，两个屏幕都打开"):
                ctrl.execute_action.reset_mock()
                self.assertFalse(ctrl.handle_voice(text, require_complete=True)["ok"], text)
                ctrl.execute_action.assert_not_called()

    def test_screen_count_cannot_consume_following_devices(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for text in ("关闭横屏，两个屏幕都关闭，远程Mac", "打开竖屏，两个屏幕都打开，横屏",
                         "关闭本机双屏，三个屏幕都关闭，远程Mac"):
                self.assertFalse(ctrl.handle_voice(text, require_complete=True)["ok"], text)
                ctrl.execute_action.assert_not_called()

    def test_named_mac_preserves_spaced_aliases_and_shortcut_names(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["computers"]["local_mac"].setdefault("apps", {})["My Editor"] = "TextEdit"
            for text, op, app in (
                ("在本机上打开 Google Chrome", "open_app", "Google Chrome"),
                ("在本机上打开 MY Editor", "open_app", "TextEdit"),
                ("在本机上打开快捷指令 晨间流程", "run_shortcut", "晨间流程"),
                ("在本机上打开快捷指令 Morning Plan", "run_shortcut", "Morning Plan"),
            ):
                ctrl.execute_action.reset_mock()
                self.assertTrue(ctrl.handle_voice(text, require_complete=True)["ok"], text)
                ctrl.execute_action.assert_called_once_with("local_mac", op, app=app)

    def test_following_independent_command_does_not_extend_counted_screens(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for suffix in ("，打开电视", "，然后打开电视"):
                ctrl.execute_action.reset_mock()
                text = "关闭横屏和远程Mac，两个屏幕都关闭" + suffix
                self.assertTrue(ctrl.handle_voice(text, require_complete=True)["ok"])
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("primary", "off"), call("remote_mac", "off"), call("tv", "on")])
            for suffix in ("，竖屏", "，竖屏显示器"):
                ctrl.execute_action.reset_mock()
                text = "关闭横屏和远程Mac，两个屏幕都关闭" + suffix
                self.assertFalse(ctrl.handle_voice(text, require_complete=True)["ok"])
                ctrl.execute_action.assert_not_called()

    def test_explicit_device_nouns_take_precedence_over_app_lookup(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, target, op in (
                ("打开本机的横屏", "primary", "on"), ("本机关闭竖屏", "secondary", "off"),
                ("本机打开电视", "tv", "on"), ("本机关闭静音", "local_mac", "unmute"),
                ("把本机的静音关掉", "local_mac", "unmute"), ("本机静音关闭", "local_mac", "unmute"),
                ("本机打开静音", "local_mac", "mute_on"), ("关闭本机的静音", "local_mac", "unmute"),
                ("本机静音", "local_mac", "mute_on"), ("在远程Mac上开启静音", "remote_mac", "mute_on"),
                ("远程Mac关闭静音", "remote_mac", "unmute"), ("本机打开声音", "local_mac", "unmute"),
                ("打开远程Mac上的屏幕", "remote_mac", "on"),
                ("在远程Mac上关闭屏幕", "remote_mac", "off"),
                ("关闭远程Mac上的显示器", "remote_mac", "off"),
            ):
                ctrl.execute_action.reset_mock()
                self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"], phrase)
                ctrl.execute_action.assert_called_once_with(target, op)

    def test_mac_alias_wins_before_shortcuts_and_unambiguous_space_fallback(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["computers"]["local_mac"].setdefault("apps", {}).update({
                "快捷指令中心": "Shortcuts", "快捷指令": "Shortcuts", "VS Code": "TextEdit",
                "Test App": "Calendar", "TestApp": "Notes",
            })
            for alias, app in (("VSCode", "Visual Studio Code"), ("VS Code", "TextEdit"),
                               ("快捷指令中心", "Shortcuts"), ("快捷指令", "Shortcuts"), ("快捷指令吧", "Shortcuts")):
                ctrl.execute_action.reset_mock()
                self.assertTrue(ctrl.handle_voice("在本机上打开" + alias, require_complete=True)["ok"], alias)
                ctrl.execute_action.assert_called_once_with("local_mac", "open_app", app=app)
            for alias in ("Tes tApp", "V SCode", "快捷指令 晨间流程和关闭电视",
                          "快捷指令 早起以及打开日历", "快捷指令晨间流程并静音",
                          "快捷指令：吧", "快捷指令 ：", "快捷指令早起和把电视关闭"):
                ctrl.execute_action.reset_mock()
                self.assertFalse(ctrl.handle_voice("在本机上打开" + alias, require_complete=True).get("ok"), alias)
                ctrl.execute_action.assert_not_called()

    def test_confirmation_never_retargets_a_display_group(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for base in ("关闭横屏和远程Mac", "横屏、远程Mac都关闭"):
                for count in ("两个屏幕都关闭", "两个都关闭"):
                    for repeat in ("", "，两个屏幕都关闭", "，然后两个都关闭"):
                        text = base + "，" + count + repeat + "，打开电视"
                        ctrl.execute_action.reset_mock()
                        self.assertTrue(ctrl.handle_voice(text, require_complete=True).get("ok"), text)
                        self.assertEqual(ctrl.execute_action.call_args_list,
                                         [call("primary", "off"), call("remote_mac", "off"), call("tv", "on")])
            for tail in ("竖屏不关", "竖屏不开", "竖屏不打开", "竖屏不关闭", "打开电视和关闭空调",
                         "打开电视和空调", "打开电视和静音", "打开电视和日历", "三个屏幕都关闭", "两个屏幕都打开", "两个屏幕都关闭，竖屏"):
                ctrl.execute_action.reset_mock()
                text = "关闭横屏和远程Mac，两个屏幕都关闭，" + tail
                self.assertFalse(ctrl.handle_voice(text, require_complete=True).get("ok"), text)
                ctrl.execute_action.assert_not_called()
            for text in ("横屏和远程Mac亮度调到60%，两个屏幕都关闭", "竖屏不打开", "横屏不关"):
                ctrl.execute_action.reset_mock()
                self.assertFalse(ctrl.handle_voice(text, require_complete=True).get("ok"), text)
                ctrl.execute_action.assert_not_called()

    def test_mac_mute_order_and_exact_shortcut_names(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["computers"]["local_mac"].setdefault("apps", {})["快捷指令工具吧"] = "Shortcuts"
            for name, op, resolved in (("快捷指令工具吧", "open_app", "Shortcuts"),
                                       ("快捷指令 晨间流程吧", "run_shortcut", "晨间流程吧"),
                                       ("快捷指令 和平", "run_shortcut", "和平"),
                                       ("快捷指令 .Work.", "run_shortcut", ".Work.")):
                ctrl.execute_action.reset_mock()
                self.assertTrue(ctrl.handle_voice("在本机上打开" + name, require_complete=True).get("ok"), name)
                ctrl.execute_action.assert_called_once_with("local_mac", op, app=resolved)
            for tail in ("切到远程Mac", "切歌", "下一首", "上一首"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("在本机上打开快捷指令晨间流程和" + tail, require_complete=True)
                ctrl.execute_action.assert_not_called()
            ctrl.execute_action.reset_mock()
            ctrl.handle_voice("本机打开静音，本机关闭静音，本机打开静音", require_complete=True)
            self.assertEqual(ctrl.execute_action.call_args_list,
                             [call("local_mac", "mute_on"), call("local_mac", "unmute"), call("local_mac", "mute_on")])

    def test_spoken_lists_keep_counts_and_refusals_across_boundaries(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for base in ("横屏、远程Mac", "关闭横屏、远程Mac", "横屏、远程Mac都关闭"):
                for number in ("两个屏幕", "两个", "两 块 显示器"):
                    text = base + "，" + number + "都关闭，然后两 个屏幕都关闭，打开电视"
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(text, require_complete=True).get("ok"), text)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("primary", "off"), call("remote_mac", "off"), call("tv", "on")])
            for verb in ("唤醒", "点亮", "亮屏", "恢复", "待机", "睡眠", "锁屏", "黑屏"):
                ctrl.execute_action.reset_mock()
                text = "横屏、远程Mac都关闭，两个屏幕都关闭，竖屏不" + verb
                ctrl.handle_voice(text, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_mute_word_order_and_shortcut_verb_disambiguation(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["computers"]["local_mac"].setdefault("apps", {}).update({
                "快捷指令早安": "Calendar", "电视和音响": "Notes",
            })
            for text, op in (("切换本机的静音", "mute"), ("本机静音开关切换", "mute"),
                             ("本机静音切换一下", "mute"), ("本机从静音切换到声音", "unmute"),
                             ("本机静音开关关掉", "unmute"), ("本机打开静音开关", "mute_on")):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice(text, require_complete=True)
                ctrl.execute_action.assert_called_once_with("local_mac", op)
            for text, op, app in (("打开电视和音响", "open_app", "Notes"),
                                  ("打开快捷指令早安", "open_app", "Calendar"),
                                  ("执行快捷指令 早安", "run_shortcut", "早安"),
                                  ("运行快捷指令 早安", "run_shortcut", "早安")):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("在本机上" + text, require_complete=True)
                ctrl.execute_action.assert_called_once_with("local_mac", op, app=app)
            for name in ("考勤与切片", "和切片", "不关灯", "电视和音响"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("在本机上打开快捷指令 " + name, require_complete=True)
                ctrl.execute_action.assert_called_once_with("local_mac", "run_shortcut", app=name)
            for tail in ("唤醒远程Mac", "点亮远程Mac", "远程Mac亮屏", "远程Mac锁屏", "远程Mac待机", "远程Mac睡眠", "远程Mac黑屏", "远程Mac恢复声音"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机执行快捷指令早安和" + tail, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_state_destinations_and_negative_screen_verbs(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for transition in ("切换为", "切换到", "切换成", "切换至", "设为", "调成"):
                for phrase, op in (("声音" + transition + "静音", "mute_on"),
                                   ("静音" + transition + "声音", "unmute")):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("本机从" + phrase, require_complete=True)
                    ctrl.execute_action.assert_called_once_with("local_mac", op)
            for refusal in ("别", "不", "不能", "禁止", "不要", "不许", "甭"):
                for verb in ("唤醒", "开一下", "黑屏", "亮屏", "待机", "恢复", "睡眠", "点亮", "锁屏"):
                    ctrl.execute_action.reset_mock()
                    text = "关闭横屏、远程Mac，两个屏幕都关闭，竖屏" + refusal + verb
                    ctrl.handle_voice(text, require_complete=True)
                    ctrl.execute_action.assert_not_called()
            for phrase in ("开一下", "关一下", "开吧", "关吧", "开一下子", "关一下哦"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机执行快捷指令早安和把电视" + phrase, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_adjacent_lists_and_explicit_mute_switch_states(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for text, middle in (("关闭横屏，竖屏、远程Mac都打开", "on"),
                                 ("关闭横屏，竖屏、远程Mac都打开，两个屏幕都打开", "on"),
                                 ("关闭横屏、竖屏，远程Mac打开", "off")):
                ctrl.execute_action.reset_mock()
                self.assertTrue(ctrl.handle_voice(text, require_complete=True).get("ok"), text)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("primary", "off"), call("secondary", middle), call("remote_mac", "on")])
            for state, op in (("开启", "mute_on"), ("打开", "mute_on"), ("开", "mute_on"),
                              ("关", "unmute"), ("关闭", "unmute"), ("关掉", "unmute")):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机静音开关切换到" + state, require_complete=True)
                ctrl.execute_action.assert_called_once_with("local_mac", op)
            for tail in ("远程Mac切屏", "切回本机", "切回电脑"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机执行快捷指令早安和" + tail, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_full_audio_destinations_and_following_device_verbs(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, op in (("切换为静音关闭", "unmute"), ("从静音切换声音", "unmute"),
                               ("从静音切换到开启声音并关闭静音", "unmute"),
                               ("从静音切换到开启声音", "unmute"), ("切换为静音开关关闭", "unmute"),
                               ("从静音切换到关闭声音", "mute_on")):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机" + phrase, require_complete=True)
                ctrl.execute_action.assert_called_once_with("local_mac", op)
            for tail in ("回本机", "控制远程Mac", "遥控远程Mac", "接管远程Mac", "操作远程Mac", "远程Mac换屏"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机执行快捷指令早安和" + tail, require_complete=True)
                ctrl.execute_action.assert_not_called()
            for particle in ("哦", "噢", "嘛", "啦", "一下哦"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("关闭横屏，竖屏、远程Mac都打开" + particle, require_complete=True)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("primary", "off"), call("secondary", "on"), call("remote_mac", "on")])

    def test_separate_non_power_action_and_spoken_audio_states(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, op in (("切换为静音状态", "mute_on"), ("从静音切换到有声音", "unmute"),
                               ("从静音切换到声音模式", "unmute"), ("静音开关切换到关闭状态", "unmute"),
                               ("从静音切换到打开声音", "unmute"), ("切换到打开静音", "mute_on")):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机" + phrase, require_complete=True)
                ctrl.execute_action.assert_called_once_with("local_mac", op)
            for tail, expected in (("打开日历", call("remote_mac", "open_app", app="Calendar")),
                                   ("亮度调到60%", call("remote_mac", "brightness", value=60)),
                                   ("静音", call("remote_mac", "mute_on"))):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("关闭横屏、竖屏，远程Mac" + tail, require_complete=True)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("primary", "off"), call("secondary", "off"), expected])
            for particle in ("哦", "呀", "一下哦", "呗", "啦"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机执行快捷指令早安和控制远程Mac" + particle, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_explicit_computer_audio_is_never_screen_power(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, op in (("从静音切换到打开声音", "unmute"), ("切换到关闭静音", "unmute"),
                               ("静音开关切换到关闭状态", "unmute"), ("切换到打开静音", "mute_on"),
                               ("从静音切换到关闭声音", "mute_on")):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("关闭横屏、竖屏，远程Mac" + phrase, require_complete=True)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("primary", "off"), call("secondary", "off"), call("remote_mac", op)])
            for name, target in (("本机", "local_mac"), ("远程Mac", "remote_mac")):
                for transition in ("切换到音量50%", "恢复到声音50%", "切换为音量五十"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(name + "从静音" + transition, require_complete=True)
                    ctrl.execute_action.assert_called_once_with(target, "set_volume", value=50)
                for phrase in ("从静音切换到音量180%", "从静音切换到静音并开启声音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(name + phrase, require_complete=True)
                    ctrl.execute_action.assert_not_called()
            for tail in ("哦了", "啦了", "好吧", "一下好吧"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机执行快捷指令早安和控制远程Mac" + tail, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_one_audio_target_and_consecutive_volume_settings(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for text in ("远程Mac不要从静音切换到打开声音", "远程Mac别从静音切换到音量50%", "远程Mac别恢复静音",
                         "本机不从静音切换到音量50%", "本机和远程Mac从静音切换到打开声音",
                         "打开电视和远程Mac切换到静音", "关闭横屏和远程Mac从静音切换到音量50%"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice(text, require_complete=True)
                ctrl.execute_action.assert_not_called()
            for name, target in (("本机", "local_mac"), ("远程Mac", "remote_mac")):
                for level in ("50%了", "50%哦了", "百分之五十"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(name + "从静音切换到音量" + level, require_complete=True)
                    ctrl.execute_action.assert_called_once_with(target, "set_volume", value=50)
                for prefix in ("从静音切换到音量", "音量调到"):
                    ctrl.execute_action.reset_mock()
                    text = "，".join(name + prefix + str(value) + "%" for value in (50, 50, 20, 50))
                    ctrl.handle_voice(text, require_complete=True)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call(target, "set_volume", value=v) for v in (50, 20, 50)])

    def test_audio_transition_scope_in_cli_and_app(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for text in ("本机别从静音切换到音量50%了", "本机和远程Mac从静音切换到音量百分之五十",
                             "远程Mac别从静音切换到打开声音", "关闭横屏和远程Mac切换到静音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(text, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for prefix, target in (("本机先", "local_mac"), ("本机现在", "local_mac"),
                                       ("把本机的音量", "local_mac"), ("远程Mac的声音", "remote_mac"), ("远程Mac请", "remote_mac")):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(prefix + "从静音切换到音量50%", require_complete=strict)
                    ctrl.execute_action.assert_called_once_with(target, "set_volume", value=50)
            for last in ("远程Mac别从静音切换到音量50%了", "本机和远程Mac从静音切换到音量50%了"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("远程Mac音量调到50%；远程Mac音量调到20%；" + last)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("remote_mac", "set_volume", value=50), call("remote_mac", "set_volume", value=20)])

    def test_audio_subject_is_distinct_from_the_starting_state(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for phrase, op in (("声音从静音切换到打开状态", "unmute"),
                                   ("声音从静音切换到关闭状态", "mute_on"),
                                   ("静音开关切换到关闭状态", "unmute"), ("直接切换到静音", "mute_on")):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("本机的" + phrase, require_complete=strict)
                    ctrl.execute_action.assert_called_once_with("local_mac", op)
                for modifier in ("直接", "稍微", "的音量先", "的声音现在"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("本机" + modifier + "从静音切换到音量50%", require_complete=strict)
                    ctrl.execute_action.assert_called_once_with("local_mac", "set_volume", value=50)
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机静音；本机直接从静音切换到音量50%", require_complete=strict)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("local_mac", "mute_on"), call("local_mac", "set_volume", value=50)])
            ctrl.execute_action.reset_mock()
            ctrl.handle_voice("本机，请从静音切换到音量50%")
            ctrl.execute_action.assert_called_once_with("local_mac", "set_volume", value=50)

    def test_audio_subject_ignores_device_alias_and_polite_modifiers(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["computers"]["local_mac"]["aliases"].extend(["自由", "从容"])
            for strict in (False, True):
                for alias in ("自由", "从容"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("本机静音；" + alias + "的静音开关切换到关闭状态", require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("local_mac", "mute_on"), call("local_mac", "unmute")])
                for modifier in ("请你", "麻烦你", "先"):
                    for state, op in (("打开", "unmute"), ("关闭", "mute_on")):
                        ctrl.execute_action.reset_mock()
                        text = "本机的声音" + modifier + "从静音切换到" + state + "状态"
                        ctrl.handle_voice(text, require_complete=strict)
                        ctrl.execute_action.assert_called_once_with("local_mac", op)
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机，请从静音切换到音量50%", require_complete=strict)
                ctrl.execute_action.assert_called_once_with("local_mac", "set_volume", value=50)

    def test_audio_pause_preserves_the_display_list_and_switch_polarity(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for state, op in (("关闭", "mute_on"), ("打开", "unmute")):
                    ctrl.execute_action.reset_mock()
                    text = "本机的非静音状态切换到" + state + "状态"
                    ctrl.handle_voice(text, require_complete=strict)
                    ctrl.execute_action.assert_called_once_with("local_mac", op)
            for pause in (",", "， ", ", ", "，"):
                ctrl.execute_action.reset_mock()
                text = "关闭横屏、竖屏，远程Mac" + pause + "请从静音切换到音量50%"
                ctrl.handle_voice(text, require_complete=True)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("primary", "off"), call("secondary", "off"), call("remote_mac", "set_volume", value=50)])
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("关闭横屏、远程Mac" + pause + "从静音切换到音量50%", require_complete=True)
                ctrl.execute_action.assert_not_called()
            ctrl.execute_action.reset_mock()
            ctrl.handle_voice("关闭横屏、远程Mac，远程Mac从静音切换到音量50%", require_complete=True)
            self.assertEqual(ctrl.execute_action.call_args_list,
                             [call("primary", "off"), call("remote_mac", "off"), call("remote_mac", "set_volume", value=50)])

    def test_display_list_pause_never_transfers_mac_audio_to_a_phone(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for prefix in ("关闭横屏和，远程Mac，", "关闭横屏还有，远程Mac，", "关闭横屏、竖屏和，远程Mac，",
                               "关闭横屏，远程Mac、", "关闭横屏、远程Mac、", "关闭横屏、远程Mac，"):
                    for tail in ("音量50%", "打开声音"):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(prefix + "从静音切换到" + tail, active_target="android_primary",
                                          require_complete=strict)
                        ctrl.execute_action.assert_not_called()

    def test_list_connectors_and_split_transitions_are_not_phone_commands(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for text in ("关闭横屏还有啊，远程Mac，从静音切换到音量50%",
                             "关闭横屏和呀，远程Mac，从静音切换到打开声音",
                             "关闭横屏、远程Mac，从静音，切换到打开声音",
                             "关闭横屏、远程Mac，从静音，切换到音量50%"):
                    ctrl.handle_voice(text, active_target="android_primary", require_complete=strict)
                    ctrl.execute_action.assert_not_called()
            ctrl.config["phones"]["android_primary"]["aliases"].append("声音")
            for strict in (False, True):
                ctrl.handle_voice("关闭横屏、远程Mac，从静音切换到打开声音",
                                  active_target="android_primary", require_complete=strict)
                ctrl.execute_action.assert_not_called()

    def test_incomplete_audio_source_and_explicit_phone_after_list(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for state in ("正常静音", "静音开关", "静音状态下", "静音模式"):
                    for pause in ("，", "\n"):
                        ctrl.execute_action.reset_mock()
                        text = "关闭横屏、远程Mac，从" + state + pause + "切换到打开声音"
                        ctrl.handle_voice(text, active_target="android_primary", require_complete=strict)
                        ctrl.execute_action.assert_not_called()
                for stop in ("", "。"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("本机执行快捷指令从静音" + stop, require_complete=strict)
                    ctrl.execute_action.assert_called_once_with("local_mac", "run_shortcut", app="从静音")
            for phone in ("手机", "主力手机"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("关闭横屏、远程Mac，" + phone + "从静音切换到音量50%", require_complete=True)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("primary", "off"), call("remote_mac", "off"), call("android_primary", "set_volume", value=50)])
            ctrl.config["phones"]["android_primary"]["aliases"].extend(["打开声音", "音量50%"])
            for tail in ("打开声音", "音量50%"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("关闭横屏还有啊，远程Mac，从静音切换到" + tail, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_phone_transition_uses_the_explicit_owner_and_entire_destination(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].extend(["音量50%", "打开声音"])
            ctrl.config["computers"]["local_mac"].setdefault("apps", {})["从音量到音质"] = "MyApp"
            for strict in (False, True):
                base = "关闭横屏、远程Mac，手机从静音切换到"
                for suffix, command in (("打开声音", call("android_primary", "unmute")),
                                        ("非静音", call("android_primary", "unmute")),
                                        ("音量50%", call("android_primary", "set_volume", value=50))):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("电视静音，手机从静音切换到" + suffix, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [call("tv", "mute"), command])
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(base + suffix + "，打开电视", require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("primary", "off"), call("remote_mac", "off"), command, call("tv", "on")])
                for text in (base, base + "音量180%", base + "，打开声音", "从静音切换到远程Mac打开声音",
                             "从静音切换到关闭远程Mac静音", base + "不明确"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(text, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机执行快捷指令从静音，打开电视", require_complete=strict)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("local_mac", "run_shortcut", app="从静音"), call("tv", "on")])
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("打开从音量到音质", require_complete=strict)
                ctrl.execute_action.assert_called_once_with("local_mac", "open_app", app="MyApp")

    def test_audio_device_types_keep_apps_and_toggles_scoped(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["computers"]["local_mac"].setdefault("apps", {})["从音量到音质"] = "MyApp"
            for strict in (False, True):
                for phrase in ("打开手机从静音切换到音量50%", "手机打开静音模式切换到声音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for phone in ("android_primary", "iphone"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("打开从音量到音质", active_target=phone, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("电视从静音切换到打开声音", require_complete=strict)
                ctrl.execute_action.assert_called_once_with("tv", "unmute")
                ctrl.execute_action.reset_mock()
                phrase = "手机从静音切换到打开声音"
                ctrl.handle_voice(phrase + "，手机静音，" + phrase, require_complete=strict)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("android_primary", "unmute"), call("android_primary", "mute_on"), call("android_primary", "unmute")])

    def test_physical_audio_keys_and_app_boundaries(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["computers"]["local_mac"].setdefault("apps", {})["从音量到音质"] = "MyApp"
            for strict in (False, True):
                for name, target in (("手机", "android_primary"), ("电视", "tv")):
                    mute = "mute" if target == "tv" else "mute_on"
                    recover = name + "从静音切换到打开声音"
                    for phrase, ops in ((recover + "，" + name + "静音，" + recover, ["unmute", mute, "unmute"]),
                                        (recover + "；" + recover, ["unmute"]),
                                        (name + "静音；" + name + "静音", [mute]),
                                        (name + "切换静音；" + name + "切换静音", ["mute", "mute"]),
                                        (name + "切换静音，" + name + "切换静音", ["mute", "mute"]),
                                        (name + "音量调大，" + name + "音量调大", ["volume_up", "volume_up"]),
                                        (name + "音量调大；" + name + "音量调大", ["volume_up", "volume_up"])):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(phrase, require_complete=strict)
                        self.assertEqual(ctrl.execute_action.call_args_list, [call(target, op) for op in ops], phrase)
                for reverse in (False, True):
                    order = -1 if reverse else 1
                    text = "，".join(["打开从音量到音质", "手机静音"][::order])
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(text, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("local_mac", "open_app", app="MyApp"), call("android_primary", "mute_on")][::order])
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(text, active_target="android_primary", require_complete=strict)
                    ctrl.execute_action.assert_not_called()

    def test_audio_history_changes_only_on_dispatched_actions(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for phrase in ("电视静音，取消静音", "电视静音，静音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target="android_primary", require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for phrase in ("关闭静音", "关掉静音", "静音关闭", "静音开关关闭", "打开声音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("手机静音；手机" + phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [call("android_primary", "mute_on"), call("android_primary", "unmute")])
                for phrase, op in (("打开声音", "unmute"), ("打开静音", "mute_on")):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("电视静音，手机" + phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [call("tv", "mute"), call("android_primary", op)])
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("本机音量调到50%；本机执行快捷指令调低音量；本机音量调到50%", require_complete=strict)
                level = call("local_mac", "set_volume", value=50)
                self.assertEqual(ctrl.execute_action.call_args_list, [level, call("local_mac", "run_shortcut", app="调低音量"), level])
                for pause in ("；", "，"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(pause.join(["远程Mac静音开关切换"] * 2), require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [call("remote_mac", "mute")] * 2)
            ctrl.execute_action.reset_mock()
            ctrl.handle_voice("电视开机；电视静音；电视开机；电视静音", require_complete=True)
            self.assertEqual(ctrl.execute_action.call_args_list, [call("tv", "on"), call("tv", "mute")])

    def test_android_explicit_mute_and_alias_ownership(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for strict in (False, True):
                for name in ("手机声音", "手机声音开关", "手机声音哦", "手机声音状态了",
                             "手机声音模式啦", "手机正常声音", "手机有声音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(name, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for word in ("关闭声音", "打开静音", "静音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("手机" + word, require_complete=strict)
                    ctrl.execute_action.assert_called_once_with("android_primary", "mute_on")
            ctrl.config["phones"]["android_secondary"]["aliases"].append("声音")
            for strict in (False, True):
                for action in ("声音", "打开声音", "关闭声音", "声音切换到静音", "声音调大",
                               "声音恢复到静音", "声音从静音切换到打开声音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("电视静音，" + action, active_target="android_primary", require_complete=strict)
                    ctrl.execute_action.assert_not_called()
            ctrl.config["phones"]["android_secondary"]["aliases"].remove("声音")
            ctrl.config["phones"]["android_primary"].setdefault("apps", {}).update({"声音": "org.example.sound", "静音": "org.example.silent"})
            for word in ("声音", "静音"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("手机打开" + word, require_complete=True)
                ctrl.execute_action.assert_called_once_with("android_primary", "open_app", app=word)

    def test_audio_device_owner_before_or_after_the_action(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].extend(["声音", "音量", "打开声音"])
            for strict in (False, True):
                for phrase, owner, op in (("关闭本机的静音", "local_mac", "unmute"),
                                          ("打开本机的静音", "local_mac", "mute_on"),
                                          ("切换本机的静音", "local_mac", "mute"),
                                          ("关闭远程Mac静音", "remote_mac", "unmute"),
                                          ("手机打开声音", "android_primary", "unmute"),
                                          ("手机从静音切换到打开声音", "android_primary", "unmute")):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("电视静音，" + phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("tv", "mute"), call(owner, op)], phrase)
                for sep in ("；", "，", "然后"):
                    for verb in ("设置", "一键"):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice("手机" + verb + "静音" + sep + "打开电视", require_complete=strict)
                        self.assertEqual(ctrl.execute_action.call_args_list,
                                         [call("android_primary", "mute_on"), call("tv", "on")])
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("手机声音状态了" + sep + "打开电视", require_complete=strict)
                    ctrl.execute_action.assert_not_called()

    def test_audio_pause_and_ambiguous_alias_never_select_active_phone(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].append("声音")
            for phrase, expected in (("电视，静音", [("tv", "mute", {})]),
                                     ("手机，音量调大", [("android_primary", "volume_up", {})]),
                                     ("本机，关闭静音", [("local_mac", "unmute", {})]),
                                     ("声音的音量调大", []), ("声音，调大音量", []),
                                     ("声音调大", []), ("声音切换到静音", [])):
                for active in ("android_primary", "android_secondary", None):
                    self.assertEqual(ctrl.parse_voice_commands(phrase, active_target=active), expected, phrase)
                    for strict in (False, True):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(phrase, active_target=active, require_complete=strict)
                        self.assertEqual(ctrl.execute_action.call_args_list,
                                         [call(d, op, **kw) for d, op, kw in expected], phrase)

    def test_audio_verb_direction_and_non_audio_alias_actions(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].append("声音")
            for strict in (False, True):
                for prefix in ("", "电视静音，"):
                    start = [call("tv", "mute")] if prefix else []
                    for phrase, end in (("声音截图", call("android_secondary", "screenshot")),
                                        ("声音打开微信", call("android_secondary", "open_app", app="微信")),
                                        ("本机执行快捷指令早安", call("local_mac", "run_shortcut", app="早安"))):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(prefix + phrase, active_target="android_primary", require_complete=strict)
                        self.assertEqual(ctrl.execute_action.call_args_list, start + [end], phrase)
                    for name, target in (("本机", "local_mac"), ("远程Mac", "remote_mac")):
                        for verb in ("取消", "解除", "关闭"):
                            for phrase in (verb + name + "的静音", name + verb + "静音"):
                                ctrl.execute_action.reset_mock()
                                ctrl.handle_voice(prefix + phrase, require_complete=strict)
                                self.assertEqual(ctrl.execute_action.call_args_list,
                                                 start + [call(target, "unmute")], phrase)

    def test_paused_audio_cannot_fall_through_to_power_lists_or_partial_actions(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].append("声音")
            for phrase in ("电视，关闭声音", "小米电视，关掉声音", "小米电视，声音",
                           "远程Mac，静音，切换到打开声音", "关闭横屏和，远程Mac，静音",
                           "关闭横屏还有啊，远程Mac，调大音量", "关闭横屏还有，远程Mac，关闭静音",
                           "声音调大并截图", "声音的音量调大并截图", "声音调大并打开微信",
                           "声音调大并执行快捷指令早安", "声音关掉音量", "声音打开微信并截图"):
                for active in ("android_primary", None):
                    self.assertEqual(ctrl.parse_voice_commands(phrase, active_target=active), [], phrase)
                    for strict in (False, True):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(phrase, active_target=active, require_complete=strict)
                        self.assertEqual(ctrl.execute_action.call_args_list, [], phrase)
            for phrase, target in (("电视，关闭静音", "tv"), ("小米电视，关掉静音", "tv"),
                                   ("远程Mac，恢复声音", "remote_mac")):
                for strict in (False, True):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target="android_primary", require_complete=strict)
                    ctrl.execute_action.assert_called_once_with(target, "unmute")

    def test_paused_owner_is_available_after_display_grouping(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].append("声音")
            ctrl.config["phones"]["android_secondary"].setdefault("apps", {})["和平精英"] = "org.example.game"
            for strict in (False, True):
                for phrase, expected in (
                        ("手机，打开静音", [call("android_primary", "mute_on")]),
                        ("手机，关闭声音", [call("android_primary", "mute_on")]),
                        ("本机，打开声音", [call("local_mac", "unmute")]),
                        ("电视，打开声音", [call("tv", "unmute")]),
                        ("手机，静音，打开电视", [call("android_primary", "mute_on"), call("tv", "on")]),
                        ("手机，静音，然后打开电视", [call("android_primary", "mute_on"), call("tv", "on")]),
                        ("声音电量", [call("android_secondary", "battery")]),
                        ("声音返回", [call("android_secondary", "back")]),
                        ("声音锁屏", [call("android_secondary", "sleep")]),
                        ("声音打开和平精英", [call("android_secondary", "open_app", app="和平精英")]),
                        ("本机执行快捷指令再出发", [call("local_mac", "run_shortcut", app="再出发")]),
                        ("声音执行快捷指令再出发", []), ("声音执行快捷指令早安", []),
                        ("关闭双屏，调大音量", []), ("关闭横屏和竖屏，调大音量", [])):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target="android_primary", require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, expected, phrase)

    def test_audio_transition_tails_and_named_device_action_tails(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].append("声音")
            for strict in (False, True):
                for prefix, endings in (
                        ("手机，静音，", ("恢复到音量50%", "切换到正常音量50%", "更改为音量50%", "切 换 到 音 量 50%", "设置为正常声音")),
                        ("声音打开微信并", ("暂停", "确认", "上滑", "解锁", "下一首")),
                        ("声音执行快捷指令早安并", ("暂停", "确认", "上滑", "解锁", "下一首"))):
                    for tail in endings:
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(prefix + tail, active_target="android_primary", require_complete=strict)
                        self.assertEqual(ctrl.execute_action.call_args_list, [], prefix + tail)

    def test_fleet_followups_require_a_clear_owner_and_supported_backend(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].extend(["声音", "声音助手", "音量助手"])
            for strict in (False, True):
                for phrase in ("声音返回，然后锁屏", "声音电量，静音", "声音打开和平精英再关机",
                               "声音打开和平精英并多任务", "声音打开和平精英并下滑", "手机执行快捷指令早安",
                               "远程Mac，静音，恢复到打开声音"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target="android_primary", require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [], phrase)
                for phrase, actions in (
                    ("声音打开和平精英，手机锁屏", [call("android_secondary", "open_app", app="和平精英"), call("android_primary", "sleep")]),
                    ("手机静音，然后切换到声音助手，截图", [call("android_primary", "mute_on"), call("control_target", "switch", text="android_secondary"), call("android_secondary", "screenshot")]),
                    ("电视静音，切换到音量助手，截图", [call("tv", "mute"), call("control_target", "switch", text="android_secondary"), call("android_secondary", "screenshot")])):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target="android_primary", require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, actions, phrase)

    def test_fleet_input_and_local_followup_do_not_inherit_the_wrong_device(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ctrl.config["phones"]["android_secondary"]["aliases"].append("声音")
            for strict in (False, True):
                for phrase, active in (("声音返回，然后输入：测试", "android_primary"), ("声音截图，然后左屏", "android_primary"),
                                       ("声音返回，打开微信", "local"), ("声音打开微信并点一下", "android_primary"),
                                       ("手机执行快捷指令早安，然后输入：测试", "android_primary"),
                                       ("声音执行快捷指令早安，然后锁屏", "android_primary")):
                    ctrl.execute_action.reset_mock()
                    result = ctrl.handle_voice(phrase, active_target=active, require_complete=strict)
                    self.assertFalse(result.get("ok"), phrase)
                    self.assertEqual(ctrl.execute_action.call_args_list, [], phrase)
                for phrase, expected in (
                        ("切到手机，声音返回，切到手机，截图",
                         [call("control_target", "switch", text="android_primary"), call("android_secondary", "back"), call("android_primary", "screenshot")]),
                        ("声音返回，然后手机输入：测试", [call("android_secondary", "back"), call("android_primary", "input_text", text="测试")]),
                        ("声音截图，然后本机左屏", [call("android_secondary", "screenshot"), call("local_mac", "window_left")]),
                        ("手机静音，然后恢复声音", [call("android_primary", "mute_on"), call("android_primary", "unmute")]),
                        ("手机静音，然后恢复音量", [call("android_primary", "mute_on"), call("android_primary", "unmute")])):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target="android_primary", require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, expected, phrase)
            ctrl.config["phones"]["android_secondary"]["aliases"].remove("声音")
            ios = next(c for c in ctrl.config["phones"].values() if c["backend"] == "iphone_mirroring")
            ios["aliases"].append("声音")
            for strict in (False, True):
                for tail in ("按返回", "点确认", "返回键", "点一下", "上滑"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("声音执行快捷指令早安并" + tail, active_target="android_primary", require_complete=strict)
                    ctrl.execute_action.assert_not_called()

    def test_local_app_input_needs_an_explicit_switch_and_shortcut_words_are_preserved(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            phone = ctrl.config["phones"]["android_secondary"]
            phone["aliases"].append("声音")
            for strict in (False, True):
                for current in ("local", None, "local_mac"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("声音返回，然后打开微信输入：测试", active_target=current, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for phrase, calls in (
                        ("声音返回，然后在本机输入：测试", [call("local_mac", "input_text", text="测试")]),
                        ("声音返回，然后切到本机，然后打开微信输入：测试",
                         [call("control_target", "switch", text="local"), call("local_mac", "app_input_text", app="WeChat", text="测试")])):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target="local", require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [call("android_secondary", "back")] + calls)
            phone["aliases"].remove("声音")
            ios = next(k for k, c in ctrl.config["phones"].items() if c["backend"] == "iphone_mirroring")
            ctrl.config["phones"][ios]["aliases"].append("声音")
            for strict in (False, True):
                for name in ("早安并回顾", "出门和回家", "上班和回车间"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("声音执行快捷指令" + name, require_complete=strict)
                    ctrl.execute_action.assert_called_once_with(ios, "shortcut", app=name)
                for action in ("回主页", "回桌面", "回首页", "回去", "返回键", "回到主页", "回到桌面",
                               "回到首页", "回到上一级", "回上一级", "回退", "回车", "回车键", "回车一下吧",
                               "回车键确认", "回到主屏幕", "回车两次", "回车一次", "回车两下", "回车3次",
                               "回车键按一下", "回车键确认提交", "回车提交表单"):
                    for prefix in ("声音执行快捷指令早安并", "声音打开微信并"):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(prefix + action, require_complete=strict)
                        ctrl.execute_action.assert_not_called()

                for prefix in ("声音执行快捷指令早安", "声音打开微信"):
                    for link in ("并请", "并帮我", "并且", "与", "跟", "和", "然后"):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(prefix + link + "回到主屏幕", require_complete=strict)
                        ctrl.execute_action.assert_not_called()
                for phrase in ("打开主屏", "打开主屏和副屏"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    self.assertTrue(ctrl.execute_action.called, phrase)
                    self.assertTrue(all(c.args[1] == "on" for c in ctrl.execute_action.call_args_list))

    def test_home_screen_navigation_stays_with_its_own_action(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ios = next(k for k, c in ctrl.config["phones"].items() if c["backend"] == "iphone_mirroring")
            for strict in (False, True):
                for phrase in ("打开微信并回到，主屏幕", "打开微信并回、到主屏幕", "打开微信并回到主，屏幕",
                               "打开微信回到主屏幕", "打开微信，回到主屏幕"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for phrase, expected in (
                        ("打开电视，然后iPhone回到主屏幕", [call("tv", "on"), call(ios, "home")]),
                        ("打开主屏；iPhone回到主屏幕", [call("primary", "on"), call(ios, "home")]),
                        ("本机执行快捷指令：回到主屏幕", [call("local_mac", "run_shortcut", app="回到主屏幕")])):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, expected, phrase)

    def test_navigation_is_an_independent_phone_action_or_a_whole_shortcut_name(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ios = next(k for k, c in ctrl.config["phones"].items() if c["backend"] == "iphone_mirroring")
            for strict in (False, True):
                for phrase in ("打开微信之后回到主屏幕", "打开微信以后回到主屏幕", "打开微信随后回到主屏幕",
                               "打开微信，回到主屏幕，关闭电视", "iPhone执行快捷指令早安，回到主屏幕",
                               "iPhone执行快捷指令早安回到主屏幕", "iPhone执行快捷指令早安并返回到主屏幕"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [], phrase)
                for phrase, expected in (
                        ("打开电视，然后iPhone回到主屏幕，关闭副屏",
                         [call("tv", "on"), call(ios, "home"), call("secondary", "off")]),
                        ("iPhone打开快捷指令：回到主屏幕", [call(ios, "shortcut", app="回到主屏幕")]),
                        ("本机打开快捷指令：回到主屏幕", [call("local_mac", "run_shortcut", app="回到主屏幕")])):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, expected, phrase)

    def test_navigation_can_follow_an_explicit_phone_switch_but_not_a_partial_word(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ios = next(k for k, c in ctrl.config["phones"].items() if c["backend"] == "iphone_mirroring")
            switch = call("control_target", "switch", text=ios)
            for strict in (False, True):
                for phrase in ("打开微信并回到，主屏幕", "iPhone执行快捷指令早安并回到，主屏幕",
                               "打开微信，然后回到主屏幕", "iPhone打开微信并回到主，屏幕"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, active_target=ios, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [], phrase)
                for phrase, expected in (
                        ("在iPhone上回到主屏幕", [call(ios, "home")]),
                        ("iPhone先回到主屏幕", [call(ios, "home")]),
                        ("在本机上执行快捷指令：回到主屏幕", [call("local_mac", "run_shortcut", app="回到主屏幕")]),
                        ("在iPhone上执行快捷指令：回到主屏幕清理", [call(ios, "shortcut", app="回到主屏幕清理")]),
                        ("本机执行快捷指令：回到主屏幕吧", [call("local_mac", "run_shortcut", app="回到主屏幕吧")]),
                        ("切到iPhone，然后回到主屏幕", [switch, call(ios, "home")]),
                        ("切到iPhone，然后执行快捷指令：回到主屏幕", [switch, call(ios, "shortcut", app="回到主屏幕")])):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, expected, phrase)

    def test_home_screen_shortcut_ownership_and_repeated_navigation(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ios = next(k for k, c in ctrl.config["phones"].items() if c["backend"] == "iphone_mirroring")
            apps = ctrl.config["computers"]["local_mac"].setdefault("apps", {})
            apps.update({"快捷指令回到主屏幕": "Calendar", "快捷指令：回到主屏幕": "Calendar"})
            for strict in (False, True):
                for title in ("回到主屏幕并", "回到主屏幕并回到主", "回到主屏幕后关闭电视", "回到主屏幕后打开微信"):
                    for owner in ("本机", "在iPhone上", "切到iPhone，然后"):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(owner + "执行快捷指令：" + title, require_complete=strict)
                        ctrl.execute_action.assert_not_called()
                for phrase, end in (
                        ("本机打开快捷指令回到主屏幕", call("local_mac", "open_app", app="Calendar")),
                        ("本机打开快捷指令：回到主屏幕", call("local_mac", "open_app", app="Calendar")),
                        ("本机执行快捷指令：回到主屏幕", call("local_mac", "run_shortcut", app="回到主屏幕")),
                        ("在iPhone上打开快捷指令：回到主屏幕镜像", call(ios, "shortcut", app="回到主屏幕镜像"))):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [end], phrase)
                for word, step in (("回到主屏幕", call(ios, "home")),
                                   ("打开快捷指令：回到主屏幕镜像", call(ios, "shortcut", app="回到主屏幕镜像"))):
                    ctrl.execute_action.reset_mock()
                    action = "切到iPhone，然后" + word
                    ctrl.handle_voice(action + "，然后打开微信，然后" + action, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list, [
                        call("control_target", "switch", text=ios), step, call(ios, "open_app", app="微信"), step])

    def test_reselecting_a_phone_alone_does_not_repeat_a_shortcut(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ios = next(k for k, c in ctrl.config["phones"].items() if c["backend"] == "iphone_mirroring")
            for strict in (False, True):
                action = "切到iPhone，然后执行快捷指令：回到主屏幕"
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice(action + "，然后" + action, require_complete=strict)
                self.assertEqual(ctrl.execute_action.call_args_list, [
                    call("control_target", "switch", text=ios), call(ios, "shortcut", app="回到主屏幕")])
                for prefix in ("本机先", "在本机上直接"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(prefix + "执行快捷指令：回到主屏幕吧", require_complete=strict)
                    ctrl.execute_action.assert_called_once_with("local_mac", "run_shortcut", app="回到主屏幕吧")
                for suffix in ("并且", "并回到主吧", "然后", "随后"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(action + suffix, require_complete=strict)
                    ctrl.execute_action.assert_not_called()

    def test_navigation_checks_only_its_own_trailing_boundaries(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            ios = next(k for k, c in ctrl.config["phones"].items() if c["backend"] == "iphone_mirroring")
            for strict in (False, True):
                for suffix in ("再把", "再将", "再来", "然后再把", "然后再将", "然后再来"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("本机先执行快捷指令：回到主屏幕，" + suffix, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for phrase in ("iPhone回到主屏幕，然后本机执行快捷指令：文件合并，然后",
                               "本机先执行快捷指令：回到主屏幕并，",
                               "本机先执行快捷指令：回到主屏幕并回到主吧～",
                               "本机先执行快捷指令：回到主屏幕，然后打开电视，然后再把"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for newline in ("\n", "\r\n"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("iPhone回到主屏幕" + newline, require_complete=strict)
                    ctrl.execute_action.assert_called_once_with(ios, "home")
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("iPhone回到主屏幕，然后" + newline, require_complete=strict)
                    ctrl.execute_action.assert_not_called()
                for direction in (1, -1):
                    ctrl.execute_action.reset_mock()
                    phrase = "，然后".join(["iPhone回到主屏幕", "本机执行快捷指令：文件合并"][::direction])
                    ctrl.handle_voice(phrase, require_complete=strict)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call(ios, "home"), call("local_mac", "run_shortcut", app="文件合并")][::direction])

    def test_named_mac_app_does_not_become_display_power(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for text, app in (("在远程Mac上打开日历", "Calendar"), ("请在远程Mac上打开日历吧", "Calendar"),
                              ("打开远程Mac日历", "Calendar"), ("远程Mac打开备忘录", "Notes"),
                              ("打开远程Mac上的计算器", "Calculator"), ("请在本机上打开日历", "Calendar")):
                ctrl.execute_action.reset_mock()
                self.assertTrue(ctrl.handle_voice(text, require_complete=True)["ok"], text)
                target = "local_mac" if "本机" in text else "remote_mac"
                ctrl.execute_action.assert_called_once_with(target, "open_app", app=app)
            for text in ("远程Mac关闭日历", "关闭远程Mac的日历", "关闭远程Mac日历", "关闭远程Mac上日历",
                         "在远程Mac上打开未知软件", "关闭远程Mac上的日历", "远程Mac打开日历还是备忘录",
                         "不要在远程Mac上打开日历", "在远程Mac上打开日历吗？"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice(text, require_complete=True)
                ctrl.execute_action.assert_not_called()

    def test_system_display_sleep_and_individual_output_actions_are_distinct(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for text, expected in (
                ("关闭本机所有屏幕，然后关闭竖屏", [call("local_all", "off"), call("secondary", "off")]),
                ("打开本机所有屏幕，打开竖屏", [call("local_all", "on"), call("secondary", "on")]),
                ("关闭横屏，关闭竖屏，关闭本机所有屏幕",
                 [call("primary", "off"), call("secondary", "off"), call("local_all", "off")]),
                ("打开竖屏，竖屏亮度0，打开竖屏",
                 [call("secondary", "on"), call("secondary", "brightness", value=0), call("secondary", "on")]),
                ("打开竖屏，打开本机双屏，打开竖屏",
                 [call("secondary", "on"), call("local_all", "on"), call("secondary", "on")]),
            ):
                with self.subTest(text=text):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(text, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, expected)

    def test_power_dedup_follows_effective_device_changes(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.config["custom_devices"] = {"desk_light": {"name": "台灯", "actions": {"on": {}, "off": {}}}}
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, ops in (
                ("打开电视，关闭电视，打开电视", ["on", "off", "on"]),
                ("关闭空调，打开空调，关闭空调", ["off", "on", "off"]),
                ("关闭空调，空调制冷26度，关闭空调", ["off", "cool", "off"]),
                ("空调制冷26度，关闭空调，空调制冷26度", ["cool", "off", "cool"]),
                ("关闭全部空调，打开奥克斯空调，关闭全部空调", ["off", "on", "off"]),
                ("打开奥克斯空调，关闭全部空调，打开奥克斯空调", ["on", "off", "on"]),
                ("打开台灯，关闭台灯，打开台灯", ["on", "off", "on"]),
                ("打开电视，关闭空调，打开电视", ["on", "off"]),
            ):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    self.assertEqual([c.args[1] for c in ctrl.execute_action.call_args_list], ops)

    def test_repeated_tv_request_sends_one_power_key(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as directory:
            ctrl = self._make_controller(Path(directory), lambda *_a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for op, verb in (("on", "打开"), ("off", "关闭")):
                for sep in ("，", "，然后"):
                    phrase = (verb + "电视") + sep + (verb + "电视")
                    with self.subTest(phrase=phrase):
                        ctrl.execute_action.reset_mock()
                        self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                        ctrl.execute_action.assert_called_once_with("tv", op)

    def test_mac_voice_handoff_never_executes_only_the_matched_half(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok("OK"))
            perform = Mock(return_value={"ok": True, "speech": "已操作"})
            ctrl.execute_action = perform
            for phrase in ("打开备忘录然后播放音乐", "打开备忘录，播放音乐", "打开备忘录然后把这句话提炼成三点"):
                with self.subTest(phrase=phrase):
                    result = ctrl.handle_voice(phrase, require_complete=True)
                    self.assertFalse(result["matched"])
                    self.assertTrue(result["partial"])
                    self.assertFalse(result["contains_input"])
                    self.assertEqual(result.get("can_use_home_voice", False), "播放音乐" in phrase)
                    perform.assert_not_called()
            for phrase, count in (("本机下一首", 1), ("备用手机 下一首", 1), ("打开备忘录然后打开飞书", 2),
                                  ("不要打开电视，然后打开备忘录", 1), ("不想打开电视，然后打开备忘录", 1)):
                with self.subTest(phrase=phrase):
                    perform.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    self.assertEqual(perform.call_count, count)
            self.assertEqual(perform.call_args.args[:2], ("local_mac", "open_app"))

    def test_strict_voice_questions_and_unknown_input_do_not_execute(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in ("请问打开电视是不是很费电", "解释本机下一首的快捷键", "打开飞书可以吗？",
                           "打开电视，还是打开空调", "打开电视或者关空调", "去未知软件输入付款了吗？",
                           "本机下一首和 备用手机 上一首", "本机下一首或暂停", "本机和备用手机下一首",
                           "去未知软件输入：打开电视。别忘了问他付款了吗？",
                           "去未知软件输入 打开电视。别忘了问他付款了吗？",
                           "去未知软件输入：你好，然后去备忘录输入：打开电视。",
                           "去🧰工具输入：你好，然后去备忘录输入：打开电视。",
                           "打开飞书，然后去未知软件输入：打开电视。别忘了问他付款了吗？"):
                with self.subTest(phrase=phrase):
                    reply = ctrl.handle_voice(phrase, require_complete=True)
                    self.assertFalse(reply.get("ok", False))
                    ctrl.execute_action.assert_not_called()
            for text in ("在未知软件输入付款了吗", "打开电视，还是打开空调", "打开电视或者关空调"):
                self.assertTrue(ctrl.handle_voice(text, require_complete=True)["matched"])
            ctrl.execute_action.assert_not_called()
            self.assertTrue(ctrl.handle_voice("设备在线吗", require_complete=True)["ok"])
            self.assertEqual(ctrl.execute_action.call_args_list, [call("system", "status")])

    def test_strict_voice_compound_does_not_mix_targets_or_drop_instructions(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase, expected in (
                ("本机下一首，切到 备用手机", [call("local_mac", "next"), call("control_target", "switch", text="android_secondary")]),
                ("本机下一首，打开飞书", [call("local_mac", "next"), call("local_mac", "open_app", app="Feishu")]),
                ("不要打开电视，关掉空调", [call("ac_aux", "off")]),
                ("不要打开电视，切到 备用手机", [call("control_target", "switch", text="android_secondary")]),
                ("不要打开电视，去备忘录输入：付款了吗？",
                 [call("local_mac", "app_input_text", app="Notes", text="付款了吗？")]),
            ):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, expected)
            ctrl.execute_action.reset_mock()
            for phrase, can_use_home_voice in (
                ("打开备忘录，然后别忘了播放音乐", True),
                ("打开电视，然后播放音乐", False),
                ("主力手机 下一首，然后播放音乐", False),
            ):
                with self.subTest(phrase=phrase):
                    reply = ctrl.handle_voice(phrase, require_complete=True)
                    self.assertFalse(reply["matched"])
                    self.assertTrue(reply["partial"])
                    self.assertEqual(reply.get("can_use_home_voice", False), can_use_home_voice)
                    ctrl.execute_action.assert_not_called()

    def test_voice_declines_scope_and_committed_input_destination(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in (
                "别把空调关掉", "别在 主力手机 上打开微信", "先别给我关闭电视", "不要播放音乐，",
                "暂时不要去备忘录输入：打开电视。打开空调", "主力手机别输入：打开电视。关掉空调",
                "把电视别打开，然后切到备用手机",
            ):
                with self.subTest(phrase=phrase):
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["matched"])
                    ctrl.execute_action.assert_not_called()
            self.assertTrue(ctrl.handle_voice("别把电视打开，关掉空调", require_complete=True)["ok"])
            ctrl.execute_action.assert_called_once_with("ac_aux", "off")
            for separator in ("，然后", "，", "接着", "。然后"):
                with self.subTest(separator=separator):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(f"切换到 主力手机{separator}输入：hello", require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, [
                        call("control_target", "switch", text="android_primary"), call("android_primary", "input_text", text="hello")
                    ])
            ctrl.execute_action.reset_mock(return_value=True)
            ctrl.execute_action.return_value = {"ok": False, "speech": "未切换"}
            reply = ctrl.handle_voice("切到主力手机，然后输入：这段不能发送", require_complete=True)
            self.assertFalse(reply["ok"])
            self.assertEqual(reply["count"], 1)
            self.assertIn("后续操作没有执行", reply["spoken"])
            ctrl.execute_action.assert_called_once_with("control_target", "switch", text="android_primary")

    def test_voice_negation_owns_repeat_marker_across_pauses(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in (
                "不要再打开电视", "别再打开电视", "不要再给我打开电视", "请别再打开电视",
                "请别再把电视打开", "不要，再打开电视", "不要、再给我打开电视", "请别再，打开电视",
                "不要说，再打开电视", "电视别再打开", "不要再关掉空调", "不许再打开电视",
                "不要再输入：打开电视。再关闭空调",
            ):
                for strict in (False, True):
                    with self.subTest(phrase=phrase, strict=strict):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(phrase, require_complete=strict)
                        ctrl.execute_action.assert_not_called()
            for phrase in ("不要打开电视，关掉空调", "别再打开电视，关掉空调",
                           "请别再把电视打开，然后关掉空调", "不要，再打开电视，关掉空调"):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    ctrl.execute_action.assert_called_once_with("ac_aux", "off")
            ctrl.execute_action.reset_mock()
            self.assertTrue(ctrl.handle_voice("先关闭电视再打开电视", require_complete=True)["ok"])
            self.assertEqual(ctrl.execute_action.call_args_list, [call("tv", "off"), call("tv", "on")])

    def test_voice_input_without_colon_keeps_later_actions_in_the_body(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for separator in ("然后", "，然后", "再", "；", "！接着", "。然后", "以后再"):
                with self.subTest(separator=separator):
                    ctrl.execute_action.reset_mock()
                    body = "打开电视。再切到 备用手机，然后关闭空调？"
                    self.assertTrue(ctrl.handle_voice(f"切到主力手机{separator}输入{body}", require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, [
                        call("control_target", "switch", text="android_primary"), call("android_primary", "input_text", text=body),
                    ])
            for phrase in ("切到未知手机然后输入打开电视", "陌生应用输入打开电视", "切到主力手机然后输入",
                           "打开电视，然后输入打开空调"):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    result = ctrl.handle_voice(phrase, require_complete=True)
                    self.assertFalse(result["ok"])
                    ctrl.execute_action.assert_not_called()
            ctrl.execute_action.reset_mock()
            self.assertTrue(ctrl.handle_voice("打开备忘录然后输入别开电视。再关闭空调", require_complete=True)["ok"])
            ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text", app="Notes", text="别开电视。再关闭空调")
            ctrl.execute_action.reset_mock()
            ctrl.handle_voice("打开系统设置里的输入源", require_complete=True)
            self.assertFalse(any(entry.args[1] in ("input_text", "app_input_text")
                                 for entry in ctrl.execute_action.call_args_list))

    def test_voice_rejected_prefix_blocks_following_input_and_keeps_valid_body_literal(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for tone in ("，", ":", "：", " "):
                for target in ("去备忘录", "在主力手机"):
                    phrase = f"去🧰工具输入{tone}今天开会，然后{target}输入：测试"
                    with self.subTest(phrase=phrase):
                        self.assertFalse(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                        ctrl.execute_action.assert_not_called()
            for phrase in (
                "打开电视，或者关掉空调，然后去备忘录输入：你好",
                "打开电视，还是关闭空调，然后在主力手机输入：你好",
                "下一首或暂停，然后在主力手机输入：你好",
                "请问打开电视是否合适，然后去备忘录输入：你好",
                "切到主力手机，然后去备忘录输入：你好",
                "打开备忘录，然后在电视上输入：不能写到备忘录",
            ):
                with self.subTest(phrase=phrase):
                    self.assertFalse(ctrl.handle_voice(phrase, require_complete=True)["ok"])
                    ctrl.execute_action.assert_not_called()
            self.assertFalse(ctrl.handle_voice("打开电视，或者关闭空调，然后在主力手机输入：你好")["ok"])
            ctrl.execute_action.assert_not_called()
            body = "打开电视，或者关掉空调。然后去其他应用输入：这句也是正文。"
            self.assertTrue(ctrl.handle_voice("去备忘录输入：" + body, require_complete=True)["ok"])
            ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text", app="Notes", text=body)

    def test_voice_questions_and_music_fallback_survive_end_punctuation(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in ("请问打开电视还是打开空调更省电？", "解释本机下一首和备用手机上一首的快捷键",
                           "打开备忘录然后播放音乐？", "请问怎么在备忘录输入：打开电视"):
                with self.subTest(phrase=phrase):
                    self.assertEqual(ctrl.handle_voice(phrase, require_complete=True), {"matched": False, "question": True})
            for punctuation in ("", "。", "！", ".", "!"):
                with self.subTest(punctuation=punctuation):
                    result = ctrl.handle_voice("打开备忘录，然后播放音乐" + punctuation, require_complete=True)
                    self.assertTrue(result["can_use_home_voice"])
            ctrl.execute_action.assert_not_called()

    def test_first_input_verb_owns_body_even_with_other_device_and_input_words(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for separator in ("：", ":", " ", ""):
                for connective in ("然后", "，然后", "再"):
                    with self.subTest(separator=separator, connective=connective):
                        ctrl.execute_action.reset_mock()
                        body = "hello，然后在备用手机输入abc。然后打开电视"
                        utterance = f"切到主力手机{connective}输入{separator}{body}"
                        self.assertTrue(ctrl.handle_voice(utterance, require_complete=True)["ok"])
                        self.assertEqual(ctrl.execute_action.call_args_list, [
                            call("control_target", "switch", text="android_primary"), call("android_primary", "input_text", text=body),
                        ])
            for prefix, expected in (
                ("去备忘录写下：", []),
                ("打开飞书，然后去备忘录写下：", [call("local_mac", "open_app", app="Feishu")]),
            ):
                with self.subTest(prefix=prefix):
                    ctrl.execute_action.reset_mock()
                    body = "开电视，然后去微信写下内容，最后在备用手机输入：abc"
                    self.assertTrue(ctrl.handle_voice(prefix + body, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     expected + [call("local_mac", "app_input_text", app="Notes", text=body)])
            ctrl.execute_action.reset_mock()
            self.assertFalse(ctrl.handle_voice("切到主力手机然后输入：", require_complete=True)["ok"])
            ctrl.execute_action.assert_not_called()

    def test_voice_input_body_prefixes_and_permission_questions(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for body in ("设备状态：电视已打开", "接口已关闭空调", "源正在打开电视", "框内打开电视", "方式：关闭空调"):
                for address in ("去备忘录输入", "打开备忘录然后输入"):
                    with self.subTest(body=body, address=address):
                        ctrl.execute_action.reset_mock()
                        self.assertTrue(ctrl.handle_voice(address + body, require_complete=True)["ok"])
                        ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text", app="Notes", text=body)
            ctrl.execute_action.reset_mock()
            for question in (
                "去备忘录输入行不行？", "切到主力手机然后输入可以吗？", "去备忘录输入你好，还是去微信输入你好？",
                "去备忘录还是在微信输入：你好", "去备忘录输入你好还是在微信输入你好",
                "打开飞书，然后切到主力手机再输入能不能？", "陌生软件输入设备状态：打开电视",
            ):
                with self.subTest(question=question):
                    self.assertFalse(ctrl.handle_voice(question, require_complete=True).get("ok", False))
                    ctrl.execute_action.assert_not_called()
            body = "行不行？还是去微信输入你好？"
            self.assertTrue(ctrl.handle_voice("去备忘录输入：" + body, require_complete=True)["ok"])
            self.assertEqual(ctrl.execute_action.call_args_list, [call("local_mac", "app_input_text", app="Notes", text=body)])

    def test_voice_refusal_only_closes_after_a_complete_action(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for text in ("别再打开电视", "不要再打开电视", "不要做一下再打开电视",
                         "不要考虑打开电视再关闭空调", "不要说打开电视再关闭空调"):
                with self.subTest(text=text):
                    ctrl.handle_voice(text, require_complete=True)
                    ctrl.execute_action.assert_not_called()
            for text, expected in (
                ("不要打开电视再关闭空调", call("ac_aux", "off")),
                ("不要打开电视再切到主力手机", call("control_target", "switch", text="android_primary")),
                ("别关掉空调再打开电视", call("tv", "on")),
                ("不要把电视打开再关闭空调", call("ac_aux", "off")),
            ):
                with self.subTest(text=text):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(text, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list, [expected])

    def test_unresolved_field_never_falls_back_to_a_typing_verb(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for start in ("去备忘录", "在主力手机", "切到主力手机然后", "打开备忘录然后"):
                for position in ("", "里", "里面", "中", "内", "上"):
                    for action in ("不要输入你好", "别写入：你好", "请不要再输入", "按回车", "按一下退格键",
                                   "长按然后粘贴", "插入图片", "输入什么？", "输入什么内容", "写下什么？",
                                   "输入哪个密码？", "再输入哪一个？", "输入什么字呀", "然后输入什么东西呢？",
                                   "输入什么比较好？", "输入哪几个字？", "输入什么合适？"):
                        phrase = start + "输入框" + position + action
                        with self.subTest(phrase=phrase):
                            ctrl.execute_action.reset_mock()
                            ctrl.handle_voice(phrase, require_complete=True)
                            ctrl.execute_action.assert_not_called()
            for start in ("在主力手机", "去备忘录", "切到主力手机然后", "打开备忘录然后"):
                for field_tail in ("选中全部文字", "选中", "选择第一行", "里写着什么？", "里写着哪些字",
                                   "内打开键盘？", "内打开键盘吗", "里显示着什么？", "内文字是什么？",
                                   "里打开键盘", "内文字全部选中", "里内容清空",
                                   "里文字选取第一行", "里内容全部删掉", "内文字按一下退格键",
                                   "里文本移动到末尾", "内文字撤销重做", "中的文字全部移除",
                                   "内关闭应用", "内关闭电视", "里关闭软件", "中关闭空调", "里显示着啥？",
                                   "内打开应用", "里打开空调", "上打开软件",
                                   "里写着你好，帮我删掉", "里写着你好然后删掉", "里写着你好请清空",
                                   "里写着你好帮我换成再见", "里印着姓名，选中它", "里写着你好删掉",
                                   "里显示着电量吗？", "里显示着设备状态吗", "里写着电量？", "里写着前台应用呢",
                                   "里写着电量，怎么办", "中显示着设备在线，清空", "里面写着你好再按回车",
                                   "里输入哪一项：第一项吗？", "里输入哪一项：第一项吗", "里输入哪一项：第一项？",
                                   "里输入哪几项：选前两个呢？", "里输入谁：选我行不行？",
                                   "里输入哪一项？", "输入哪几项", "里面输入哪一栏", "里输入哪个选项？",
                                   "中输入哪种信息", "里输入什么型号？", "里应该输入什么？"):
                    phrase = start + "输入框" + field_tail
                    with self.subTest(phrase=phrase):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(phrase, require_complete=True)
                        ctrl.execute_action.assert_not_called()
            for body in ("如何写好代码：入门指南", "谁是卧底：游戏规则", "什么是测试: 原理和案例"):
                for start, write in (("去备忘录", call("local_mac", "app_input_text", app="Notes", text=body)),
                                     ("在主力手机", call("android_primary", "input_text", text=body))):
                    with self.subTest(phrase=start + body):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(start + "输入框里输入" + body, require_complete=True)
                        self.assertEqual(ctrl.execute_action.call_args_list, [write])
            for body in ("框选工具：快捷键", "框选范围：左上角", "框选工具怎么用？", "框架如何选择？",
                         "框图：输入设备", "框里写着关闭电视", "框外留白", "框格对齐", "框内文字",
                         "框内文字：这是正文", "框选区域", "框线粗细", "框外边距",
                         "框里写着你好", "框内文字颜色", "框内字体大小", "框中显示着欢迎回来", "框里印着演示",
                         "框里写着再见", "框中显示着请稍候"):
                for start, write in (("去备忘录输入", call("local_mac", "app_input_text", app="Notes", text=body)),
                                     ("在主力手机输入", call("android_primary", "input_text", text=body))):
                    with self.subTest(phrase=start + body):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(start + body, require_complete=True)
                        self.assertEqual(ctrl.execute_action.call_args_list, [write])
            for body in ("什么？", "哪个密码？", "什么内容", "不要输入你好", "按回车",
                         "哪一项？", "哪几项", "框里写着什么？", "框选中全部文字", "哪一项：第一项吗？",
                         "框里写着你好，帮我删掉", "框里显示着电量吗？"):
                ctrl.execute_action.reset_mock()
                ctrl.handle_voice("切到主力手机然后输入框里输入：" + body, require_complete=True)
                self.assertEqual(ctrl.execute_action.call_args_list,
                                 [call("control_target", "switch", text="android_primary"), call("android_primary", "input_text", text=body)])

    def test_caption_is_a_single_statement_not_an_edit_request_or_status_question(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for prefix, pre, write in (
                ("在主力手机输入", [], lambda s: call("android_primary", "input_text", text=s)),
                ("切到主力手机然后输入", [call("control_target", "switch", text="android_primary")],
                 lambda s: call("android_primary", "input_text", text=s)),
                ("去备忘录输入", [], lambda s: call("local_mac", "app_input_text", app="Notes", text=s)),
            ):
                for body in ("框里写着你好把它删了", "框里写着你好把它改为再见", "框里写着你好将其换为明天",
                             "框里写着你好\n按回车", "框里写着你好，按回车", "框里写着你好改为再见",
                             "框里写着你好，改为再见", "框里写着你好删了吧", "框里写着你好，把这些字擦掉",
                             "框里写着你好，请按回车", "框里写着请按回车，然后全部删掉",
                             "框里写着你好，先删一行", "框里写着你好，先按空格", "框里写着你好，先切到备用手机",
                             "框里写着你好先删一行", "框里写着你好先向下滑动",
                             "框里写着你好，然后把字加粗", "框里写着你好然后将字加粗",
                             "框里写着你好再把字加粗", "框里写着你好再将字加粗",
                             "框里写着你好，先帮我把字加粗", "框里写着你好，先将字加粗",
                             "框里写着你好，再把手册标题加粗", "框里写着你好，再将来访者姓名加粗",
                             "框里写着你好，然后把手册标题设为斜体", "框里写着你好，将来访者姓名加下划线",
                             "框里写着你好，先把手册标题居中", "框里写着你好再将来访者姓名标红",
                             "框里写着你好，再把手册标题加边框", "框里写着你好，再将来访者姓名打码",
                             "框里写着你好，先把手稿正文分两栏", "框里写着你好，将来宾的姓名隐藏",
                             "框里写着你好，把手机号码遮住", "框里写着你好，再将来电记录导出",
                             "框里写着你好，把手环设为红色", "框里写着你好，把手部照片设为封面",
                             "框里写着你好，把手链变成金色", "框里写着你好，将来年预算设为十万元",
                             "框里写着你好，把握手的力度调大", "框里写着你好，将来往记录脱敏",
                             "框里写着你好，将军服照片打码", "框里写着你好，再把手套图片裁成正方形",
                             "框里写着你好，将来会议的标题加粗", "框里写着你好，把握手照片设为今天",
                             "框里写着你好，将来访申请改成明天", "框里写着你好，将来信主题设为紧急",
                             "框里写着你好，把握手照片重命名为未来", "框里写着你好，把握手照片放到今天",
                             "框里写着你好，把握手照片归档到现在", "框里写着你好，把握力数据归到昨天",
                             "框里写着你好，先把手变成红色", "框里写着你好，再把手变成红色了",
                             "框里写着你好，把手变成红色", "框里写着你好再把手变成红色了",
                             "框里写着你好，并且把手变成红色了", "框里写着你好，然后请把手变成红色了",
                             "框里写着你好，随后再把手变成红色了", "框里写着你好接下来把手变成红色了",
                             "框里写着你好之后把手变红了", "框里写着你好先把手变成红色了",
                             "框里写着你好！顺便把手变蓝了", "框里写着你好，同时把手变成了红色",
                             "框里写着先把手变成红色", "框里写着先把手变成蓝色了",
                             "框里写着先把手变红了", "框里写着先把手册标题加粗",
                             "框里写着这扇门，随后把手变得冰凉再删除",
                             "框里写着你好，先把手变得更红一点吧", "框里写着你好，先把手变得更大一点",
                             "框里写着先把手变得更大一点", "框里写着你好，再把手变得更亮一些",
                             "框里写着你好，随后把手变得很烫一点吧", "框里写着你好，然后把手变得冰凉再大一些",
                             "框里写着你好，再把手变得亮点儿", "框里写着你好，然后把手变得更大",
                             "框里写着你好，先把手变得更红", "框里写着先把手变得亮一些",
                             "框里写着你好，随后把手变得大一号吧", "框里写着你好，把手变得更红一点吧",
                             "框里写着你好，先把手变得通红", "框里写着先把手变得通红",
                             "框里写着你好，再把手变得亮一点啊", "框里写着你好，然后把手变得大一圈哦",
                             "框里写着你好，然后把手变得红一点就可以", "框里写着你好，然后把手变得更红一点就行了",
                             "框里写着你好，随后把手变得亮一点再保存", "框里写着你好，然后把手变得红一点再提交",
                             "框里写着你好，随后把手变得更亮了再保存", "框里写着你好，先把手变得更红就好了",
                             "框里写着你好，先把手变得红一点可以了", "框里写着你好，然后把手变得大一点保存到相册",
                             "框里写着这扇门，先把手变得更亮了，然后保存", "框里写着这扇门，先把手变得更亮了随后提交",
                             "框里写着这扇门，先把手变得更亮了，再保存", "框里写着这扇门，先把手变得更亮了然后保存到相册",
                             "框里写着这扇门，先把手变得更亮了，随后提交", "框里写着这扇门，先把手变得更亮了再保存",
                             "框里写着这扇门，先把手变得更亮了，最后应用到全部", "框里写着这扇门，先把手变得更亮了然后应用到全部",
                             "框里写着你好，随后把手变得红一点呀", "框里写着你好，随后把手变得更红一点就行了呀",
                             "框里写着这扇门，先把手变得更亮了，然后马上保存", "框里写着这扇门，先把手变得更亮了，然后立刻提交",
                             "框里写着这扇门，先把手变得更亮了，然后请你保存", "框里写着这扇门，先把手变得更亮了，然后马上应用到全部",
                             "框里写着这扇门，先把手变得更亮了，然后请你应用到全部", "框里写着你好，接着请你立即保存到相册",
                             "框里写着你好，再把手变得稍微有点透明", "框里写着你好，再把手变得一点点红",
                             "框里写着你好，请你马上提交表单", "框里写着你好，接着赶快保存一下",
                             "框里写着表单，提交日期为明天按空格键", "框里写着表单，提交日期为明天把标题加粗",
                             "框里写着表单，保存路径为桌面按空格", "框里写着表单，应用到了全部按空格",
                             "框里写着表单，保存到了相册按空格", "框里写着表单，提交到了服务器按空格",
                             "框里写着你好，然后马上把手变得一点点红", "框里写着你好，然后立刻把手变得稍微有点透明",
                             "框里写着你好，然后马上把手变得通红", "框里写着你好，马上应用到全部",
                             "框里写着表单，保存路径为桌面点返回", "框里写着表单，提交时间是下午三点直接导出",
                             "框里写着表单，提交日期为明天下午按空格", "框里写着状态，保存进度为百分之八十按空格",
                             "框里写着表单，保存路径为桌面/项目按空格", "框里写着设置，应用到了全部文档按空格",
                             "框里写着表单，保存路径为桌面/项目/资料把标题加粗", "框里写着状态，保存进度为百分之八十提交",
                             "框里写着这扇门，随后就马上把手变得通红", "框里写着这扇门，随后就立刻把手变得冰凉",
                             "框里写着你好，就把手变得透明按空格键", "框里写着你好，随后就把手变得透明按空格键",
                             "框里写着你好，随后就把手变得冰凉按空格", "框里写着你好，就把手变得有点烫敲回车",
                             "框里写着你好，随后就把手变得冰凉把标题加粗", "框里写着你好，就把手变得透明按空格键了",
                             "框里写着你好，随后就把手变得透明按两下空格键了", "框里写着你好，随后就把手变得透明按住空格键了",
                             "框里写着你好，随后就把手变得透明按三次回车了", "框里写着你好，随后就把手变得透明敲两下退格键了",
                             "框里写着你好，随后就把手变得透明长按空格键了", "框里写着你好，随后就把手变得透明按住返回键了",
                             "框里写着你好，随后就把手变得透明按键盘上的A键了", "框里写着你好，随后就把手变得透明按键盘上的F1键了",
                             "框里写着你好，随后就把手变得透明按键盘上那个空格键了", "框里写着你好，随后就把手变得透明敲键盘上的A键了",
                             "框里写着你好，随后就把手变得透明按住键盘左边的功能键了",
                             "框里写着智能门锁，随后就把手变得一按键盘就亮了按键盘上的A键了",
                             "框里写着智能门锁，随后就把手变得一敲键盘就会亮了按住空格键了",
                             "框里写着智能门锁，随后就把手变得一按键盘就按两下回车了",
                             "框里写着你好然后向下滑动", "框里写着你好，同时关闭电视", "框里写着你好并且打开日历",
                             "框里写着你好，先往上滚动", "框里写着你好顺便切换到备用手机", "框里写着你好，先把音量调大",
                             "框里写着你好，先按一下空格键", "框里写着你好，麻烦先删除文字",
                             "框里显示着电量是否充足", "框里显示着电量是否充足？", "框里显示着电量是不是满了",
                             "框里显示着当前应用是否正确", "框里写着前台应用是不是微信？"):
                    with self.subTest(phrase=prefix + body):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(prefix + body, require_complete=True)
                        ctrl.execute_action.assert_not_called()
                for body in ("框里写着你好，世界", "框里写着你好！世界", "框里写着你好, world!", "框里写着请按回车",
                             "框里写着请按下回车键", "框里写着请稍候", "框里写着关闭电视",
                             "框里写着你好，将来见", "框里写着这次没成功，再把握一次机会",
                             "框里写着继续努力再把握机会", "框里写着这次见面，再将来相聚",
                             "框里写着这扇门，把手坏了", "框里写着历史人物，将军凯旋",
                             "框里写着这扇门，把手变成红色了", "框里写着历史人物，将军调整了战术",
                             "框里写着努力学习，把握变化的机会", "框里写着理想，将来变成现实",
                             "框里写着你好，把握手中的机会", "框里写着你好，把握手里的机会",
                             "框里写着你好，将来往更高处走", "框里写着日记，将来会更好",
                             "框里写着这扇门，把手松了", "框里写着历史人物，将军回来了",
                             "框里写着你好，将来见面", "框里写着历史人物，将军上马",
                             "框里写着这扇门，把手脏了", "框里写着努力学习，把握机会吧",
                             "框里写着继续努力，把握好每一次机会", "框里写着继续努力，把握手中的每一次机会",
                             "框里写着此刻，把握当下！", "框里写着这扇门，把手已经变成了蓝色",
                             "框里写着这扇门，把手变红了", "框里写着这扇门，把手变蓝了",
                             "框里写着继续努力，把握每一次学习机会", "框里写着继续努力，再把握一次实践机会",
                             "框里写着这扇门！把手变红了", "框里写着继续努力，再把握每一次交流机会",
                             "框里写着这扇门，随后把手变得冰凉", "框里写着这扇门，然后把手变得很烫了",
                             "框里写着先把握机会", "框里写着先生您好", "框里写着先进技术",
                             "框里写着这扇门，随后把手变得温暖了", "框里写着这扇门，然后把手变得十分光滑",
                             "框里写着这扇门，随后把手变得更凉了", "框里写着这扇门，随后把手变得很松了",
                             "框里写着这扇门，随后把手变得又冷又硬", "框里写着这扇门，随后把手变得冰凉刺骨",
                             "框里写着这扇门，随后把手变得越来越凉", "框里写着这扇门，随后把手变得越来越粗糙",
                             "框里写着这扇门，随后把手变得有点烫", "框里写着这扇门，随后把手变得有些湿滑",
                             "框里写着这扇门，随后把手变得更亮了一些",
                             "框里写着这扇门，先把手变得很烫了，然后把手变得冰凉", "框里写着这扇门，先把手变得更亮了",
                             "框里写着这扇门，先把手变得更亮了一点", "框里写着这扇门，随后把手变得凉一点了",
                             "框里写着这扇门，随后把手变得有一点湿滑", "框里写着这扇门先把手变得很烫了",
                             "框里写着这扇门，随后把手变得一点点发烫", "框里写着这扇门，随后把手变得稍微有点烫了",
                             "框里写着这扇门，随后把手变得更亮了一些呀", "框里写着这扇门，随后把手变得更亮了啊",
                             "框里写着这扇门，随后把手变得略微有些凉了", "框里写着这扇门，随后把手变得有点儿暖了",
                             "框里写着状态，保存成功", "框里写着状态，提交完成",
                             "框里写着表单，提交日期为明天", "框里写着状态，保存失败了哦",
                             "框里写着设置，应用到了全部", "框里写着表单，提交时间是下午三点",
                             "框里写着状态，保存成功啦", "框里写着这扇门，再把手变得更亮了",
                             "框里写着状态，现在保存成功了", "框里写着状态，现在提交完成了",
                             "框里写着我，你，他", "框里写着慢，快", "框里写着称呼，您",
                             "框里写着表单，保存路径为桌面", "框里写着设置，保存到了相册",
                             "框里写着设置，提交到了服务器", "框里写着表单，提交日期为下周一",
                             "框里写着表单，提交时间是明天下午三点半", "框里写着表单，提交日期为十二月三十一日",
                             "框里写着表单，提交日期为明天下午", "框里写着状态，保存进度为百分之八十",
                             "框里写着表单，保存路径为桌面/项目", "框里写着设置，应用到了全部文档",
                             "框里写着表单，保存路径为桌面/项目/资料", "框里写着表单，提交日期为下周一上午",
                             "框里写着这扇门，随后就把手变得冰凉", "框里写着这扇门，随后就把手变得有点烫",
                             "框里写着这扇门，随后就把手变得越来越凉", "框里写着这扇门，随后就把手变得又冷又硬",
                             "框里写着这扇门，随后就把手变得更亮了", "框里写着这扇门，随后就把手变得很烫了",
                             "框里写着这扇门，随后就把手变得有点点烫", "框里写着这扇门，随后就把手变得稍稍有点烫",
                             "框里写着这扇门，随后就把手变得冰凉哈", "框里写着这扇门，随后就把手变得略微有些湿滑呀",
                             "框里写着这扇门，随后就把手变得像按键一样光滑了", "框里写着这扇门，随后就把手变得像按钮一样光滑了",
                             "框里写着智能门锁，随后就把手变得一按键盘就亮了", "框里写着智能门锁，随后就把手变得一敲键盘就会亮了"):
                    with self.subTest(phrase=prefix + body):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(prefix + body, require_complete=True)
                        self.assertEqual(ctrl.execute_action.call_args_list, pre + [write(body)])
                for body in ("框里写着你好把它删了", "框里写着你好\n按回车", "框里显示着电量是否充足",
                             "框里写着你好，把手环设为红色", "框里写着你好，将来年预算设为十万元",
                             "框里写着你好，把握手照片重命名为未来", "框里写着你好，先把手变成红色",
                             "框里写着你好，并且把手变成红色了", "框里写着你好，然后请把手变成红色了",
                             "框里写着先把手变成红色", "框里写着先把手册标题加粗",
                             "框里写着你好，先把手变得更红一点吧", "框里写着你好，先把手变得更大一点",
                             "框里写着你好，先按空格", "框里写着你好然后向下滑动", "框里写着你好，同时关闭电视",
                             "框里写着你好，然后把字加粗", "框里写着你好然后将字加粗",
                             "框里写着你好再把字加粗", "框里写着你好再将字加粗"):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(prefix + "：" + body, require_complete=True)
                    self.assertEqual(ctrl.execute_action.call_args_list, pre + [write(body)])

    def test_field_is_indivisible_before_a_writer_and_a_target(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for start, target in (("在主力手机", "android_primary"), ("打开备忘录然后", "Notes"), ("去备忘录", "Notes")):
                for bridge in ("", "里", "里再", "再", "然后", "，然后", "中", "里面"):
                    for body in ("", "可以吗？", "明天去备用手机输入：测试"):
                        phrase = start + "输入框" + bridge + "输入：" + body
                        with self.subTest(phrase=phrase):
                            ctrl.execute_action.reset_mock()
                            ctrl.handle_voice(phrase, require_complete=True)
                            write = (call("android_primary", "input_text", text=body) if target == "android_primary" else
                                     call("local_mac", "app_input_text", app=target, text=body))
                            self.assertEqual(ctrl.execute_action.call_args_list, [write] if body else [])
            for start, app in (("去备忘录", "Notes"), ("打开备忘录然后", "Notes"), ("在微信", "WeChat")):
                for verb in ("写下", "填入", "写入", "打字", "发送"):
                    phrase = start + "输入框" + verb + "：你好"
                    with self.subTest(phrase=phrase):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(phrase, require_complete=True)
                        self.assertEqual(ctrl.execute_action.call_args_list,
                                         [call("local_mac", "app_input_text", app=app, text="你好")])
            for start in ("在主力手机", "去备忘录", "切到主力手机然后"):
                for noun in ("输入法的快捷键是什么？", "输入框的内容是什么？", "输入设备的型号是什么？",
                             "输入源的名称是什么", "输入方式的区别在哪？", "输入接口的速度如何？",
                             "输入框打开电视", "输入框里粘贴：你好", "输入框再输入：",
                             "输入框里可以输入吗？", "输入框中点击：你好", "输入框里点按下一步"):
                    with self.subTest(phrase=start + noun):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(start + noun, require_complete=True)
                        ctrl.execute_action.assert_not_called()

    def test_short_refusal_with_room_and_fleet_aliases(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for name in ("客厅空调", "书房空调", "全部空调", "所有空调", "主力手机屏幕", "副屏"):
                for verb in ("开", "关"):
                    for end in ("", "时", "的时候呢"):
                        with self.subTest(name=name, verb=verb, end=end):
                            ctrl.execute_action.reset_mock()
                            ctrl.handle_voice("不要" + verb + name + end + "再打开电视", require_complete=True)
                            self.assertEqual(ctrl.execute_action.call_args_list, [] if end else [call("tv", "on")])

    def test_remote_field_scope_and_noun_boundaries(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for start, expected in (
                ("在主力手机", []),
                ("切到主力手机然后", [call("control_target", "switch", text="android_primary")]),
            ):
                for body in ("可以吗？", "输入法怎么切换？", "今天天气如何？", "甲，然后在备用手机输入：乙"):
                    with self.subTest(start=start, body=body):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(start + "输入框输入：" + body, require_complete=True)
                        self.assertEqual(ctrl.execute_action.call_args_list,
                                         expected + [call("android_primary", "input_text", text=body)])
            for phrase in ("在主力手机输入法好用吗？", "切到主力手机然后输入法切换不了怎么办",
                           "去备忘录输入法的设置在哪？", "在主力手机输入框输入："):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=True)
                    ctrl.execute_action.assert_not_called()
            for body in ("法律常识是什么？", "方式：如何关闭电视？", "法律怎么规定的？",
                         "法国在哪里？", "设备状态：电视已打开", "设备清单怎么做？"):
                with self.subTest(body=body):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("去备忘录输入" + body, require_complete=True)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("local_mac", "app_input_text", app="Notes", text=body)])

    def test_refused_device_alias_and_conditional_source(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in ("不要打开电视的时候呢，电视切换输入源", "不要打开电视时啊，然后电视切换输入源",
                           "不要打开电视的时候呀，再电视切换输入源", "别打开电视时吧，再关空调"):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=True)
                    ctrl.execute_action.assert_not_called()
            for name in ("客厅空调", "书房空调", "全部空调", "所有空调", "主力手机屏幕", "副屏"):
                with self.subTest(name=name):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("不要关闭" + name + "再打开电视", require_complete=True)
                    self.assertEqual(ctrl.execute_action.call_args_list, [call("tv", "on")])
            for end in ("。", ".", "!", "！"):
                with self.subTest(end=end):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice("关闭空调，然后电视切换输入源" + end, require_complete=True)
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("ac_aux", "off"), call("tv", "source")])

    def test_input_nouns_and_fields_are_not_the_typing_verb(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for target in ("去备忘录", "切到主力手机然后", "在主力手机"):
                for noun in ("输入法", "输入框", "输入源", "输入设备", "输入方式", "输入接口"):
                    ctrl.execute_action.reset_mock()
                    text = target + noun + "怎么切换？"
                    with self.subTest(text=text):
                        ctrl.handle_voice(text, require_complete=True)
                        ctrl.execute_action.assert_not_called()
            ctrl.execute_action.reset_mock()
            ctrl.handle_voice("去备忘录输入法律常识", require_complete=True)
            self.assertEqual(ctrl.execute_action.call_args_list,
                             [call("local_mac", "app_input_text", app="Notes", text="法律常识")])
            for body in ("行不行？", "电视切换输入源，然后关空调", "输入法怎么切换？"):
                for phrase in ("去备忘录输入框输入：", "去备忘录输入："):
                    ctrl.execute_action.reset_mock()
                    self.assertTrue(ctrl.handle_voice(phrase + body, require_complete=True)["ok"])
                    self.assertEqual(ctrl.execute_action.call_args_list,
                                     [call("local_mac", "app_input_text", app="Notes", text=body)])

    def test_tv_source_in_commands_and_unfinished_negative_conditions(self):
        from unittest.mock import Mock, call
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok())
            ctrl.execute_action = Mock(return_value={"ok": True})
            for phrase in ("不要打开电视时再关闭空调", "别关掉空调的时候再打开电视",
                           "不要打开电视时，再关闭空调", "不要打开电视前再切到主力手机",
                           "不要把电视打开一半再关闭空调", "别切到主力手机的时候再打开电视"):
                with self.subTest(phrase=phrase):
                    ctrl.execute_action.reset_mock()
                    ctrl.handle_voice(phrase, require_complete=True)
                    ctrl.execute_action.assert_not_called()
            ctrl.execute_action.reset_mock()
            ctrl.handle_voice("不要播放音乐再关闭空调", require_complete=True)
            self.assertEqual(ctrl.execute_action.call_args_list, [call("ac_aux", "off")])
            for command in ("电视切换输入源", "切换电视输入源", "电视切换到输入源"):
                for phrase, expected in (
                    (command, [call("tv", "source")]),
                    (command + "，然后关闭空调", [call("tv", "source"), call("ac_aux", "off")]),
                    ("关闭空调，然后" + command, [call("ac_aux", "off"), call("tv", "source")]),
                ):
                    with self.subTest(phrase=phrase):
                        ctrl.execute_action.reset_mock()
                        ctrl.handle_voice(phrase, require_complete=True)
                        self.assertEqual(ctrl.execute_action.call_args_list, expected)

    def test_voice_input_feedback_keeps_private_text_out_of_speech(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok("OK"))
            text = "付款了吗？"
            ctrl.execute_action = Mock(return_value={"ok": True, "speech": "已写入：" + text})
            res = ctrl.handle_voice("去备忘录输入：" + text, require_complete=True)
            self.assertTrue(res["ok"])
            self.assertIn(text, res["speech"])
            self.assertNotIn(text, res["spoken"])
            ctrl.execute_action.assert_called_once_with("local_mac", "app_input_text", app="Notes", text=text)

    def test_cross_app_voice_input_parsing_and_negatives(self):
        with tempfile.TemporaryDirectory() as td:
            ctrl = self._make_controller(Path(td), lambda _a, **_k: _ok("OK"))

            self.assertEqual(
                ctrl.parse_voice_commands("去备忘录输入明天上午十点开会"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "明天上午十点开会"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("打开备忘录新建一条输入买牛奶"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "买牛奶", "field": "new"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("在备忘录里写下今天的工作总结"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "今天的工作总结"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("去微信输入我在路上了"),
                [("local_mac", "app_input_text", {"app": "WeChat", "text": "我在路上了"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("去 Chrome 地址栏输入 github.com"),
                [("local_mac", "app_input_text", {"app": "Google Chrome", "text": "github.com", "field": "address"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("去 Safari 搜索 Claude Code"),
                [("local_mac", "app_input_text", {"app": "Safari", "text": "Claude Code", "submit": True})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("打开备忘录，然后输入今天开会"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "今天开会"})],
            )
            # Questions and negations inside the dictated body must be preserved verbatim
            self.assertEqual(
                ctrl.parse_voice_commands("去备忘录输入：今天几点开会？"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "今天几点开会？"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("去备忘录输入：开空调，不要忘记"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "开空调，不要忘记"})],
            )

            self.assertEqual(
                ctrl.parse_voice_commands("去备忘录输入：明天去不去？"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "明天去不去？"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("去微信聊天框输入到了"),
                [("local_mac", "app_input_text", {"app": "WeChat", "text": "到了", "field": "chat"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("去备忘录正文输入总结"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "总结", "field": "body"})],
            )

            # Negatives: questions (including permission questions without explicit colon), negations, appliances, SSH-only fleet, and remote phone literal input
            for neg in ("怎么在备忘录输入文字", "不要去备忘录输入", "去 Safari 搜索 Claude Code 可以吗？", "去 Safari 搜索 Claude Code 可以？。", "打开电视"):
                cmds = ctrl.parse_voice_commands(neg)
                self.assertFalse(any(op == "app_input_text" for _, op, _ in cmds), msg=neg)
            self.assertEqual(ctrl.parse_voice_commands("去 Safari 搜索 Claude Code 可以吗？"), [])
            self.assertEqual(ctrl.parse_voice_commands("去 Safari 搜索 Claude Code 可以？。"), [])
            self.assertEqual(
                ctrl.parse_voice_commands("在主力手机输入：hello", active_target="local"),
                [("android_primary", "input_text", {"text": "hello"})],
            )

            ctrl_ssh_only = self._make_controller(Path(td), lambda _a, **_k: _ok("OK"))
            ctrl_ssh_only.config["computers"] = {"remote_mac": {"name": "Remote Mac", "backend": "ssh", "ssh_host": "192.0.2.30"}}
            self.assertIsNone(ctrl_ssh_only._local_computer_id())
            self.assertEqual(ctrl_ssh_only.parse_voice_commands("去备忘录输入 hello"), [])

            # Round-4 regressions: compound cross-app dictation body preserved verbatim, empty input rejected, A-not-A questions rejected
            self.assertEqual(
                ctrl.parse_voice_commands("打开 Safari，然后去备忘录输入：买牛奶，关空调"),
                [
                    ("local_mac", "open_app", {"app": "Safari"}),
                    ("local_mac", "app_input_text", {"app": "Notes", "text": "买牛奶，关空调"}),
                ],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("打开备忘录，然后输入：买牛奶，关空调"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "买牛奶，关空调"})],
            )
            self.assertEqual(ctrl.parse_voice_commands("去备忘录输入："), [])
            self.assertEqual(ctrl.handle_voice("去备忘录输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            self.assertEqual(ctrl.parse_voice_commands("打开 Safari，然后去备忘录输入："), [])
            self.assertEqual(ctrl.handle_voice("打开 Safari，然后去备忘录输入："), {"matched": True, "ok": False, "speech": "要输入的文本为空"})
            for q in (
                "去 Safari 搜索 Claude Code 可以不可以",
                "去 Safari 搜索 Claude Code 好不好",
                "去 Safari 搜索 Claude Code 行不行",
                "去 Safari 搜索 Claude Code，行不行？",
                "去 Safari 搜索 Claude Code，可以吗？",
                "打开电视可以不可以",
                "打开电视，可以吗？",
            ):
                self.assertEqual(ctrl.parse_voice_commands(q), [], q)
                self.assertEqual(ctrl.handle_voice(q), {"matched": False}, q)

            # Round-5 regressions: "再去" preserves "去" for compound cross-app dictation & phone literal prefix wins before app-tail split
            self.assertEqual(
                ctrl.parse_voice_commands("打开 Safari，再去备忘录输入：买牛奶，关空调"),
                [
                    ("local_mac", "open_app", {"app": "Safari"}),
                    ("local_mac", "app_input_text", {"app": "Notes", "text": "买牛奶，关空调"}),
                ],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("在主力手机输入：待办，然后去备忘录输入：内容"),
                [("android_primary", "input_text", {"text": "待办，然后去备忘录输入：内容"})],
            )
            # A later clause that names its own device keeps it; only an unnamed one inherits the app.
            self.assertEqual(
                ctrl.parse_voice_commands("打开备忘录，然后在主力手机输入：hello"),
                [("local_mac", "open_app", {"app": "Notes"}), ("android_primary", "input_text", {"text": "hello"})],
            )
            self.assertEqual(
                ctrl.parse_voice_commands("打开备忘录，然后输入：hello"),
                [("local_mac", "app_input_text", {"app": "Notes", "text": "hello"})],
            )
            # A device whose configured id happens to equal an internal marker is still an explicit target.
            ctrl.config["phones"]["__probe__"] = ctrl.config["phones"].pop("android_primary")
            self.assertEqual(
                ctrl.parse_voice_commands("打开备忘录，然后在主力手机输入：hello"),
                [("local_mac", "open_app", {"app": "Notes"}), ("__probe__", "input_text", {"text": "hello"})],
            )
            # With that phone already the active target, the app opens and the text goes to the phone.
            on_phone = ctrl.parse_voice_commands("打开备忘录，然后输入：hello", active_target="__probe__")
            self.assertNotIn(("local_mac", "app_input_text", {"app": "Notes", "text": "hello"}), on_phone)
            self.assertIn(("__probe__", "input_text", {"text": "hello"}), on_phone)

    def test_reserved_local_betterdisplay_ignores_ssh_and_osascript_and_checks_display_match(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = json.loads(json.dumps(home_devices.DEFAULT_CONFIG))
            # Colliding SSH computer and phone named "local_mac" must NEVER intercept __local_betterdisplay__.
            cfg["computers"]["local_mac"] = {
                "name": "Remote SSH",
                "backend": "ssh",
                "ssh_host": "10.0.0.99",
                "host_key_alias": "remote.local",
                "volume_display": "Wrong Display",
            }
            cfg["phones"]["local_mac"] = {"name": "Fake Phone", "backend": "android_adb"}
            cfg["computers"]["my_local"] = {
                "name": "Local Mac",
                "backend": "local",
                "volume_display": "Mi Monitor",
            }
            cfg_path = Path(td) / "devices.json"
            state_path = Path(td) / "state.json"
            cfg_path.write_text(json.dumps(cfg), encoding="utf-8")
            os.chmod(cfg_path, 0o600)

            calls: list[list[str]] = []

            def fake_run(argv, **kwargs):
                calls.append(list(argv))
                if argv[0].endswith("osascript"):
                    # Even if osascript returns a readable number, __local_betterdisplay__ must NOT call osascript.
                    return subprocess.CompletedProcess(argv, 0, stdout="42|false\n", stderr="")
                if "get" in argv and "-volume" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="0.50\n", stderr="")
                if "get" in argv and "-mute" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="off\n", stderr="")
                return subprocess.CompletedProcess(argv, 0, stdout="ok\n", stderr="")

            ctrl = home_devices.HomeDevicesController(config_path=cfg_path, state_path=state_path, run=fake_run)
            res = ctrl.execute_action("__local_betterdisplay__", "volume_up", text="Mi Monitor")
            self.assertTrue(res["ok"])
            self.assertEqual(res["volume"], 58)
            self.assertTrue(any("betterdisplay" in c[0].lower() and "-name=Mi Monitor" in c for c in calls))
            self.assertFalse(any("osascript" in c[0] or "ssh" in c[0] for c in calls))

            # Mismatched HDMI output or missing output name must refuse rather than change another display.
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("__local_betterdisplay__", "mute", text="Other HDMI Monitor")
            with self.assertRaises(home_devices.DeviceError):
                ctrl.execute_action("__local_betterdisplay__", "volume_up", text="")

            # Exact display matching: "Pro Monitor" must NOT match an earlier "Monitor" candidate.
            cfg["computers"]["my_local"]["volume_display"] = "Monitor"
            cfg["computers"]["my_pro"] = {"name": "Pro Mac", "backend": "local", "volume_display": "Pro Monitor"}
            cfg_path.write_text(json.dumps(cfg), encoding="utf-8")
            calls.clear()
            ctrl2 = home_devices.HomeDevicesController(config_path=cfg_path, state_path=state_path, run=fake_run)
            res2 = ctrl2.execute_action("__local_betterdisplay__", "volume_up", text="Pro Monitor")
            self.assertTrue(res2["ok"])
            self.assertTrue(any("-name=Pro Monitor" in c for c in calls))
            self.assertFalse(any("-name=Monitor" in c for c in calls))

            # Unreadable BetterDisplay volume/mute must fail closed without issuing any set call.
            fail_calls: list[list[str]] = []

            def unreadable_run(argv, **kwargs):
                fail_calls.append(list(argv))
                if "get" in argv:
                    return subprocess.CompletedProcess(argv, 1, stdout="", stderr="failed")
                return subprocess.CompletedProcess(argv, 0, stdout="ok\n", stderr="")

            ctrl3 = home_devices.HomeDevicesController(config_path=cfg_path, state_path=state_path, run=unreadable_run)
            for op in ("volume_up", "volume_down", "mute"):
                with self.assertRaises(home_devices.DeviceError):
                    ctrl3.execute_action("__local_betterdisplay__", op, text="Pro Monitor")
            self.assertFalse(any("set" in c for c in fail_calls))

            # Exit code 0 with diagnostic text or negated mute text must ALSO be treated as unreadable (no set call).
            diag_calls: list[list[str]] = []

            def diag_zero_exit_run(argv, **kwargs):
                diag_calls.append(list(argv))
                if "get" in argv and "-volume" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="", stderr="Display 2: volume unavailable\n")
                if "get" in argv and "-ddc" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="VCP 62: not supported\n", stderr="")
                if "get" in argv and "-mute" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="Mute is not supported on this display\n", stderr="")
                return subprocess.CompletedProcess(argv, 0, stdout="ok\n", stderr="")

            ctrl4 = home_devices.HomeDevicesController(config_path=cfg_path, state_path=state_path, run=diag_zero_exit_run)
            for op in ("volume_up", "volume_down", "mute"):
                with self.assertRaises(home_devices.DeviceError):
                    ctrl4.execute_action("__local_betterdisplay__", op, text="Pro Monitor")
            self.assertFalse(any("set" in c for c in diag_calls))

            # Negated phrase "not on" with exit code 0 must NOT parse as muted=True.
            neg_calls: list[list[str]] = []

            def negated_mute_run(argv, **kwargs):
                neg_calls.append(list(argv))
                if "get" in argv and "-mute" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="not on\n", stderr="")
                return subprocess.CompletedProcess(argv, 0, stdout="ok\n", stderr="")

            ctrl5 = home_devices.HomeDevicesController(config_path=cfg_path, state_path=state_path, run=negated_mute_run)
            with self.assertRaises(home_devices.DeviceError):
                ctrl5.execute_action("__local_betterdisplay__", "mute", text="Pro Monitor")
            self.assertFalse(any("set" in c for c in neg_calls))

            # DDC read fallback must write directly via DDC (never stalling on set -volume) and never read unrelated mute/volume.
            ddc_calls: list[list[str]] = []

            def ddc_only_run(argv, **kwargs):
                ddc_calls.append(list(argv))
                if "get" in argv and "-volume" in argv:
                    return subprocess.CompletedProcess(argv, 1, stdout="", stderr="no software volume")
                if "get" in argv and "-ddc" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="40\n", stderr="")
                if "set" in argv and "-volume=" in " ".join(argv):
                    raise subprocess.TimeoutExpired(argv, 5.0)
                if "set" in argv and "-ddc" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="ok\n", stderr="")
                if "get" in argv and "-mute" in argv:
                    return subprocess.CompletedProcess(argv, 0, stdout="off\n", stderr="")
                return subprocess.CompletedProcess(argv, 0, stdout="ok\n", stderr="")

            ctrl6 = home_devices.HomeDevicesController(config_path=cfg_path, state_path=state_path, run=ddc_only_run)
            res6 = ctrl6.execute_action("__local_betterdisplay__", "volume_up", text="Pro Monitor")
            self.assertTrue(res6["ok"])
            self.assertEqual(res6["volume"], 48)
            self.assertFalse(any("-mute" in c for c in ddc_calls))
            self.assertFalse(any("set" in c and any(arg.startswith("-volume=") for arg in c) for c in ddc_calls))
            self.assertTrue(any("set" in c and "-ddc" in c and "-value=48" in c for c in ddc_calls))

            ddc_calls.clear()
            res7 = ctrl6.execute_action("__local_betterdisplay__", "mute", text="Pro Monitor")
            self.assertTrue(res7["ok"])
            self.assertFalse(any("-volume" in c or "-ddc" in c for c in ddc_calls))


if __name__ == "__main__":
    unittest.main()
