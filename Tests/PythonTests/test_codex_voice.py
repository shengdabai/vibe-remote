from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import time
import os
import unittest
from types import SimpleNamespace
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "worker"))
import codex_voice  # noqa: E402


class CodexVoiceTests(unittest.TestCase):
    def setUp(self):
        config_dir = tempfile.TemporaryDirectory()
        self.addCleanup(config_dir.cleanup)
        env = self._env(CODEX_HOME=config_dir.name,
                        VIBE_REMOTE_GLOSSARY_PATH=str(Path(config_dir.name) / "glossary.json"))
        env.start()
        self.addCleanup(env.stop)

    def test_cancelled_new_conversation_does_not_clear_history(self):
        with tempfile.TemporaryDirectory() as td:
            history = Path(td) / "history.json"
            history.write_text('{"turns": []}', encoding="utf-8")
            ctrl = codex_voice.CodexVoiceController(history_path=history)
            with mock.patch.object(codex_voice, "_stop_requested", True):
                for requested_reset in (ctrl.reset_history, lambda: ctrl.ask("新对话")):
                    with self.assertRaises(SystemExit) as stopped:
                        requested_reset()
                    self.assertEqual(stopped.exception.code, 143)
            self.assertEqual(history.read_text(encoding="utf-8"), '{"turns": []}')

    def test_sigterm_at_history_commit_prevents_unlink_and_replace(self):
        with tempfile.TemporaryDirectory() as td:
            history = Path(td) / "history.json"
            original = '{"turns": []}'
            history.write_text(original, encoding="utf-8")
            ctrl = codex_voice.CodexVoiceController(history_path=history)
            unlink = Path.unlink

            def interrupt_unlink(path, *args, **kwargs):
                if path == history:
                    codex_voice._request_stop(None, None)
                return unlink(path, *args, **kwargs)

            with mock.patch.object(codex_voice, "_stop_requested", False):
                with mock.patch.object(Path, "unlink", interrupt_unlink):
                    with self.assertRaises(SystemExit):
                        ctrl.reset_history()
            with mock.patch.object(codex_voice, "_stop_requested", False):
                with mock.patch.object(os, "replace", side_effect=lambda *_: codex_voice._request_stop(None, None)):
                    with self.assertRaises(SystemExit):
                        ctrl._save_history([{"user": "new"}])
            self.assertEqual(history.read_text(encoding="utf-8"), original)
            self.assertEqual(list(history.parent.iterdir()), [history])

    def test_terminate_worker_stops_codex_and_its_child_before_side_effect(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            ready = tmp / "ready"
            effect = tmp / "effect"
            child = (
                "import signal,time,pathlib,sys; "
                "signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                "pathlib.Path(sys.argv[1]).touch(); time.sleep(1.2); "
                "pathlib.Path(sys.argv[2]).touch()"
            )
            worker = (
                "import signal,sys,codex_voice as c; "
                "signal.signal(signal.SIGTERM,c._request_stop); "
                "c._default_runner(sys.argv[1:],15)"
            )
            env = {**os.environ, "PYTHONPATH": str(ROOT / "worker")}
            with subprocess.Popen(
                [sys.executable, "-c", worker, "/bin/sh", "-c", '"$@" & wait', "sh",
                 sys.executable, "-c", child, str(ready), str(effect)],
                env=env,
            ) as proc:
                try:
                    deadline = time.monotonic() + 5
                    while not ready.exists() and time.monotonic() < deadline:
                        time.sleep(0.01)
                    self.assertTrue(ready.exists())
                    proc.terminate()
                    self.assertEqual(proc.wait(timeout=3), 143)
                    time.sleep(1.25)
                    self.assertFalse(effect.exists())
                finally:
                    if proc.poll() is None:
                        proc.terminate()
                        proc.wait(timeout=3)

    def test_strip_markdown_and_reset_detection(self):
        self.assertTrue(codex_voice.is_reset_utterance("新对话"))
        self.assertTrue(codex_voice.is_reset_utterance("清空对话。"))
        self.assertFalse(codex_voice.is_reset_utterance("帮我总结新对话内容"))
        cleaned = codex_voice.strip_markdown_for_speech("## 标题\n**答案**：查看 [链接](https://example.com) 并跑 `pytest`")
        self.assertEqual(cleaned, "标题 答案：查看 链接 并跑 pytest")

    def test_ask_builds_safe_argv_persists_history_and_resets(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_bin = tmp / "codex"
            fake_bin.write_text("#!/bin/sh\necho codex-cli 0.174.0\n", encoding="utf-8")
            fake_bin.chmod(0o755)
            history_path = tmp / "history.json"
            seen_cmds: list[list[str]] = []

            def fake_runner(cmd: list[str], timeout: float) -> subprocess.CompletedProcess[str]:
                seen_cmds.append(cmd)
                out_idx = cmd.index("-o") + 1
                reply = "**完成**：第 1 次查询结果。" if len(seen_cmds) == 1 else "第 2 次追问结果。"
                Path(cmd[out_idx]).write_text(reply, encoding="utf-8")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            ctrl = codex_voice.CodexVoiceController(
                codex_bin=str(fake_bin),
                history_path=history_path,
                config_path=tmp / "missing-config.toml",
                runner=fake_runner,
                now_fn=lambda: 1000.0,
            )
            st = ctrl.status()
            self.assertTrue(st["ok"] and st["available"])
            self.assertEqual(st["history_turns"], 0)

            res1 = ctrl.ask("今天天气怎么样")
            self.assertTrue(res1["ok"])
            self.assertEqual(res1["speech"], "完成：第 1 次查询结果。")
            self.assertEqual(seen_cmds[0][0], str(fake_bin))
            for flag in ("--skip-git-repo-check", "--ephemeral", "notify=[]", "features.codex_hooks=false", 'approval_policy="never"'):
                self.assertIn(flag, seen_cmds[0])

            res2 = ctrl.ask("那明天呢")
            self.assertTrue(res2["ok"])
            self.assertIn("今天天气怎么样", seen_cmds[1][-1])
            self.assertIn("完成", seen_cmds[1][-1])
            self.assertEqual(ctrl.status()["history_turns"], 2)

            count_before_reset = len(seen_cmds)
            reset_res = ctrl.ask("新对话")
            self.assertTrue(reset_res["ok"] and reset_res.get("cleared"))
            self.assertEqual(len(seen_cmds), count_before_reset)
            self.assertEqual(ctrl.status()["history_turns"], 0)

    def test_model_tiers(self):
        self.assertEqual(codex_voice.choose_tier("打开屏幕"), "fast")
        self.assertEqual(codex_voice.choose_tier("播放音乐"), "fast")
        self.assertEqual(codex_voice.choose_tier("把亮度调到50"), "fast")
        self.assertEqual(codex_voice.choose_tier("为什么天空是蓝的"), "medium")
        self.assertEqual(codex_voice.choose_tier("帮我排查一下网络报错"), "complex")
        self.assertEqual(codex_voice.choose_tier("请" * 122), "complex")
        # A device action (action + device or app) stays on Terra even when phrased as a question.
        for text in ("打开微信怎么弄", "调一下亮度怎么弄", "打开代码编辑器", "音量调小一点", "切到微信", "打开计算器"):
            self.assertEqual(codex_voice.choose_tier(text), "fast", text)
        for text in ("暂停", "下一首", "播放周杰伦的晴天", "放首歌", "打开任务计划程序"):
            self.assertEqual(codex_voice.choose_tier(text), "fast", text)
        # Real work that only starts like a device sentence goes through the normal rules.
        for text in ("调试一下网络报错", "屏幕共享报错怎么修复", "放弃这个方案，重新写代码", "打开代码编辑器帮我写代码",
                     "打开终端并重构这个模块", "打开终端并重构", "打开这份报错"):
            self.assertEqual(codex_voice.choose_tier(text), "complex", text)
        for text in ("打开这个链接，帮我总结正文", "打开终端并翻译", "打开终端并总结", "播放音乐并翻译这句话",
                     "播放音乐顺便搜索歌手", "播放音乐之后比较音质", "播放音乐外加搜索歌手", "播放音乐还得搜索歌手"):
            self.assertEqual(codex_voice.choose_tier(text), "medium", text)
        # Explicit choice: only at the start, as a whole word, followed by a separator or the end.
        self.assertEqual(codex_voice.choose_tier("用 sol 打开微信"), "medium")
        self.assertEqual(codex_voice.choose_tier("用 sol！打开微信"), "medium")
        self.assertEqual(codex_voice.choose_tier("用 astra、关闭电视"), "complex")
        self.assertEqual(codex_voice.choose_tier("用 sol"), "medium")
        self.assertEqual(codex_voice.strip_tier("用 astra，为什么天空是蓝的"), "为什么天空是蓝的")
        self.assertEqual(codex_voice.strip_tier("用 sol！打开微信"), "打开微信")
        for text in ("用 Solana 查余额", "不要用 astra，打开微信", "他说用 sol 更好", "用 astra和 sol 对比两者",
                     "用 sol_adapter 连接设备", "打开微信"):
            self.assertEqual(codex_voice.strip_tier(text), text, text)
        self.assertEqual(codex_voice.choose_tier("用 Solana 查余额"), "fast")
        self.assertEqual(codex_voice.choose_tier("不要用 astra，打开微信"), "fast")

    def _env(self, **extra):
        endpoints = {"OPENAI_BASE_URL", "CODEX_CHATGPT_BASE_URL"}
        clean = {k: v for k, v in os.environ.items() if k not in endpoints and not k.startswith("VIBE_REMOTE_CODEX_")}
        clean.update(extra)
        return mock.patch.dict(os.environ, clean, clear=True)

    def test_tier_model_does_not_inherit_configured_provider(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = Path(td) / "config.toml"
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=cfg)

            def model_of(tier="complex"):
                cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), tier)
                return cmd[cmd.index("-m") + 1] if "-m" in cmd else None
            with self._env():
                for text in ('model_provider = "my-gateway"\n', '"model_provider" = "my-gateway"\n',
                             '"model\\u005fprovider" = "my-gateway"\n', 'model_provider = "a#b"\n', "not toml = = \n"):
                    cfg.write_text(text, encoding="utf-8")
                    self.assertEqual(model_of(), "gpt-6.2-astra", text)
                for text in ('model = "x"\nweb_search = "live"\n[profiles.p]\nmodel_provider = "my-gateway"\n',
                             'model_provider = "openai"\n'):
                    cfg.write_text(text, encoding="utf-8")
                    self.assertEqual(model_of(), "gpt-6.2-astra", text)
                cfg.unlink()
                self.assertEqual(model_of("fast"), "gpt-6.1-terra")
            cfg.write_text('model_provider = "my-gateway"\n', encoding="utf-8")
            with self._env(VIBE_REMOTE_CODEX_LEAN="1"):
                self.assertEqual(model_of(), "gpt-6.2-astra")
            with self._env(VIBE_REMOTE_CODEX_MODEL="gpt-x"):
                self.assertEqual(model_of(), "gpt-x")

    def test_the_same_check_works_without_tomllib(self):
        real_import = __import__

        def no_tomllib(name, *args, **kwargs):
            if name == "tomllib":
                raise ImportError(name)
            return real_import(name, *args, **kwargs)
        with mock.patch("builtins.__import__", no_tomllib):
            self.test_tier_model_does_not_inherit_configured_provider()
            self.test_unconfirmed_provider_blocks_voice_and_retains_dictation()
            # With no parser, the worker still never consults the user tool config.
            with tempfile.TemporaryDirectory() as td:
                cfg = Path(td) / "config.toml"
                cfg.write_text('x = """\nmodel_provider = "g"\n"""\n', encoding="utf-8")
                ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=cfg)
                with self._env():
                    cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), "fast")
                    self.assertIn("--ignore-user-config", cmd)
                    self.assertEqual(cmd[cmd.index("-m") + 1], "gpt-6.1-terra")

    def test_codex_home_selects_the_config(self):
        with tempfile.TemporaryDirectory() as td:
            (Path(td) / "config.toml").write_text('model_provider = "my-gateway"\n', encoding="utf-8")
            with self._env(CODEX_HOME=td):
                ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo")
                self.assertEqual(ctrl.config_path, Path(td) / "config.toml")
                cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), "complex")
                self.assertIn("--ignore-user-config", cmd)
                self.assertEqual(cmd[cmd.index("-m") + 1], "gpt-6.2-astra")

    def test_unconfirmed_provider_blocks_voice_and_retains_dictation(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = Path(td) / "config.toml"
            runner = mock.Mock(return_value=subprocess.CompletedProcess([], 0, stdout="好的", stderr=""))
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=cfg,
                                                    history_path=Path(td) / "h.json", runner=runner)
            blocked_configs = (
                'model_provider = "alternate"\n',
                '"model\\u005fprovider" = "alternate"\n',
                'profile = "alternate"\n[profiles.alternate]\nmodel_provider = "alternate"\n',
                'openai_base_url = "https://example.invalid"\n',
                '[model_providers.openai]\nbase_url = "https://example.invalid"\n',
                'model_provider =\n',
                'model = invalid\n',
                'model = "test"\n[features]\ninvalid =\n',
                '[profiles.alternate]\nmodel_provider =\n',
            )
            with self._env():
                for config in blocked_configs:
                    with self.subTest(config=config):
                        cfg.write_text(config, encoding="utf-8")
                        reply = ctrl.ask("请整理明天的安排")
                        self.assertFalse(reply["ok"])
                        self.assertIn("未发送", reply["speech"])
                        self.assertEqual(ctrl.polish("明天在这里开会"),
                                         {"ok": False, "polished": False, "text": "明天在这里开会",
                                          "error": "provider-unconfirmed"})
                runner.assert_not_called()
                self.assertFalse(ctrl.history_path.exists())

    def test_builtin_provider_uses_vendored_parser_without_tomllib(self):
        real_import = __import__
        fallback = mock.Mock()
        fallback.loads.return_value = {"model_provider": "openai", "notify": ["example"],
                                       "profiles": {"alternate": {"model_provider": "alternate"}}}

        def vendored_import(name, *args, **kwargs):
            if name == "tomllib":
                raise ImportError(name)
            if name == "pip._vendor":
                return SimpleNamespace(tomli=fallback)
            return real_import(name, *args, **kwargs)

        with tempfile.TemporaryDirectory() as td, mock.patch("builtins.__import__", vendored_import):
            cfg = Path(td) / "config.toml"
            config = ('notify = ["example"]\nmodel_provider = "openai"\n'
                      '[profiles.alternate]\nmodel_provider = "alternate"\n')
            cfg.write_text(config, encoding="utf-8")
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=cfg)
            self.assertTrue(ctrl._uses_builtin_voice_login())
            fallback.loads.assert_called_once_with(config)

    def test_builtin_config_with_a_root_array_and_inactive_profile(self):
        try:
            import tomllib  # noqa: F401
        except ImportError:
            try:
                from pip._vendor import tomli  # noqa: F401
            except ImportError:
                self.skipTest("Real TOML parser unavailable. Mocked fallback and fail-closed tests still run.")
        with tempfile.TemporaryDirectory() as td:
            cfg = Path(td) / "config.toml"
            cfg.write_text('notify = [\n "example",\n "argument",\n]\nmodel_provider = "openai" # default\n'
                           '  [profiles.alternate]\nmodel_provider = "alternate"\n', encoding="utf-8")
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=cfg)
            with self._env():
                self.assertTrue(ctrl._uses_builtin_voice_login())

    def test_environment_endpoints_block_voice_even_with_explicit_login(self):
        with tempfile.TemporaryDirectory() as td:
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=Path(td) / "config.toml")
            with self._env():
                self.assertTrue(ctrl._uses_builtin_voice_login())
            for endpoint in ("OPENAI_BASE_URL", "CODEX_CHATGPT_BASE_URL"):
                with self.subTest(endpoint=endpoint), self._env(
                    VIBE_REMOTE_CODEX_LEAN="1", **{endpoint: "https://example.invalid"}
                ):
                    self.assertFalse(ctrl._uses_builtin_voice_login())

    def test_missing_parsers_block_voice(self):
        real_import = __import__

        def no_parsers(name, *args, **kwargs):
            if name in {"tomllib", "pip._vendor"}:
                raise ImportError(name)
            return real_import(name, *args, **kwargs)

        with tempfile.TemporaryDirectory() as td, mock.patch("builtins.__import__", no_parsers):
            cfg = Path(td) / "config.toml"
            cfg.write_text('model = "valid"\n', encoding="utf-8")
            runner = mock.Mock()
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=cfg, runner=runner)
            self.assertEqual(ctrl.ask("今天几号")["error"], "provider-unconfirmed")
            self.assertEqual(ctrl.polish("今天开会"),
                             {"ok": False, "polished": False, "text": "今天开会",
                              "error": "provider-unconfirmed"})
            runner.assert_not_called()

    def test_explicit_lean_opt_in_uses_builtin_login_with_custom_config(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = Path(td) / "config.toml"
            cfg.write_text('model_provider = "my-gateway"\n', encoding="utf-8")
            seen = []

            def runner(cmd, timeout):
                seen.append(cmd)
                Path(cmd[cmd.index("-o") + 1]).write_text("好的", encoding="utf-8")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=cfg,
                                                    history_path=Path(td) / "h.json", runner=runner)
            with self._env(VIBE_REMOTE_CODEX_LEAN="1"):
                res = ctrl.ask("打开微信")
            self.assertTrue(res["ok"])
            self.assertEqual(res["model"], "gpt-6.1-terra")
            self.assertIn("--ignore-user-config", seen[0])

    def test_lean_flags_rejected_by_an_old_cli(self):
        def ask_with(stderr):
            with tempfile.TemporaryDirectory() as td:
                def runner(cmd, timeout):
                    return subprocess.CompletedProcess(cmd, 2, stdout="", stderr=stderr)
                ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", history_path=Path(td) / "h.json",
                                                    config_path=Path(td) / "config.toml", runner=runner)
                with self._env(VIBE_REMOTE_CODEX_LEAN="1"):
                    return ctrl.ask("打开微信")
        res = ask_with("error: unexpected argument '--ignore-user-config' found")
        self.assertFalse(res["ok"])
        self.assertIn("精简", res["speech"])
        # Errors not about a lean-only flag keep their own text.
        for stderr in ("error: unrecognized file format", "error: unexpected argument '--ephemeral' found"):
            res = ask_with(stderr)
            self.assertFalse(res["ok"])
            self.assertNotIn("精简", res["speech"], stderr)

    def test_default_command_isolates_user_tool_config(self):
        ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=Path("/nonexistent/config.toml"))
        # No config.toml at all: nothing can select another provider, so the tier models apply.
        expect_tiers = True
        with self._env():
            for tier, model in (("fast", "gpt-6.1-terra"), ("medium", "gpt-6.2-sol"), ("complex", "gpt-6.2-astra")):
                cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), tier)
                self.assertEqual(cmd[cmd.index("-m") + 1] if "-m" in cmd else None, model if expect_tiers else None)
                self.assertEqual(cmd[-1], "p")
                # Preserve authenticated login and local command rules without inheriting connector settings.
                self.assertIn("--ignore-user-config", cmd)
                self.assertNotIn("--ignore-rules", cmd)
                self.assertIn('web_search="disabled"', cmd)
        with self._env(VIBE_REMOTE_CODEX_MODEL="gpt-x"):
            cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), "complex")
            self.assertEqual(cmd[cmd.index("-m") + 1], "gpt-x")
            self.assertIn('model_reasoning_effort="low"', cmd)
        with self._env(VIBE_REMOTE_CODEX_MODEL="gpt-6.1-terra"):
            cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), "complex")
            self.assertIn('model_reasoning_effort="low"', cmd)  # Terra's default, not Astra's.
        with self._env(VIBE_REMOTE_CODEX_MODEL="gpt-6.1-terra", VIBE_REMOTE_CODEX_EFFORT="high"):
            cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), "complex")
            self.assertIn('model_reasoning_effort="high"', cmd)

    def test_transcript_is_one_positional_argument_even_with_leading_hyphens(self):
        ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo")
        for build in (ctrl.build_exec_command, ctrl.build_polish_command):
            cmd = build("/bin/echo", "--help", Path("/tmp/o"))
            self.assertEqual(cmd[-2:], ["--", "--help"])

    def test_legacy_lean_setting_keeps_voice_isolation(self):
        ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo")
        with self._env(VIBE_REMOTE_CODEX_LEAN="1"):
            cmd = ctrl.build_exec_command("/bin/echo", "p", Path("/tmp/o"), "fast")
            for flag in ("--ignore-user-config", "project_doc_max_bytes=0", "skills.include_instructions=false",
                         'web_search="disabled"'):  # Search off unless asked for: the skipped config may have had it off.
                self.assertIn(flag, cmd)
            self.assertNotIn("--ignore-rules", cmd)  # Command rules still apply.
            self.assertEqual(cmd[-1], "p")

    def test_web_search_setting(self):
        ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo")
        cases = (("", "disabled"), ("  ", "disabled"), ("cached", "cached"), ("DISABLED", "disabled"), ("Live", "live"),
                 ("off", "disabled"), ("nonsense", "disabled"))
        for lean in ("", "1"):
            for value, expected in cases:
                with self._env(VIBE_REMOTE_CODEX_WEB_SEARCH=value, VIBE_REMOTE_CODEX_LEAN=lean):
                    # "那明天呢" is a fast-tier follow-up; search must not depend on the tier.
                    cmd = ctrl.build_exec_command("/bin/echo", "那明天呢", Path("/tmp/o"), "fast")
                    found = [part for part in cmd if part.startswith("web_search=")]
                    self.assertEqual(found, [f'web_search="{expected}"'], (lean, value))

    def test_reset_after_a_tier_prefix(self):
        with tempfile.TemporaryDirectory() as td:
            ran = []
            ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", history_path=Path(td) / "h.json",
                                                    runner=lambda cmd, timeout: ran.append(cmd))
            ctrl._save_history([{"ts": 1.0, "user": "a", "assistant": "b"}])
            res = ctrl.ask("用 sol，新对话")
            self.assertTrue(res.get("cleared"))
            self.assertEqual(ran, [])

    def test_deadline_is_shared_and_never_extended(self):
        with tempfile.TemporaryDirectory() as td:
            b = "/bin/echo"
            seen = []

            def runner(cmd, timeout):
                seen.append(timeout)
                Path(cmd[cmd.index("-o") + 1]).write_text("好的", encoding="utf-8")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
            ctrl = codex_voice.CodexVoiceController(codex_bin=b, history_path=Path(td) / "h.json",
                                                    config_path=Path(td) / "config.toml", runner=runner)
            with self._env(VIBE_REMOTE_CODEX_LEAN="1"):
                self.assertTrue(ctrl.ask("打开微信", timeout=1.5)["ok"])
            self.assertLessEqual(seen[0], 1.5)
            # Budget spent before the run (history, prompt): the runner is not started.
            late = codex_voice.CodexVoiceController(codex_bin=b, history_path=Path(td) / "h2.json",
                                                    config_path=Path(td) / "config.toml", runner=runner)
            with self._env(), mock.patch.object(codex_voice.time, "monotonic", side_effect=[0.0, 2.0, 2.0, 2.0]):
                res = late.ask("打开微信", timeout=1.5)
            self.assertFalse(res["ok"])
            self.assertIn("超时", res["speech"])
            self.assertEqual(len(seen), 1)

    def test_timeout_and_missing_binary_return_clean_error(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_bin = tmp / "codex"
            fake_bin.write_text("#!/bin/sh\necho codex-cli 0.174.0\n", encoding="utf-8")
            fake_bin.chmod(0o755)

            def timeout_runner(cmd: list[str], timeout: float) -> subprocess.CompletedProcess[str]:
                raise subprocess.TimeoutExpired(cmd, timeout)

            ctrl = codex_voice.CodexVoiceController(
                codex_bin=str(fake_bin),
                history_path=tmp / "h.json",
                config_path=tmp / "config.toml",
                runner=timeout_runner,
            )
            res = ctrl.ask("执行一个耗时任务", timeout=1.5)
            self.assertFalse(res["ok"])
            self.assertIn("超时", res["speech"])

            missing = codex_voice.CodexVoiceController(codex_bin="/nonexistent/codex-missing", history_path=tmp / "h2.json")
            if missing.resolve_bin() is None:
                res_missing = missing.ask("你好")
                self.assertFalse(res_missing["ok"])

    def test_oversized_reply_bounds_json_payload_under_swift_cap(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_bin = tmp / "codex"
            fake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_bin.chmod(0o755)
            huge_reply = "已整理完成。" + ("很长的正文内容" * 100_000)

            def big_runner(cmd: list[str], timeout: float) -> subprocess.CompletedProcess[str]:
                out_idx = cmd.index("-o") + 1
                Path(cmd[out_idx]).write_text(huge_reply, encoding="utf-8")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            ctrl = codex_voice.CodexVoiceController(
                codex_bin=str(fake_bin),
                history_path=tmp / "h.json",
                config_path=tmp / "config.toml",
                runner=big_runner,
            )
            res = ctrl.ask("请输出一份超长分析")
            encoded = json.dumps(res, ensure_ascii=False).encode("utf-8")
            self.assertTrue(res["ok"])
            self.assertIn("已整理完成", res["speech"])
            self.assertLessEqual(len(res["full_text"]), 8192)
            self.assertLess(len(encoded), 64 * 1024)


if __name__ == "__main__":
    unittest.main()
