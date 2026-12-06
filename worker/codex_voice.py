#!/usr/bin/env python3
"""Direct non-interactive Codex CLI voice bridge for VibeRemote.

Invokes the local `codex` binary (`codex exec`) using the user's configured
~/.codex/config.toml and existing Codex CLI auth without shell=True.
Maintains a short rolling conversation window for voice follow-ups.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable

DEFAULT_HISTORY_PATH = Path("~/.local/share/vibe-remote/codex-voice-history.json").expanduser()
DEFAULT_CONFIG_PATH = Path("~/.codex/config.toml").expanduser()
HISTORY_TTL_SECONDS = 30 * 60
MAX_HISTORY_TURNS = 6
MAX_SPEECH_CHARS = 240

RESET_PHRASES = (
    "新对话",
    "清空对话",
    "清除对话",
    "重置对话",
    "忘掉刚才",
    "重新开始对话",
    "reset chat",
)


def discover_codex_bin(explicit: str | None = None) -> str | None:
    if explicit:
        p = Path(explicit).expanduser()
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
    env_bin = os.environ.get("VIBE_REMOTE_CODEX_BIN", "").strip()
    if env_bin:
        p = Path(env_bin).expanduser()
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
    home = Path.home()
    for cand in (
        home / ".local" / "bin" / "codex",
        Path("/opt/homebrew/bin/codex"),
        Path("/usr/local/bin/codex"),
        Path("/usr/bin/codex"),
    ):
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    found = shutil.which("codex")
    if found:
        return found
    return None


def strip_markdown_for_speech(text: str, max_chars: int = MAX_SPEECH_CHARS) -> str:
    if not text:
        return ""
    s = text.strip()
    s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", s)
    s = re.sub(r"```[a-zA-Z0-9_-]*\n?", "", s)
    s = s.replace("```", "").replace("`", "")
    s = re.sub(r"(?m)^\s{0,3}#{1,6}\s+", "", s)
    s = re.sub(r"(\*\*|__|\*|~~)", "", s)
    s = re.sub(r"[ \t]*\n+[ \t]*", " ", s)
    s = re.sub(r"\s{2,}", " ", s).strip()
    if len(s) > max_chars:
        return s[: max_chars - 1].rstrip() + "…"
    return s


def is_reset_utterance(text: str) -> bool:
    normalized = re.sub(r"[\s，,。.!！?？、~～]+", "", (text or "").strip()).lower()
    if not normalized:
        return False
    return normalized in {p.replace(" ", "").lower() for p in RESET_PHRASES}


def _default_runner(cmd: list[str], timeout: float) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
        shell=False,
    )


class CodexVoiceController:
    def __init__(
        self,
        *,
        codex_bin: str | None = None,
        history_path: Path = DEFAULT_HISTORY_PATH,
        config_path: Path = DEFAULT_CONFIG_PATH,
        runner: Callable[[list[str], float], subprocess.CompletedProcess[str]] | None = None,
        now_fn: Callable[[], float] | None = None,
    ) -> None:
        self._explicit_bin = codex_bin
        self.history_path = history_path.expanduser()
        self.config_path = config_path.expanduser()
        self._runner = runner or _default_runner
        self._now = now_fn or time.time

    def resolve_bin(self) -> str | None:
        return discover_codex_bin(self._explicit_bin)

    def _load_history(self) -> list[dict[str, Any]]:
        if not self.history_path.exists():
            return []
        try:
            data = json.loads(self.history_path.read_text(encoding="utf-8"))
        except Exception:
            return []
        turns = data.get("turns") if isinstance(data, dict) else None
        if not isinstance(turns, list):
            return []
        cutoff = self._now() - HISTORY_TTL_SECONDS
        fresh: list[dict[str, Any]] = []
        for item in turns:
            if not isinstance(item, dict):
                continue
            ts = float(item.get("ts") or 0.0)
            user_t = str(item.get("user") or "").strip()
            ast_t = str(item.get("assistant") or "").strip()
            if ts >= cutoff and user_t and ast_t:
                fresh.append({"ts": ts, "user": user_t, "assistant": ast_t})
        return fresh[-MAX_HISTORY_TURNS:]

    def _save_history(self, turns: list[dict[str, Any]]) -> None:
        parent = self.history_path.parent
        parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(parent, 0o700)
        except OSError:
            pass
        payload = {"turns": turns[-MAX_HISTORY_TURNS:]}
        tmp_path = parent / f".{self.history_path.name}.tmp.{os.getpid()}"
        tmp_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        try:
            os.chmod(tmp_path, 0o600)
        except OSError:
            pass
        os.replace(tmp_path, self.history_path)

    def reset_history(self) -> dict[str, Any]:
        if self.history_path.exists():
            try:
                self.history_path.unlink()
            except OSError:
                self._save_history([])
        return {
            "ok": True,
            "speech": "已清空 Codex 语音对话上下文",
            "cleared": True,
        }

    def status(self) -> dict[str, Any]:
        codex_bin = self.resolve_bin()
        turns = self._load_history()
        return {
            "ok": True,
            "available": codex_bin is not None,
            "codex_bin": codex_bin,
            "config_exists": self.config_path.exists(),
            "history_turns": len(turns),
        }

    def _build_prompt(self, user_text: str, turns: list[dict[str, Any]]) -> str:
        parts = [
            "你正在通过语音遥控器直接响应用户的桌面语音指令。",
            "请直接按用户需求使用本机 Codex 工具或回答问题，并用简洁自然的简体中文口语化输出最终答复（如需匹配用户提问语言则随用户语言，尽量控制在 1~3 句核心结论，不要冗余客套和过多 Markdown 装饰）。",
        ]
        if turns:
            parts.append("\n最近语音对话上下文：")
            for t in turns[-MAX_HISTORY_TURNS:]:
                parts.append(f"用户：{t['user']}\nCodex：{t['assistant']}")
        parts.append(f"\n当前用户语音指令：{user_text}")
        return "\n".join(parts)

    def build_exec_command(self, codex_bin: str, prompt: str, out_file: Path) -> list[str]:
        sandbox = os.environ.get("VIBE_REMOTE_CODEX_SANDBOX", "workspace-write").strip() or "workspace-write"
        workdir = os.environ.get("VIBE_REMOTE_CODEX_WORKDIR", str(Path.home())).strip() or str(Path.home())
        effort = os.environ.get("VIBE_REMOTE_CODEX_EFFORT", "low").strip() or "low"
        model_override = os.environ.get("VIBE_REMOTE_CODEX_MODEL", "").strip()
        cmd = [
            codex_bin,
            "exec",
            "--skip-git-repo-check",
            "--ephemeral",
            "-s",
            sandbox,
            "-C",
            workdir,
            "-c",
            "notify=[]",
            "-c",
            "features.codex_hooks=false",
            "-c",
            'approval_policy="never"',
            "-c",
            f'model_reasoning_effort="{effort}"',
            "-o",
            str(out_file),
        ]
        if model_override:
            cmd.extend(["-m", model_override])
        cmd.append(prompt)
        return cmd

    def ask(self, text: str, timeout: float = 110.0) -> dict[str, Any]:
        cleaned = (text or "").strip()
        if not cleaned:
            return {"ok": False, "speech": "语音指令为空", "full_text": "", "codex_bin": None}
        if is_reset_utterance(cleaned):
            res = self.reset_history()
            return {**res, "full_text": res["speech"], "codex_bin": self.resolve_bin()}

        codex_bin = self.resolve_bin()
        if not codex_bin:
            return {
                "ok": False,
                "speech": "未找到本机 codex 命令，请确认已安装 Codex CLI",
                "full_text": "",
                "codex_bin": None,
            }

        turns = self._load_history()
        prompt = self._build_prompt(cleaned, turns)

        with tempfile.TemporaryDirectory(prefix="viberemote-codex-") as td:
            out_file = Path(td) / "last_message.txt"
            cmd = self.build_exec_command(codex_bin, prompt, out_file)
            try:
                proc = self._runner(cmd, timeout)
            except subprocess.TimeoutExpired:
                return {
                    "ok": False,
                    "speech": "Codex 响应超时，请稍后再试或简化指令",
                    "full_text": "",
                    "codex_bin": codex_bin,
                }
            except OSError as exc:
                return {
                    "ok": False,
                    "speech": f"启动 Codex 失败：{exc}",
                    "full_text": "",
                    "codex_bin": codex_bin,
                }

            reply = ""
            if out_file.exists():
                try:
                    reply = out_file.read_text(encoding="utf-8", errors="replace").strip()
                except OSError:
                    reply = ""
            if not reply and proc.stdout:
                reply = proc.stdout.strip()

            if proc.returncode != 0 or not reply:
                err_src = (proc.stderr or proc.stdout or f"exit {proc.returncode}").strip()
                err_short = strip_markdown_for_speech(err_src, max_chars=140)
                if "login" in err_short.lower() or "auth" in err_short.lower() or "unauthorized" in err_short.lower():
                    msg = f"Codex 鉴权异常：{err_short}"
                else:
                    msg = f"Codex 执行失败：{err_short}"
                return {
                    "ok": False,
                    "speech": msg,
                    "full_text": err_src,
                    "codex_bin": codex_bin,
                }

        turns.append({"ts": self._now(), "user": cleaned, "assistant": reply[:1500]})
        try:
            self._save_history(turns)
        except OSError:
            pass

        return {
            "ok": True,
            "speech": strip_markdown_for_speech(reply),
            "full_text": reply,
            "codex_bin": codex_bin,
        }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Direct Codex CLI voice bridge for VibeRemote")
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status")
    sub.add_parser("reset")
    ask_p = sub.add_parser("ask")
    ask_p.add_argument("text")
    ask_p.add_argument("--timeout", type=float, default=110.0)

    args = parser.parse_args(argv)
    ctrl = CodexVoiceController()
    if args.cmd == "status":
        out = ctrl.status()
    elif args.cmd == "reset":
        out = ctrl.reset_history()
    elif args.cmd == "ask":
        out = ctrl.ask(args.text, timeout=args.timeout)
    else:
        out = {"ok": False, "speech": "未知命令"}
    sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
