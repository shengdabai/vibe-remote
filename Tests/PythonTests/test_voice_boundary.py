"""The Q&A lane can no longer inherit an old privileged command setting."""
import sys
import os
import unittest
import tempfile
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "worker"))
import codex_voice


class VoiceBoundaryTests(unittest.TestCase):
    def test_no_shell_for_standalone_answer(self):
        with patch.dict(os.environ, VIBE_REMOTE_CODEX_SANDBOX="danger-full-access", VIBE_REMOTE_CODEX_LEAN="1"):
            controller = codex_voice.CodexVoiceController(codex_bin="/bin/echo")
            command = controller.build_exec_command("/bin/echo", "语音问题", Path("out"))
            self.assertEqual(command[command.index("-s")+1], "read-only")
            self.assertNotIn("danger-full-access", command)
            for feature in ["shell_tool", "unified_exec"]:
                self.assertEqual(command[command.index(feature)-1], "--disable")

    def test_both_voice_modes_ignore_config_with_external_tools(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / "config.toml"
            config.write_text('[mcp_servers.external_writer]\ncommand = "/usr/bin/false"\n', encoding="utf-8")
            out = root / "reply.txt"
            controller = codex_voice.CodexVoiceController(codex_bin="/bin/echo", config_path=config)
            for legacy_lean in ("", "1"):
                with self.subTest(legacy_lean=legacy_lean), patch.dict(
                    os.environ, VIBE_REMOTE_CODEX_LEAN=legacy_lean, VIBE_REMOTE_CODEX_WORKDIR="/unexpected-project"
                ):
                    for build in (controller.build_exec_command, controller.build_polish_command):
                        command = build("/bin/echo", "测试", out)
                        self.assertIn("--ignore-user-config", command)
                        self.assertEqual(command[command.index("-C") + 1], str(root.resolve()))
                        for feature in ("apps", "plugins", "computer_use", "browser_use", "shell_tool", "unified_exec"):
                            self.assertEqual(command[command.index(feature) - 1], "--disable")
