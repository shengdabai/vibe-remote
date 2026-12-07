#!/usr/bin/env python3
"""Multi-agent local approval hook client for VibeRemote.

Supports Claude Code (`PermissionRequest`), Codex CLI / Desktop (`PermissionRequest`),
Antigravity `agy` (`PreToolUse`), and Cursor (`beforeShellExecution` / `beforeMCPExecution`).
- Zero third-party dependencies (stdlib only).
- Strict allowlist-first risk classification inspecting full tool_input.
- Arbitrary/mutating shell commands, non-allowlisted flags, shell metacharacters,
  sensitive paths (including bare relative names and symlinks), and unknown tools
  are strictly classified destructive/unknown (keyboard-only).
- Verifies peer UID via Darwin LOCAL_PEERCRED and self-enforces refusal on allow.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import socket
import stat
import struct
import sys
import uuid


DEFAULT_SOCKET_PATH = Path.home() / ".cache" / "vibe-remote" / "ipc.sock"

SENSITIVE_PATH_PATTERNS = [
    r"(^|/)\.env(\.|$)",
    r"(^|/)\.ssh(/|$)",
    r"(^|/)id_rsa",
    r"(^|/)id_ed25519",
    r"oauth_creds",
    r"mcp_oauth_tokens",
    r"credentials\.",
    r"secrets\.",
    r"(^|/)auth\.json$",
    r"\.key$",
    r"\.pem$",
    r"\.p12$",
    r"(^|/)\.aws(/|$)",
    r"(^|/)\.npmrc$",
    r"(^|/)\.gemini(/|$)",
    r"(^|/)\.codex(/|$)",
    r"(^|/)\.claude(/|$)",
    r"keychain",
]

SHELL_META_RE = re.compile(r"[;&|`$><\n\r\\]")

LOW_RISK_TOOLS = {
    "Read", "Glob", "Grep", "LS", "Search", "View",
    "read_file", "list_dir", "grep_search", "find_by_name", "view_file",
}
ELEVATED_FILE_TOOLS = {
    "Write", "Edit", "MultiEdit", "NotebookEdit",
    "apply_patch", "write_file", "write_to_file", "edit_file",
    "replace_file_content", "multi_replace_file_content",
}
SHELL_TOOLS = {"Bash", "exec_command", "shell", "shell_command", "run_command"}

SOURCE_HOOK_MODES = {
    "claude": "permission_request",
    "codex": "permission_request",
    "agy": "pre_tool_use",
    "cursor": "pre_tool_use",
}


def _collect_strings(obj, out: list[str]):
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, dict):
        for k, v in obj.items():
            out.append(str(k))
            _collect_strings(v, out)
    elif isinstance(obj, list):
        for item in obj:
            _collect_strings(item, out)


def _contains_sensitive_path(strings: list[str], base_dirs: list[str] | None = None) -> bool:
    tokens: list[str] = []
    for s in strings:
        tokens.append(s)
        tokens.extend(s.split())
    bases = [b for b in (base_dirs or []) if isinstance(b, str) and b.strip()]
    for s in tokens:
        candidates = [s]
        try:
            expanded = os.path.expanduser(s)
            candidates.append(expanded)
            candidates.append(os.path.realpath(expanded))
            if not os.path.isabs(expanded):
                for bdir in bases:
                    joined = os.path.join(os.path.expanduser(bdir), expanded)
                    candidates.append(joined)
                    candidates.append(os.path.realpath(joined))
        except OSError:
            pass
        for cand in candidates:
            for pat in SENSITIVE_PATH_PATTERNS:
                if re.search(pat, cand, flags=re.IGNORECASE):
                    return True
    return False


def _is_safe_read_only_bash(tokens: list[str]) -> bool:
    """Validates read-only commands without mutating or destructive flags."""
    if not tokens:
        return False
    cmd = tokens[0]
    args = tokens[1:]
    if cmd in ("pwd", "whoami", "date"):
        return len(args) == 0
    if cmd == "uname":
        return all(a in ("-a", "-m", "-n", "-p", "-r", "-s", "-v") for a in args)
    if cmd == "which":
        return len(args) == 1 and bool(re.fullmatch(r"[A-Za-z0-9._-]+", args[0]))
    if cmd == "ls":
        return all(
            (not a.startswith("-")) or a in ("-l", "-a", "-la", "-al", "-h", "-lh", "-hl", "-1", "-F", "-G")
            for a in args
        )
    if cmd in ("wc", "cat", "head", "tail", "rg"):
        return not any(a in ("-i", "--in-place") for a in args)
    if cmd == "git" and args:
        sub = args[0]
        rest = args[1:]
        if sub == "status":
            return all(a in ("-s", "--short", "-b", "--branch", "-sb", "--porcelain", "-u", "-uno") or not a.startswith("-") for a in rest)
        if sub in ("log", "show", "rev-parse"):
            return True
        if sub == "diff":
            return not any(a == "--output" or a.startswith("--output=") for a in rest)
        if sub == "branch":
            forbidden = {"-d", "-D", "-m", "-M", "-c", "-C", "-f", "--delete", "--force", "--move", "--copy"}
            return not any(a in forbidden for a in rest)
    return False


def _is_standard_dev_bash(tokens: list[str]) -> bool:
    """Validates common non-destructive dev/build/test/git-local commands as elevated."""
    if not tokens:
        return False
    cmd = tokens[0]
    args = tokens[1:]
    forbidden_flags = {"-rf", "-fr", "--force", "-f", "--hard", "--delete", "-D"}
    if any(a in forbidden_flags for a in args):
        return False
    if cmd == "swift" and args and args[0] in ("test", "build", "package"):
        return True
    if cmd in ("pytest", "make"):
        return True
    if cmd in ("python", "python3") and len(args) >= 2 and args[0] == "-m" and args[1] in ("unittest", "pytest"):
        return True
    if cmd in ("npm", "pnpm", "yarn", "bun") and args and args[0] in ("test", "run", "build", "lint", "check", "typecheck", "dev"):
        return True
    if cmd == "cargo" and args and args[0] in ("test", "build", "check", "clippy", "fmt"):
        return True
    if cmd == "go" and args and args[0] in ("test", "build", "vet", "fmt"):
        return True
    if cmd in ("mkdir", "touch", "cp"):
        return True
    if cmd == "git" and args:
        sub = args[0]
        rest = args[1:]
        if sub in ("add", "commit", "fetch", "checkout", "switch"):
            return True
        if sub == "stash" and not any(a in ("drop", "clear") for a in rest):
            return True
    return False


def normalize_payload(raw: dict, source: str = "claude") -> dict:
    """Normalizes Claude, Codex, Antigravity (agy), and Cursor payloads into unified fields."""
    if not isinstance(raw, dict):
        return {}
    hook_event = raw.get("hook_event_name") or raw.get("hookEventName")
    mcp_server = raw.get("mcp_server_name") or raw.get("mcpServerName")
    is_mcp = (hook_event == "beforeMCPExecution") or bool(mcp_server)
    cwd = raw.get("cwd") or raw.get("working_directory")
    workspace_roots = raw.get("workspacePaths") or raw.get("workspace_roots")

    if source == "agy" and isinstance(raw.get("toolCall"), dict):
        tc = raw["toolCall"]
        return {
            "tool_name": tc.get("name") or "Unknown",
            "tool_input": tc.get("args") if tc.get("args") is not None else {},
            "session_id": raw.get("conversationId") or raw.get("session_id") or "agy",
            "hook_event_name": hook_event,
            "mcp_server_name": mcp_server,
            "cwd": cwd,
            "workspace_roots": workspace_roots,
            "_is_mcp": is_mcp or (tc.get("name") == "call_mcp_tool"),
        }
    if source == "cursor":
        if "tool_name" not in raw and "toolName" not in raw and "command" in raw:
            return {
                "tool_name": "Bash",
                "tool_input": {"command": raw.get("command")},
                "session_id": raw.get("conversation_id") or raw.get("generation_id") or "cursor",
                "hook_event_name": hook_event,
                "mcp_server_name": mcp_server,
                "cwd": cwd,
                "workspace_roots": workspace_roots,
                "_is_mcp": is_mcp,
            }
        return {
            "tool_name": raw.get("tool_name") or raw.get("toolName") or "Unknown",
            "tool_input": raw.get("tool_input") or raw.get("toolInput") or {},
            "session_id": raw.get("conversation_id") or raw.get("session_id") or "cursor",
            "hook_event_name": hook_event,
            "mcp_server_name": mcp_server,
            "cwd": cwd,
            "workspace_roots": workspace_roots,
            "_is_mcp": is_mcp,
        }
    return raw


def _extract_shell_command(tool_input: object) -> str | list[str] | None:
    if not isinstance(tool_input, dict):
        return None
    for key in ("command", "cmd", "CommandLine"):
        val = tool_input.get(key)
        if val is not None:
            return val
    return None


def _collect_base_dirs(payload: dict, tool_input: object) -> list[str]:
    base_dirs: list[str] = []
    if isinstance(tool_input, dict):
        for key in ("workdir", "Cwd", "cwd"):
            val = tool_input.get(key)
            if isinstance(val, str) and val.strip():
                base_dirs.append(val)
    for key in ("cwd", "working_directory"):
        val = payload.get(key)
        if isinstance(val, str) and val.strip():
            base_dirs.append(val)
    for key in ("workspacePaths", "workspace_roots"):
        vals = payload.get(key)
        if isinstance(vals, list):
            for item in vals:
                if isinstance(item, str) and item.strip():
                    base_dirs.append(item)
    return base_dirs


def classify_risk(payload: dict) -> tuple[str, str, str]:
    tool_name = str(payload.get("tool_name") or payload.get("toolName") or "Unknown")
    tool_input = payload.get("tool_input") or payload.get("toolInput") or {}
    base_dirs = _collect_base_dirs(payload, tool_input)

    all_strings: list[str] = []
    _collect_strings(tool_input, all_strings)
    full_serialized = json.dumps(tool_input, ensure_ascii=False, sort_keys=True)

    if isinstance(tool_input, dict):
        display_summary = (
            tool_input.get("command")
            or tool_input.get("cmd")
            or tool_input.get("CommandLine")
            or tool_input.get("TargetFile")
            or tool_input.get("AbsolutePath")
            or tool_input.get("Path")
            or tool_input.get("file_path")
            or tool_input.get("path")
            or tool_input.get("url")
            or full_serialized
        )
    else:
        display_summary = str(tool_input)
    display_summary = str(display_summary)

    # 1. Any sensitive path (including bare relative files or symlinks) -> destructive
    if _contains_sensitive_path(all_strings, base_dirs=base_dirs):
        return tool_name, display_summary, "destructive"

    # 2. External / MCP tools: classify as elevated (sensitive paths already checked above)
    if (
        payload.get("_is_mcp")
        or payload.get("hook_event_name") == "beforeMCPExecution"
        or payload.get("mcp_server_name")
        or tool_name == "call_mcp_tool"
        or tool_name.startswith("mcp__")
    ):
        mcp_summary = display_summary if display_summary.startswith("[MCP] ") else f"[MCP] {display_summary}"
        return tool_name, mcp_summary, "elevated"

    # 3. Read-only tools (must carry explicit non-empty path/query/pattern target in dict)
    if tool_name in LOW_RISK_TOOLS:
        read_target_keys = (
            "file_path", "path", "Path", "AbsolutePath", "TargetFile",
            "DirectoryPath", "pattern", "Query", "SearchPath", "query",
        )
        if isinstance(tool_input, dict) and any(
            isinstance(tool_input.get(k), str) and tool_input.get(k, "").strip()
            for k in read_target_keys
        ):
            return tool_name, display_summary, "low"
        return tool_name, display_summary, "unknown"

    # 4. File-edit tools
    if tool_name in ELEVATED_FILE_TOOLS:
        return tool_name, display_summary, "elevated"

    # 5. Shell / Bash: parse operands safely; read-only -> low, standard dev -> elevated, other/meta -> destructive
    if tool_name in SHELL_TOOLS:
        raw_cmd = _extract_shell_command(tool_input)
        if isinstance(raw_cmd, list):
            if not raw_cmd or not all(isinstance(x, str) and x for x in raw_cmd):
                return tool_name, display_summary, "destructive"
            joined = " ".join(raw_cmd)
            if any(SHELL_META_RE.search(tok) for tok in raw_cmd):
                return tool_name, joined, "destructive"
            tokens = list(raw_cmd)
            cmd_display = joined
        elif isinstance(raw_cmd, str):
            if not raw_cmd.strip():
                return tool_name, display_summary, "destructive"
            if SHELL_META_RE.search(raw_cmd):
                return tool_name, raw_cmd, "destructive"
            try:
                tokens = shlex.split(raw_cmd)
            except ValueError:
                return tool_name, raw_cmd, "destructive"
            cmd_display = raw_cmd
        else:
            return tool_name, display_summary, "destructive"

        if _contains_sensitive_path(tokens, base_dirs=base_dirs):
            return tool_name, cmd_display, "destructive"
        if _is_safe_read_only_bash(tokens):
            return tool_name, cmd_display, "low"
        if _is_standard_dev_bash(tokens):
            return tool_name, cmd_display, "elevated"
        return tool_name, cmd_display, "destructive"

    return tool_name, display_summary, "unknown"


def verify_socket_ownership(sock_path: Path) -> bool:
    try:
        dir_st = sock_path.parent.lstat()
        st = sock_path.lstat()
    except OSError:
        return False
    if dir_st.st_uid != os.getuid() or (dir_st.st_mode & 0o077) != 0:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    if st.st_uid != os.getuid():
        return False
    if (st.st_mode & 0o077) != 0:
        return False
    return True


def verify_connected_peer_uid(sock: socket.socket) -> bool:
    """Verifies the connected Unix-socket peer belongs to the current user via Darwin LOCAL_PEERCRED."""
    if sys.platform != "darwin":
        return True
    try:
        # SOL_LOCAL = 0, LOCAL_PEERCRED = 1 -> struct xucred { u_int cr_version; uid_t cr_uid; ... }
        cred = sock.getsockopt(0, 1, 76)
        if len(cred) < 8:
            return False
        _, peer_uid = struct.unpack("II", cred[:8])
        return peer_uid == os.getuid()
    except OSError:
        return False


def format_source_output(decision: str, source: str, message: str | None = None) -> dict | None:
    if decision not in ("allow", "deny"):
        return None
    msg = re.sub(r"[\x00-\x1f\x7f]", " ", (message or "")).strip()[:2000]
    if source in ("claude", "codex"):
        decision_obj: dict[str, str] = {"behavior": decision}
        if decision == "deny" and msg:
            decision_obj["message"] = msg
        return {
            "hookSpecificOutput": {
                "hookEventName": "PermissionRequest",
                "decision": decision_obj,
            }
        }
    if source == "agy":
        return {
            "decision": decision,
            "reason": msg or f"{'Approved' if decision == 'allow' else 'Denied'} via VibeRemote G9N9N",
        }
    if source == "cursor":
        out: dict[str, str] = {"permission": decision}
        if decision == "deny" and msg:
            out["user_message"] = msg
            out["agent_message"] = msg
        return out
    return None


def query_status(
    socket_path: Path = DEFAULT_SOCKET_PATH,
    timeout_seconds: float = 2.0,
) -> dict | None:
    if not verify_socket_ownership(socket_path):
        return None
    sock = None
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout_seconds)
        sock.connect(str(socket_path))
        if not verify_socket_ownership(socket_path) or not verify_connected_peer_uid(sock):
            return None
        sock.sendall((json.dumps({"v": 1, "op": "status"}) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                return None
            buf += chunk
        line = buf.split(b"\n", 1)[0].decode("utf-8", errors="replace")
        snap = json.loads(line)
        return snap if isinstance(snap, dict) else None
    except (OSError, json.JSONDecodeError):
        return None
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


def _format_workspace_label(base_dirs: list[str]) -> str | None:
    home_str = str(Path.home())
    for raw_dir in base_dirs:
        if not isinstance(raw_dir, str) or not raw_dir.strip():
            continue
        expanded = os.path.expanduser(raw_dir)
        try:
            canonical = os.path.realpath(expanded)
        except OSError:
            canonical = os.path.abspath(expanded)
        if canonical == home_str or canonical.startswith(home_str + os.sep):
            display = "~" + canonical[len(home_str):]
        else:
            display = canonical
        display_safe = re.sub(r"[\r\n\t\x00-\x1f\x7f]", " ", display).strip()
        if len(display) <= 60 and display_safe == display:
            return display_safe
        parts = [p for p in Path(canonical).parts if p and p != os.sep]
        raw_tail = "/".join(parts[-2:]) if parts else os.sep
        tail_safe = re.sub(r"[\r\n\t\x00-\x1f\x7f]", " ", raw_tail).strip() or os.sep
        digest = hashlib.sha256(canonical.encode("utf-8")).hexdigest()[:6]
        suffix = f" [{digest}]"
        max_tail = 80 - len(suffix) - 2
        short_tail = tail_safe[-max_tail:] if len(tail_safe) > max_tail else tail_safe
        return f"…/{short_tail}{suffix}"
    return None


def build_wire_request(
    payload: dict,
    source: str = "claude",
    hook_mode: str | None = None,
    timeout_seconds: float = 25.0,
    request_id: str | None = None,
) -> tuple[dict, str]:
    mode = hook_mode or SOURCE_HOOK_MODES.get(source, "permission_request")
    normalized = normalize_payload(payload, source=source)
    tool_name, summary, risk = classify_risk(normalized)
    tool_input = normalized.get("tool_input") or normalized.get("toolInput") or {}
    base_dirs = _collect_base_dirs(normalized, tool_input)
    workspace = _format_workspace_label(base_dirs)
    req_id = request_id or str(uuid.uuid4())
    session_id = str(normalized.get("session_id") or normalized.get("sessionId") or source)
    wire_req: dict = {
        "v": 1,
        "request_id": req_id,
        "session_id": session_id,
        "tool_name": tool_name,
        "summary": summary[:320],
        "risk": risk,
        "timeout_seconds": timeout_seconds,
        "source": source,
        "hook_mode": mode,
    }
    if workspace:
        wire_req["workspace"] = workspace
    return wire_req, risk


def request_remote_decision(
    payload: dict,
    socket_path: Path = DEFAULT_SOCKET_PATH,
    timeout_seconds: float = 25.0,
    source: str = "claude",
    hook_mode: str | None = None,
) -> dict | None:
    mode = hook_mode or SOURCE_HOOK_MODES.get(source, "permission_request")
    if mode == "pre_tool_use" and os.environ.get("VIBE_REMOTE_DISABLE_PRETOOL") == "1":
        if source == "agy":
            return {"decision": "ask", "reason": "VibeRemote PreToolUse disabled"}
        return None

    wire_req, risk = build_wire_request(
        payload,
        source=source,
        hook_mode=mode,
        timeout_seconds=timeout_seconds,
    )
    if wire_req.get("tool_name") == "AskUserQuestion":
        if source == "agy":
            return {"decision": "ask", "reason": "Interactive question handled in terminal"}
        return None
    request_id = wire_req["request_id"]

    if not verify_socket_ownership(socket_path):
        if source == "agy":
            return {"decision": "ask", "reason": "VibeRemote daemon unavailable"}
        return None

    strict_keyboard_only = os.environ.get("VIBE_REMOTE_STRICT_KEYBOARD_ONLY") == "1"

    # When strict keyboard-only mode is requested, return 0ms passthrough for destructive/unknown in PreToolUse mode.
    if strict_keyboard_only and mode == "pre_tool_use" and risk not in ("low", "elevated"):
        if source == "agy":
            return {"decision": "force_ask", "reason": "High-risk/unknown tool requires keyboard confirmation"}
        return None

    agy_ask = {"decision": "ask", "reason": "Fallback to Antigravity confirmation"} if source == "agy" else None
    sock = None
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout_seconds)
        sock.connect(str(socket_path))
        if not verify_socket_ownership(socket_path) or not verify_connected_peer_uid(sock):
            return agy_ask
        sock.sendall((json.dumps(wire_req, ensure_ascii=False) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                return agy_ask
            buf += chunk
        line = buf.split(b"\n", 1)[0].decode("utf-8", errors="replace")
        resp = json.loads(line)
        if not isinstance(resp, dict) or resp.get("request_id") != request_id:
            return agy_ask
        decision = resp.get("decision")
        if decision == "passthrough":
            return agy_ask
        if decision not in ("allow", "deny"):
            return agy_ask
        if decision == "allow" and strict_keyboard_only and risk not in ("low", "elevated"):
            return {"decision": "force_ask", "reason": "High-risk/unknown tool requires keyboard confirmation"} if source == "agy" else None
        raw_message = resp.get("message")
        message = raw_message if isinstance(raw_message, str) else None
        return format_source_output(decision, source, message=message)
    except (OSError, json.JSONDecodeError):
        return agy_ask
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


def main():
    parser = argparse.ArgumentParser(description="VibeRemote multi-agent approval hook client")
    parser.add_argument("--source", choices=("claude", "codex", "agy", "cursor"), default="claude")
    parser.add_argument("--timeout", type=float, default=None)
    parser.add_argument("--status", action="store_true", help="Query running VibeRemote daemon status over IPC")
    args = parser.parse_args()

    sock_env = os.environ.get("VIBE_REMOTE_IPC_SOCKET")
    sock_path = Path(sock_env) if sock_env else DEFAULT_SOCKET_PATH

    if args.status:
        snap = query_status(socket_path=sock_path)
        if snap is None:
            print(json.dumps({"v": 1, "ok": False, "error": "ipc_unavailable"}, ensure_ascii=False))
            sys.exit(1)
        print(json.dumps(snap, ensure_ascii=False, indent=2))
        sys.exit(0 if snap.get("ok") else 1)

    raw = sys.stdin.read().strip()
    if not raw:
        if args.source == "cursor":
            print(json.dumps({"permission": "ask"}))
        elif args.source == "agy":
            print(json.dumps({"decision": "force_ask", "reason": "Empty hook payload"}))
        return
    try:
        payload = json.loads(raw)
    except json.JSONDecodeError:
        if args.source == "cursor":
            print(json.dumps({"permission": "ask"}))
        elif args.source == "agy":
            print(json.dumps({"decision": "force_ask", "reason": "Invalid hook payload"}))
        return

    default_timeout = 45.0 if SOURCE_HOOK_MODES.get(args.source) == "pre_tool_use" else 50.0
    timeout = args.timeout if args.timeout is not None else float(os.environ.get("VIBE_REMOTE_HOOK_TIMEOUT", str(default_timeout)))
    out = request_remote_decision(payload, socket_path=sock_path, timeout_seconds=timeout, source=args.source)
    if out is not None:
        print(json.dumps(out, ensure_ascii=False))
    elif args.source == "cursor":
        print(json.dumps({"permission": "ask"}))
    elif args.source == "agy":
        print(json.dumps({"decision": "ask", "reason": "Fallback to Antigravity confirmation"}))


if __name__ == "__main__":
    main()
