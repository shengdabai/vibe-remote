from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "worker"))
import codex_voice  # noqa: E402


class CodexVoiceTests(unittest.TestCase):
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
            fake_bin.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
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

    def test_timeout_and_missing_binary_return_clean_error(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_bin = tmp / "codex"
            fake_bin.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            fake_bin.chmod(0o755)

            def timeout_runner(cmd: list[str], timeout: float) -> subprocess.CompletedProcess[str]:
                raise subprocess.TimeoutExpired(cmd, timeout)

            ctrl = codex_voice.CodexVoiceController(
                codex_bin=str(fake_bin),
                history_path=tmp / "h.json",
                runner=timeout_runner,
            )
            res = ctrl.ask("执行一个耗时任务", timeout=1.5)
            self.assertFalse(res["ok"])
            self.assertIn("超时", res["speech"])

            missing = codex_voice.CodexVoiceController(codex_bin="/nonexistent/codex-missing", history_path=tmp / "h2.json")
            if missing.resolve_bin() is None:
                res_missing = missing.ask("你好")
                self.assertFalse(res_missing["ok"])


if __name__ == "__main__":
    unittest.main()
