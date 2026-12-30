import json
import os
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
WORKER_DIR = ROOT / "worker"
if str(WORKER_DIR) not in sys.path:
    sys.path.insert(0, str(WORKER_DIR))

import asr_worker  # noqa: E402
import codex_voice  # noqa: E402
import text_postprocess as tp  # noqa: E402


class TextPostprocessTests(unittest.TestCase):
    def test_removes_spoken_fillers_and_stutters_while_preserving_meaning(self):
        raw = "嗯，那个，就是说，这个这个帮我把那个文件改一下，然后然后跑一下测试，对吧。"
        cleaned = tp.clean_dictation_text(raw, glossary={"hotwords": [], "replacements": {}})
        self.assertEqual(cleaned, "这个帮我把那个文件改一下，然后跑一下测试。")

    def test_preserves_short_replies_questions_and_chinese_reduplication(self):
        empty_gloss = {"hotwords": [], "replacements": {}}
        self.assertEqual(tp.clean_dictation_text("是", glossary=empty_gloss), "是")
        self.assertEqual(tp.clean_dictation_text("改", glossary=empty_gloss), "改")
        self.assertEqual(tp.clean_dictation_text("嗯", glossary=empty_gloss), "嗯")
        self.assertEqual(tp.clean_dictation_text("这样改对不对？", glossary=empty_gloss), "这样改对不对？")
        self.assertEqual(
            tp.clean_dictation_text("检查检查这个脚本，慢慢优化优化，一步步来。", glossary=empty_gloss),
            "检查检查这个脚本，慢慢优化优化，一步步来。",
        )

    def test_terminology_normalization_and_url_path_safety(self):
        empty_gloss = {"hotwords": [], "replacements": {}}
        raw = "把克劳德扣和盖特哈布的麦西批配置同步到 cloud flare，并提一个 pr，不要改 https://github.com/org/my_pr_api_client.py"
        cleaned = tp.clean_dictation_text(raw, glossary=empty_gloss)
        self.assertIn("Claude Code", cleaned)
        self.assertIn("GitHub", cleaned)
        self.assertIn("MCP", cleaned)
        self.assertIn("Cloudflare", cleaned)
        self.assertIn("PR", cleaned)
        self.assertIn("https://github.com/org/my_pr_api_client.py", cleaned)

        literal_cmd = "运行 docker run python 并检查 /tmp/杰森.json、/tmp/我我.txt、`echo  two  spaces` 和 https://example.com/hook?api=1&pr=2"
        self.assertEqual(tp.clean_dictation_text(literal_cmd, glossary=empty_gloss), literal_cmd)

    def test_user_glossary_loading_and_hotwords_merge(self):
        with tempfile.TemporaryDirectory() as td:
            gpath = Path(td) / "glossary.json"
            gpath.write_text(
                json.dumps(
                    {
                        "hotwords": ["Orca", "GetNote", "GitHub"],
                        "replacements": {"奥卡": "Orca", "盖特诺特": "GetNote"},
                    },
                    ensure_ascii=False,
                ),
                encoding="utf-8",
            )
            gloss = tp.load_user_glossary(gpath)
            self.assertEqual(gloss["replacements"]["奥卡"], "Orca")
            merged = tp.merge_hotwords_with_glossary(glossary=gloss, max_terms=64)
            self.assertEqual(merged[0], "Orca")
            self.assertEqual(merged.count("GitHub"), 1)
            cleaned = tp.clean_dictation_text("呃，在奥卡里查一下盖特诺特的记录，对吧。", glossary=gloss)
            self.assertEqual(cleaned, "在Orca里查一下GetNote的记录。")

    def test_validate_polished_text_guardrails(self):
        raw = "帮我把遥控器录音时长限制去掉，顺便优化一下语音识别和术语纠错。"
        self.assertEqual(
            tp.validate_polished_text(raw, "去掉遥控器录音时长限制，并优化语音识别与术语纠错。"),
            "去掉遥控器录音时长限制，并优化语音识别与术语纠错。",
        )
        # Reject assistant-reply leakage
        self.assertIsNone(tp.validate_polished_text(raw, "好的，我来帮你把遥控器录音时长限制去掉。"))
        # Reject runaway expansion
        self.assertIsNone(tp.validate_polished_text(raw, "这是一段被模型过度展开回答的长文本" * 12))
        # Reject severe truncation on long dictation
        long_raw = "我们需要先排查蓝牙音频超时断开的问题，然后再把长录音按静音点分段送入本地语音模型转写，最后补充完整单测并推送代码。"
        self.assertIsNone(tp.validate_polished_text(long_raw, "修一下蓝牙。"))
        # Reject polished rewrite that mutates a file path or URL
        path_raw = "帮我检查 /tmp/input.json 并同步到 https://example.com?api=1"
        self.assertIsNone(tp.validate_polished_text(path_raw, "帮我检查 /tmp/output.json 并同步到 https://example.com?api=1"))
        self.assertEqual(
            tp.validate_polished_text(path_raw, "检查 /tmp/input.json 并同步到 https://example.com?api=1。"),
            "检查 /tmp/input.json 并同步到 https://example.com?api=1。",
        )

    def test_codex_polish_success_and_fail_open_fallback(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        config_path = Path(fixture.name) / "config.toml"
        # No user config selects the default login without a TOML parser.
        self.assertFalse(config_path.exists())
        endpoints = {"OPENAI_BASE_URL", "CODEX_CHATGPT_BASE_URL"}
        env = {k: v for k, v in os.environ.items() if k not in endpoints and not k.startswith("VIBE_REMOTE_CODEX_")}
        env["VIBE_REMOTE_GLOSSARY_PATH"] = str(config_path.with_name("glossary.json"))
        isolated = patch.dict(os.environ, env, clear=True)
        isolated.start()
        self.addCleanup(isolated.stop)

        def ok_runner(cmd, _timeout):
            out_idx = cmd.index("-o") + 1
            Path(cmd[out_idx]).write_text("把 MCP 超时调大并运行测试。", encoding="utf-8")
            self.assertIn("read-only", cmd)
            self.assertIn('web_search="disabled"', cmd)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        ctrl = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=config_path, runner=ok_runner)
        res = ctrl.polish("嗯，那个，就是把麦西批超时调大然后跑测试，对吧。", timeout=10.0)
        self.assertTrue(res["ok"])
        self.assertTrue(res["polished"])
        self.assertEqual(res["text"], "把 MCP 超时调大并运行测试。")

        def timeout_runner(cmd, timeout):
            raise subprocess.TimeoutExpired(cmd, timeout)

        ctrl_timeout = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=config_path, runner=timeout_runner)
        fallback = ctrl_timeout.polish("嗯，那个，帮我看看盖特哈布的 PR，对吧。", timeout=5.0)
        self.assertFalse(fallback["ok"])
        self.assertEqual(fallback["error"], "timeout")
        self.assertEqual(fallback["text"], "帮我看看GitHub的 PR。")

        def reply_runner(cmd, _timeout):
            out_idx = cmd.index("-o") + 1
            Path(cmd[out_idx]).write_text("好的，我可以帮你修改这个问题！", encoding="utf-8")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        ctrl_guard = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=config_path, runner=reply_runner)
        guarded = ctrl_guard.polish("帮我修改一下盖特哈布的工作流配置。", timeout=5.0)
        self.assertFalse(guarded["ok"])
        self.assertEqual(guarded["error"], "guardrail-rejected")
        self.assertEqual(guarded["text"], "帮我修改一下GitHub的工作流配置。")

    def test_asr_worker_accepts_over_310s_wav_without_truncation(self):
        # 320 seconds of 8kHz mono PCM16 silence -> read_wav_pcm16 must NOT raise "WAV exceeds max duration"
        with tempfile.TemporaryDirectory() as td:
            wav_path = Path(td) / "long_320s.wav"
            sr = 8000
            n_frames = sr * 320
            with wave.open(str(wav_path), "wb") as wf:
                wf.setnchannels(1)
                wf.setsampwidth(2)
                wf.setframerate(sr)
                wf.writeframes(b"\x00\x00" * n_frames)
            pcm, out_sr = asr_worker.read_wav_pcm16(wav_path)
            self.assertEqual(out_sr, sr)
            self.assertEqual(len(pcm), n_frames * 2)


if __name__ == "__main__":
    unittest.main()
