#!/usr/bin/env python3
"""Idempotently installs VibeRemote approval hooks for Claude Code, Codex, Antigravity (agy), and Cursor.

- Preserves all existing hooks (including vibe-island-bridge and Orca agent-hooks).
- Rejects symlinked config files and acquires an exclusive sibling lock before replacing.
- Detects concurrent modifications via pre-read SHA-256 + mtime/size check before atomic rename.
- Upgrades stale VibeRemote entries instead of ignoring mismatched paths/sources/timeouts.
- Never prints or reads unrelated config keys or credentials.
"""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import tempfile

ROOT_DIR = Path(__file__).resolve().parents[1]
HOOK_SCRIPT = ROOT_DIR / "integrations" / "claude-hook.py"
MARKER = "integrations/claude-hook.py"


def _read_raw_and_fingerprint(path: Path) -> tuple[bool, int, int, int, int, str, int, bytes]:
    try:
        rfd = os.open(str(path), os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return (False, 0, 0, 0, 0, "", 0o644, b"")
    try:
        st = os.fstat(rfd)
        chunks = []
        while True:
            chunk = os.read(rfd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        raw = b"".join(chunks)
    finally:
        os.close(rfd)
    return (
        True,
        st.st_dev,
        st.st_ino,
        st.st_mtime_ns,
        st.st_size,
        hashlib.sha256(raw).hexdigest(),
        st.st_mode & 0o777,
        raw,
    )


SAFE_PY_FLAGS = {"-B", "-E", "-I", "-O", "-OO", "-P", "-S", "-s", "-u", "-q", "-v"}
PYTHON_EXE_RE = re.compile(r"^python(?:\d+(?:\.\d+)?)?$")


def _is_viberemote_script_token(tok: str) -> bool:
    if tok in (MARKER, "./" + MARKER):
        return True
    if tok.endswith("/" + ROOT_DIR.name + "/" + MARKER):
        return True
    try:
        return os.path.realpath(os.path.expanduser(tok)) == str(HOOK_SCRIPT)
    except OSError:
        return False


def _is_viberemote_command(cmd: object) -> bool:
    if not isinstance(cmd, str) or not cmd.strip():
        return False
    if any(ch in cmd for ch in ";|&><\n\r`$()"):
        return False
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        return False
    if not tokens:
        return False
    idx = 0
    if os.path.basename(tokens[0]) == "env":
        idx = 1
        while idx < len(tokens) and "=" in tokens[idx] and not tokens[idx].startswith("-"):
            idx += 1
        if idx >= len(tokens) or tokens[idx].startswith("-"):
            return False
    prog = tokens[idx]
    if _is_viberemote_script_token(prog):
        return True
    if PYTHON_EXE_RE.fullmatch(os.path.basename(prog)):
        for arg in tokens[idx + 1 :]:
            if arg.startswith("-"):
                if arg in SAFE_PY_FLAGS:
                    continue
                return False
            return _is_viberemote_script_token(arg)
    return False


def _is_viberemote_entry(entry: object) -> bool:
    if not isinstance(entry, dict):
        return False
    if _is_viberemote_command(entry.get("command")):
        return True
    for h in entry.get("hooks", []) or []:
        if isinstance(h, dict) and _is_viberemote_command(h.get("command")):
            return True
    return False


def _sync_managed_entry(entries: list, desired_entry: dict) -> tuple[list, bool]:
    kept = []
    exact_count = 0
    changed = False
    for entry in entries:
        if not isinstance(entry, dict):
            kept.append(entry)
            continue
        if isinstance(entry.get("hooks"), list):
            hooks_list = entry["hooks"]
            has_vr = any(isinstance(h, dict) and _is_viberemote_command(h.get("command")) for h in hooks_list)
            if not has_vr:
                kept.append(entry)
                continue
            if entry == desired_entry and exact_count == 0:
                kept.append(entry)
                exact_count += 1
                continue
            remaining_hooks = [
                h for h in hooks_list
                if not (isinstance(h, dict) and _is_viberemote_command(h.get("command")))
            ]
            changed = True
            if remaining_hooks:
                preserved_group = dict(entry)
                preserved_group["hooks"] = remaining_hooks
                kept.append(preserved_group)
        elif _is_viberemote_command(entry.get("command")):
            if entry == desired_entry and exact_count == 0:
                kept.append(entry)
                exact_count += 1
            else:
                changed = True
        else:
            kept.append(entry)
    if exact_count == 0:
        kept.append(desired_entry)
        changed = True
    return kept, changed


def _remove_managed_entries(entries: list) -> tuple[list, bool]:
    kept = []
    changed = False
    for entry in entries:
        if not isinstance(entry, dict):
            kept.append(entry)
            continue
        if isinstance(entry.get("hooks"), list):
            hooks_list = entry["hooks"]
            has_vr = any(isinstance(h, dict) and _is_viberemote_command(h.get("command")) for h in hooks_list)
            if not has_vr:
                kept.append(entry)
                continue
            remaining_hooks = [
                h for h in hooks_list
                if not (isinstance(h, dict) and _is_viberemote_command(h.get("command")))
            ]
            changed = True
            if remaining_hooks:
                preserved_group = dict(entry)
                preserved_group["hooks"] = remaining_hooks
                kept.append(preserved_group)
        elif _is_viberemote_command(entry.get("command")):
            changed = True
        else:
            kept.append(entry)
    return kept, changed


def _update_json_locked(path: Path, mutator, create_if_missing: bool = True) -> str:
    if path.is_symlink():
        raise RuntimeError(f"Refusing to modify symlinked config file: {path}")
    if not create_if_missing and not path.exists():
        return "not_present"
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.parent / f".{path.name}.vibe-remote.lock"
    lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        if path.is_symlink():
            raise RuntimeError(f"Refusing to modify symlinked config file: {path}")
        if not create_if_missing and not path.exists():
            return "not_present"
        fp = _read_raw_and_fingerprint(path)
        existed, dev, ino, mtime_ns, size, digest, mode, raw = fp
        data = json.loads(raw.decode("utf-8")) if existed else {}
        if not isinstance(data, dict):
            raise RuntimeError(f"Expected top-level JSON object in {path}")
        status, changed = mutator(data)
        if not changed:
            return status

        text = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
        json.loads(text)

        fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(text)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(tmp_name, mode if existed else 0o644)

            # Re-verify file identity & SHA-256 right before atomic os.replace
            cur_fp = _read_raw_and_fingerprint(path)
            if cur_fp[:6] != (existed, dev, ino, mtime_ns, size, digest):
                raise RuntimeError(f"Concurrent modification detected on {path}; aborting write")
            os.replace(tmp_name, path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
        return status
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)


def install_claude(path: Path) -> str:
    desired = {
        "matcher": "*",
        "hooks": [
            {
                "type": "command",
                "command": f'/usr/bin/python3 "{HOOK_SCRIPT}" --source claude --timeout 50',
                "timeout": 55,
            }
        ],
    }

    def mutate(data: dict) -> tuple[str, bool]:
        hooks = data.setdefault("hooks", {})
        pr = hooks.setdefault("PermissionRequest", [])
        had_old = any(_is_viberemote_entry(e) and e != desired for e in pr)
        updated, changed = _sync_managed_entry(pr, desired)
        if not changed:
            return "already_present", False
        hooks["PermissionRequest"] = updated
        return ("upgraded" if had_old else "installed"), True

    return _update_json_locked(path, mutate)


def install_codex(path: Path) -> str:
    desired = {
        "hooks": [
            {
                "command": f'/usr/bin/python3 "{HOOK_SCRIPT}" --source codex --timeout 50',
                "statusMessage": "Waiting for VibeRemote G9N9N approval",
                "timeout": 55,
                "type": "command",
            }
        ],
    }

    def mutate(data: dict) -> tuple[str, bool]:
        hooks = data.setdefault("hooks", {})
        pr = hooks.setdefault("PermissionRequest", [])
        had_old = any(_is_viberemote_entry(e) and e != desired for e in pr)
        updated, changed = _sync_managed_entry(pr, desired)
        if not changed:
            return "already_present", False
        hooks["PermissionRequest"] = updated
        return ("upgraded" if had_old else "installed"), True

    return _update_json_locked(path, mutate)


def install_agy(path: Path) -> str:
    desired_group = {
        "matcher": "run_command|write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content|call_mcp_tool",
        "hooks": [
            {
                "type": "command",
                "command": f'/usr/bin/python3 "{HOOK_SCRIPT}" --source agy --timeout 45',
                "timeout": 55,
            }
        ],
    }

    def mutate(data: dict) -> tuple[str, bool]:
        existing = data.get("vibe-remote-approval")
        block = dict(existing) if isinstance(existing, dict) else {}
        pre_list = block.get("PreToolUse") if isinstance(block.get("PreToolUse"), list) else []
        had_old = any(_is_viberemote_entry(e) and e != desired_group for e in pre_list)
        updated, changed = _sync_managed_entry(pre_list, desired_group)
        if not changed and isinstance(existing, dict) and isinstance(existing.get("PreToolUse"), list):
            return "already_present", False
        block["PreToolUse"] = updated
        data["vibe-remote-approval"] = block
        return ("upgraded" if had_old else "installed"), True

    return _update_json_locked(path, mutate)


def install_cursor(path: Path) -> str:
    desired = {
        "command": f'/usr/bin/python3 "{HOOK_SCRIPT}" --source cursor --timeout 45',
        "timeout": 55,
    }

    def mutate(data: dict) -> tuple[str, bool]:
        if "version" not in data:
            data["version"] = 1
        hooks = data.setdefault("hooks", {})
        any_changed = False
        any_upgraded = False
        for event_name in ("beforeShellExecution", "beforeMCPExecution"):
            lst = hooks.setdefault(event_name, [])
            had_old = any(_is_viberemote_entry(e) and e != desired for e in lst)
            updated, changed = _sync_managed_entry(lst, desired)
            if changed:
                hooks[event_name] = updated
                any_changed = True
                if had_old:
                    any_upgraded = True
        if not any_changed:
            return "already_present", False
        return ("upgraded" if any_upgraded else "installed"), True

    return _update_json_locked(path, mutate)


def uninstall_claude_or_codex(path: Path) -> str:
    def mutate(data: dict) -> tuple[str, bool]:
        hooks = data.get("hooks")
        if not isinstance(hooks, dict) or not isinstance(hooks.get("PermissionRequest"), list):
            return "not_present", False
        updated, changed = _remove_managed_entries(hooks["PermissionRequest"])
        if not changed:
            return "not_present", False
        hooks["PermissionRequest"] = updated
        return "removed", True

    return _update_json_locked(path, mutate, create_if_missing=False)


def uninstall_agy(path: Path) -> str:
    def mutate(data: dict) -> tuple[str, bool]:
        block = data.get("vibe-remote-approval")
        if not isinstance(block, dict):
            return "not_present", False
        pre_list = block.get("PreToolUse")
        if not isinstance(pre_list, list):
            if not block:
                del data["vibe-remote-approval"]
                return "removed", True
            return "not_present", False
        updated, changed = _remove_managed_entries(pre_list)
        if updated:
            if not changed:
                return "not_present", False
            block["PreToolUse"] = updated
            return "removed", True
        block.pop("PreToolUse", None)
        if not block:
            data.pop("vibe-remote-approval", None)
        return "removed", True

    return _update_json_locked(path, mutate, create_if_missing=False)


def uninstall_cursor(path: Path) -> str:
    def mutate(data: dict) -> tuple[str, bool]:
        hooks = data.get("hooks")
        if not isinstance(hooks, dict):
            return "not_present", False
        any_changed = False
        for event_name in ("beforeShellExecution", "beforeMCPExecution"):
            lst = hooks.get(event_name)
            if isinstance(lst, list):
                updated, changed = _remove_managed_entries(lst)
                if changed:
                    hooks[event_name] = updated
                    any_changed = True
        return ("removed" if any_changed else "not_present"), any_changed

    return _update_json_locked(path, mutate, create_if_missing=False)


def main() -> None:
    parser = argparse.ArgumentParser(description="Install or uninstall VibeRemote approval hooks across local AI tools")
    parser.add_argument("--home", type=Path, default=Path.home())
    parser.add_argument("--uninstall", action="store_true", help="Remove only VibeRemote entries while preserving other hooks")
    args = parser.parse_args()

    home = args.home
    if args.uninstall:
        results = {
            "claude": uninstall_claude_or_codex(home / ".claude" / "settings.json"),
            "codex": uninstall_claude_or_codex(home / ".codex" / "hooks.json"),
            "agy": uninstall_agy(home / ".gemini" / "config" / "hooks.json"),
            "cursor": uninstall_cursor(home / ".cursor" / "hooks.json"),
        }
        print(json.dumps({"ok": True, "action": "uninstall", "results": results}, ensure_ascii=False, indent=2))
        return

    results = {
        "claude": install_claude(home / ".claude" / "settings.json"),
        "codex": install_codex(home / ".codex" / "hooks.json"),
        "agy": install_agy(home / ".gemini" / "config" / "hooks.json"),
        "cursor": install_cursor(home / ".cursor" / "hooks.json"),
    }
    print(json.dumps({"ok": True, "action": "install", "hook_script": str(HOOK_SCRIPT), "results": results}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
