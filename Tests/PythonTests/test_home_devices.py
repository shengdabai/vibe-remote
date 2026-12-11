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
