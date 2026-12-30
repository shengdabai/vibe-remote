#!/usr/bin/env python3
"""Modular multi-device control backends for VibeRemote.

Provides zero-shell=True controllers for:
- AndroidPhoneBackend: USB & Wi-Fi ADB with strict ro.product.model verification
- MacComputerBackend: Local macOS & BatchMode SSH remote Mac control (BetterDisplay volume fallback)
- IPhoneMirrorBackend: macOS iPhone Mirroring (com.apple.ScreenContinuity) & Shortcuts bridge
"""
from __future__ import annotations

import base64
import contextlib
import json
import os
import re
import shlex
import signal
import stat
import subprocess
import sys
import threading
import time
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Callable


ADB_BIN = "/opt/homebrew/bin/adb"
BETTER_DISPLAY_BIN = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
PMSET_BIN = "/usr/bin/pmset"
CAFFEINATE_BIN = "/usr/bin/caffeinate"
SSH_BIN = "/usr/bin/ssh"
OSASCRIPT_BIN = "/usr/bin/osascript"
OPEN_BIN = "/usr/bin/open"
PBCOPY_BIN = "/usr/bin/pbcopy"
PBPASTE_BIN = "/usr/bin/pbpaste"
SHORTCUTS_BIN = "/usr/bin/shortcuts"
SCREENCAPTURE_BIN = "/usr/sbin/screencapture"
HS_BIN = "/opt/homebrew/bin/hs"

IPHONE_MIRROR_APP = "iPhone Mirroring"
IPHONE_MIRROR_BUNDLE_ID = "com.apple.ScreenContinuity"
ALLOWED_MIRROR_BASENAMES = {"phone-on-portrait.sh", "scrcpy"}

SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,48}$")
SAFE_HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.:-]{0,99}$")
SAFE_ALIAS_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.-]{0,99}$")
SAFE_PKG_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+$")
SAFE_APP_NAME_RE = re.compile(r"^[A-Za-z0-9\u4e00-\u9fff ._+&-]{1,64}$")
SAFE_SHORTCUT_RE = re.compile(r"^[A-Za-z0-9\u4e00-\u9fff ._+-]{1,64}$")
SAFE_DISPLAY_NAME_RE = re.compile(r"^[A-Za-z0-9 ._+()-]{1,64}$")

DEFAULT_CAPTURES_DIR = Path.home() / ".local" / "share" / "vibe-remote" / "captures"
SSH_CONTROL_DIR = Path.home() / ".cache" / "vr"

ANDROID_APP_ALIASES: dict[str, str] = {
    "微信": "com.tencent.mm",
    "wechat": "com.tencent.mm",
    "抖音": "com.ss.android.ugc.aweme",
    "douyin": "com.ss.android.ugc.aweme",
    "tiktok": "com.zhiliaoapp.musically",
    "红果短剧": "com.phoenix.read",
    "红果免费短剧": "com.phoenix.read",
    "红果": "com.phoenix.read",
    "短剧": "com.phoenix.read",
    "汽水音乐": "com.luna.music",
    "汽水": "com.luna.music",
    "豆包": "com.larus.nova",
    "豆包ai": "com.larus.nova",
    "豆包爱学": "com.larus.doubaom",
    "蚂蚁健康": "com.antgroup.aijk.android",
    "mixin": "one.mixin.messenger",
    "小红书": "com.xingin.xhs",
    "xhs": "com.xingin.xhs",
    "b站": "tv.danmaku.bili",
    "哔哩哔哩": "tv.danmaku.bili",
    "bilibili": "tv.danmaku.bili",
    "万能遥控": "com.duokan.phone.remotecontroller",
    "小米万能遥控": "com.duokan.phone.remotecontroller",
    "miremote": "com.duokan.phone.remotecontroller",
    "设置": "com.android.settings",
    "settings": "com.android.settings",
    "相机": "com.huawei.camera",
    "camera": "com.android.camera",
    "图库": "com.android.gallery3d",
    "相册": "com.android.gallery3d",
    "浏览器": "com.android.browser",
    "华为浏览器": "com.huawei.browser",
    "browser": "com.android.browser",
    "备忘录": "com.example.android.notepad",
    "记事本": "com.example.android.notepad",
    "文件管理": "com.huawei.filemanager",
    "时钟": "com.android.deskclock",
    "闹钟": "com.android.deskclock",
    "日历": "com.android.calendar",
    "短信": "com.android.mms",
    "信息": "com.android.mms",
    "联系人": "com.android.contacts",
    "通讯录": "com.android.contacts",
    "计算器": "com.huawei.calculator",
    "天气": "com.huawei.android.totemweather",
    "录音机": "com.android.soundrecorder",
    "录音": "com.android.soundrecorder",
    "飞书": "com.ss.android.lark",
    "lark": "com.ss.android.lark",
    "chrome": "com.android.chrome",
    "youtube": "com.google.android.youtube",
    "油管": "com.google.android.youtube",
    "termux": "com.termux",
    "淘宝": "com.taobao.taobao",
    "支付宝": "com.eg.android.AlipayGphone",
    "高德地图": "com.autonavi.minimap",
    "网易云音乐": "com.netease.cloudmusic",
    "qq音乐": "com.tencent.qqmusic",
}

PROTECTED_ANDROID_PACKAGES: set[str] = {
    "android",
    "com.android.systemui",
    "com.android.settings",
    "com.android.phone",
    "com.huawei.android.launcher",
    "com.huawei.systemmanager",
    "com.huawei.ohos.inputmethod",
    "com.viberemote.ir",
}

MAC_APP_ALIASES: dict[str, str] = {
    "微信": "WeChat",
    "wechat": "WeChat",
    "飞书": "Feishu",
    "feishu": "Feishu",
    "lark": "Lark",
    "访达": "Finder",
    "finder": "Finder",
    "终端": "Terminal",
    "terminal": "Terminal",
    "iterm": "iTerm",
    "iterm2": "iTerm",
    "chrome": "Google Chrome",
    "谷歌浏览器": "Google Chrome",
    "谷歌": "Google Chrome",
    "google chrome": "Google Chrome",
    "浏览器": "Safari",
    "safari": "Safari",
    "备忘录": "Notes",
    "苹果备忘录": "Notes",
    "notes": "Notes",
    "音乐": "Music",
    "music": "Music",
    "设置": "System Settings",
    "系统设置": "System Settings",
    "parsec": "Parsec",
    "iphone镜像": "iPhone Mirroring",
    "iphone 镜像": "iPhone Mirroring",
    "手机镜像": "iPhone Mirroring",
    "ghostty": "Ghostty",
    "cursor": "Cursor",
    "antigravity": "Antigravity",
    "agy": "Antigravity",
    "orca": "Orca",
    "虎鲸": "Orca",
    "vscode": "Visual Studio Code",
    "vs code": "Visual Studio Code",
    "xcode": "Xcode",
    "chatgpt": "ChatGPT",
    "claude": "Claude",
    "codex": "Codex",
    "gemini": "Gemini",
    "信息": "Messages",
    "短信": "Messages",
    "messages": "Messages",
    "邮件": "Mail",
    "mail": "Mail",
    "提醒事项": "Reminders",
    "reminders": "Reminders",
    "日历": "Calendar",
    "calendar": "Calendar",
    "obsidian": "Obsidian",
    "黑曜石": "Obsidian",
    "notion": "Notion",
    "文本编辑": "TextEdit",
    "textedit": "TextEdit",
    "pages": "Pages",
    "slack": "Slack",
    "telegram": "Telegram",
    "电报": "Telegram",
    "聚焦搜索": "Spotlight",
    "spotlight": "Spotlight",
}

MAC_APP_FALLBACK_NAMES: dict[str, list[str]] = {
    "Notes": ["Notes", "备忘录"],
    "WeChat": ["WeChat", "微信"],
    "Feishu": ["Feishu", "Lark", "飞书"],
    "Lark": ["Lark", "Feishu", "飞书"],
    "Safari": ["Safari", "Safari浏览器"],
    "Calendar": ["Calendar", "日历"],
    "Reminders": ["Reminders", "提醒事项"],
    "Messages": ["Messages", "信息"],
    "TextEdit": ["TextEdit", "文本编辑"],
    "Finder": ["Finder", "访达"],
    "iTerm": ["iTerm", "iTerm2"],
    "Visual Studio Code": ["Visual Studio Code", "Code"],
}

MAC_BROWSER_APPS: set[str] = {
    "Safari",
    "Google Chrome",
    "Arc",
    "Brave Browser",
    "Firefox",
    "Microsoft Edge",
}

MAC_PURE_TERMINAL_APPS: set[str] = {
    "Terminal",
    "iTerm",
    "iTerm2",
    "Ghostty",
    "Warp",
    "WezTerm",
    "Kitty",
    "Orca",
}

MAC_NEW_DOC_APPS: set[str] = {
    "Notes",
    "TextEdit",
    "Pages",
    "Obsidian",
    "Bear",
    "Notion",
    "Craft",
    "Typora",
    "Sublime Text",
    "Visual Studio Code",
    "Cursor",
}


def _sanitize_for_terminal(text: str) -> str:
    """Equivalent of Swift TextSanitizer.sanitizeForTerminal: strip controls and flatten tabs/newlines."""
    out: list[str] = []
    for ch in text:
        code = ord(ch)
        if ch in ("\r", "\n", "\t"):
            out.append(" ")
        elif (code < 0x20) or (0x7F <= code <= 0x9F):
            continue
        else:
            out.append(ch)
    collapsed = re.sub(r"[ ]{2,}", " ", "".join(out))
    return collapsed.strip()


def _sanitize_for_desktop_composer(text: str) -> str:
    """Equivalent of Swift TextSanitizer.sanitizeForDesktopComposer: preserve legitimate newlines/tabs, strip unsafe C0/C1 controls."""
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    out: list[str] = []
    for ch in normalized:
        code = ord(ch)
        if ch in ("\n", "\t"):
            out.append(ch)
        elif (code < 0x20) or (0x7F <= code <= 0x9F):
            continue
        else:
            out.append(ch)
    return "".join(out).strip(" \t\n")

ADB_KEYCODES: dict[str, tuple[int, str]] = {
    "home": (3, "已返回主页"),
    "back": (4, "已返回"),
    "recents": (187, "已打开多任务"),
    "ok": (23, "已确认"),
    "dpad_up": (19, "向上"),
    "dpad_down": (20, "向下"),
    "dpad_left": (21, "向左"),
    "dpad_right": (22, "向右"),
    "volume_up": (24, "音量 +"),
    "volume_down": (25, "音量 -"),
    "mute": (164, "已切换静音"),
    "play_pause": (85, "播放 / 暂停"),
    "next": (87, "下一首"),
    "prev": (88, "上一首"),
    "wake": (224, "屏幕已唤醒"),
    "sleep": (223, "屏幕已熄屏"),
    "off": (223, "屏幕已熄屏"),
}


class FleetError(Exception):
    def __init__(self, speech: str):
        super().__init__(speech)
        self.speech = speech


CLIPBOARD_RESTORE_FAILED_SENTINEL = "VR_CLIPBOARD_RESTORE_FAILED"


class CancelledWithRestoreError(SystemExit):
    """Terminal SIGTERM cancellation that also surfaces a clipboard restore failure."""

    def __init__(self, code: int = 143, speech: str = "剪贴板恢复失败，且操作被中断"):
        super().__init__(code)
        self.speech = speech
        self.restore_failed = True


class _ShutdownToken:
    __slots__ = ("cancelled",)

    def __init__(self) -> None:
        self.cancelled = False


class _ClipboardState:
    __slots__ = ("interruptible_body", "term_received")

    def __init__(self) -> None:
        self.interruptible_body = False
        self.term_received = False


_ACTIVE_CHILD_PROCS: set[subprocess.Popen[Any]] = set()
_IN_CHILD_SPAWN = False
_DEFERRED_SIGTERM = False
_SHUTTING_DOWN = False
_IN_CLIPBOARD_RESTORE = 0
_SHUTDOWN_TOKEN: _ShutdownToken | None = None
_THREAD_LOCAL = threading.local()


def current_shutdown_token() -> _ShutdownToken | None:
    tok = getattr(_THREAD_LOCAL, "shutdown_token", None)
    return tok if tok is not None else _SHUTDOWN_TOKEN


def is_shutting_down() -> bool:
    tok = current_shutdown_token()
    return bool(_SHUTTING_DOWN or (tok is not None and tok.cancelled))


@contextlib.contextmanager
def bind_shutdown_token(token: _ShutdownToken | None):
    prev = getattr(_THREAD_LOCAL, "shutdown_token", None)
    _THREAD_LOCAL.shutdown_token = token
    try:
        yield
    finally:
        _THREAD_LOCAL.shutdown_token = prev


def _pgid_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _kill_proc_tree(proc: subprocess.Popen[Any], grace: float = 0.15, *, reap: bool = True) -> None:
    pgid = proc.pid
    try:
        os.killpg(pgid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError, OSError):
        if proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass
    deadline = time.monotonic() + max(0.0, grace)
    while time.monotonic() < deadline:
        if not _pgid_alive(pgid) and proc.poll() is not None:
            break
        time.sleep(0.02)
    if _pgid_alive(pgid) or proc.poll() is None:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            if proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass
    if reap and proc.poll() is None:
        try:
            proc.wait(timeout=1.0)
        except (OSError, subprocess.TimeoutExpired):
            pass


def terminate_active_children() -> None:
    procs: list[subprocess.Popen[Any]] = []
    for _ in range(5):
        try:
            procs = list(_ACTIVE_CHILD_PROCS)
            break
        except RuntimeError:
            continue
    for proc in procs:
        _kill_proc_tree(proc, grace=0.10, reap=False)


@contextlib.contextmanager
def worker_sigterm_guard():
    global _DEFERRED_SIGTERM, _SHUTTING_DOWN, _SHUTDOWN_TOKEN
    if threading.current_thread() is not threading.main_thread():
        yield
        return

    prev_deferred = _DEFERRED_SIGTERM
    prev_shutting_down = _SHUTTING_DOWN
    prev_token = _SHUTDOWN_TOKEN
    guard_token = _ShutdownToken()
    _DEFERRED_SIGTERM = False
    _SHUTTING_DOWN = False
    _SHUTDOWN_TOKEN = guard_token

    def _on_sigterm(_signum: int, _frame: Any) -> None:
        global _DEFERRED_SIGTERM, _SHUTTING_DOWN
        _SHUTTING_DOWN = True
        guard_token.cancelled = True
        if _IN_CLIPBOARD_RESTORE > 0:
            return
        if _IN_CHILD_SPAWN:
            _DEFERRED_SIGTERM = True
            return
        terminate_active_children()
        raise SystemExit(143)

    old_handler = signal.signal(signal.SIGTERM, _on_sigterm)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, old_handler)
        _DEFERRED_SIGTERM = prev_deferred
        _SHUTTING_DOWN = prev_shutting_down
        _SHUTDOWN_TOKEN = prev_token


def _default_run(
    argv: list[str],
    timeout: float = 10.0,
    input_data: bytes | str | None = None,
) -> subprocess.CompletedProcess[Any]:
    global _IN_CHILD_SPAWN, _DEFERRED_SIGTERM
    is_binary = isinstance(input_data, bytes) or ("screencap" in argv) or (bool(argv) and argv[0] in (PBPASTE_BIN, PBCOPY_BIN))
    raw_in: bytes | None = (
        input_data if isinstance(input_data, bytes) else (input_data.encode("utf-8") if input_data is not None else None)
    )
    is_main = threading.current_thread() is threading.main_thread()
    in_restore = is_main and _IN_CLIPBOARD_RESTORE > 0
    if not in_restore and (is_shutting_down() or (is_main and _DEFERRED_SIGTERM)):
        if is_main:
            _DEFERRED_SIGTERM = False
        raise SystemExit(143)
    proc: subprocess.Popen[Any] | None = None
    try:
        if is_main:
            _IN_CHILD_SPAWN = True
        try:
            proc = subprocess.Popen(
                argv,
                stdin=subprocess.PIPE if raw_in is not None else subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            _ACTIVE_CHILD_PROCS.add(proc)
        finally:
            if is_main:
                _IN_CHILD_SPAWN = False
        if not in_restore and (is_shutting_down() or (is_main and _DEFERRED_SIGTERM)):
            if is_main:
                _DEFERRED_SIGTERM = False
            raise SystemExit(143)
        out_b, err_b = proc.communicate(input=raw_in, timeout=timeout)
    except BaseException as exc:
        if proc is not None:
            _kill_proc_tree(proc, reap=True)
        if not isinstance(exc, SystemExit) and not in_restore and (is_shutting_down() or (is_main and _DEFERRED_SIGTERM)):
            if is_main:
                _DEFERRED_SIGTERM = False
            raise SystemExit(143) from exc
        raise
    finally:
        if proc is not None:
            _ACTIVE_CHILD_PROCS.discard(proc)
    if is_binary:
        return subprocess.CompletedProcess(argv, proc.returncode, out_b, err_b)
    return subprocess.CompletedProcess(
        argv,
        proc.returncode,
        out_b.decode("utf-8", errors="replace"),
        err_b.decode("utf-8", errors="replace"),
    )


def _decode_out(proc: subprocess.CompletedProcess[Any]) -> str:
    out = proc.stdout
    err = proc.stderr
    if isinstance(out, bytes):
        out = out.decode("utf-8", errors="replace")
    if isinstance(err, bytes):
        err = err.decode("utf-8", errors="replace")
    out_s = (out or "").strip()
    err_s = (err or "").strip()
    if out_s and err_s and proc.returncode != 0:
        return f"{out_s}\n{err_s}"
    return out_s or err_s


def _raw_stdout_bytes(proc: subprocess.CompletedProcess[Any]) -> bytes:
    out = proc.stdout
    if isinstance(out, bytes):
        return out
    return (out or "").encode("utf-8")


EPHEMERAL_PASTE_MARKER_UTI = "com.viberemote.ephemeral-paste"

_JXA_PB_SNAPSHOT = (
    'ObjC.import("AppKit"); ObjC.import("Foundation"); '
    'const pb = $.NSPasteboard.generalPasteboard; '
    'const beforeCount = Number(pb.changeCount); '
    'const rawItems = pb.pasteboardItems; '
    'const items = []; '
    'if (rawItems && rawItems.count) { '
    'for (let i = 0; i < rawItems.count; i++) { '
    'const it = rawItems.objectAtIndex(i); '
    'const types = it.types; '
    'if (!types || !types.count) throw new Error("empty_pasteboard_item"); '
    'const entry = {}; '
    'for (let j = 0; j < types.count; j++) { '
    'const t = ObjC.unwrap(types.objectAtIndex(j)); '
    'const d = it.dataForType(t); '
    'if (!d || d.isNil()) throw new Error("incomplete_representation:" + t); '
    'entry[t] = ObjC.unwrap(d.base64EncodedStringWithOptions(0)); '
    '} '
    'items.push(entry); '
    '} '
    '} '
    'JSON.stringify({changeCount: beforeCount, items: items});'
)

# macOS NSPasteboard exposes no kernel CAS API; pre-build items so check -> clear -> write has minimal window.
_JXA_PB_SET = (
    'ObjC.import("AppKit"); ObjC.import("Foundation"); '
    'const pb = $.NSPasteboard.generalPasteboard; '
    'const rawIn = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile; '
    'const jsonStr = $.NSString.alloc.initWithDataEncoding(rawIn, $.NSUTF8StringEncoding); '
    'if (!jsonStr || jsonStr.isNil()) throw new Error("invalid_set_json"); '
    'const payload = JSON.parse(ObjC.unwrap(jsonStr)); '
    'const d = $.NSData.alloc.initWithBase64EncodedStringOptions(payload.textB64, 0); '
    'const decStrObj = (d && !d.isNil()) ? $.NSString.alloc.initWithDataEncoding(d, $.NSUTF8StringEncoding) : null; '
    'const expectedText = (decStrObj && !decStrObj.isNil()) ? ObjC.unwrap(decStrObj) : ""; '
    'const m = $.NSString.stringWithString(String(payload.markerToken || "")).dataUsingEncoding($.NSUTF8StringEncoding); '
    'if (!d || d.isNil() || !m || !m.length) throw new Error("invalid_payload_data"); '
    'const item = $.NSPasteboardItem.alloc.init; '
    'if (!item.setDataForType(d, $.NSPasteboardTypeString) || !item.setDataForType(m, "com.viberemote.ephemeral-paste")) '
    'throw new Error("pb_item_failed"); '
    'const arr = $.NSArray.arrayWithObject(item); '
    'if (Number(pb.changeCount) !== Number(payload.beforeChangeCount)) { '
    'JSON.stringify({wrote: false, reason: "ownership_changed"}); '
    '} else { '
    'pb.clearContents; '
    'const clearedCount = Number(pb.changeCount); '
    'let writeOk = false; '
    'try { writeOk = !!pb.writeObjects(arr); } catch (_wErr) { writeOk = false; } '
    'if (!writeOk) { '
    'JSON.stringify({wrote: false, reason: "write_failed_after_clear", clearedCount: clearedCount}); '
    '} else { '
    'JSON.stringify({wrote: true, changeCount: Number(pb.changeCount)}); '
    '} '
    '}'
)

_JXA_PB_RESTORE = (
    'ObjC.import("AppKit"); ObjC.import("Foundation"); '
    'const pb = $.NSPasteboard.generalPasteboard; '
    'const rawIn = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile; '
    'const jsonStr = $.NSString.alloc.initWithDataEncoding(rawIn, $.NSUTF8StringEncoding); '
    'if (!jsonStr || jsonStr.isNil()) throw new Error("invalid_restore_json"); '
    'const payload = JSON.parse(ObjC.unwrap(jsonStr)); '
    'const items = payload.items || []; '
    'const objs = $.NSMutableArray.alloc.init; '
    'for (const entry of items) { '
    'const item = $.NSPasteboardItem.alloc.init; '
    'for (const uti of Object.keys(entry)) { '
    'const d = $.NSData.alloc.initWithBase64EncodedStringOptions(entry[uti], 0); '
    'if (!d || d.isNil() || !item.setDataForType(d, uti)) throw new Error("invalid_item_data"); '
    '} '
    'objs.addObject(item); '
    '} '
    'const curCount = Number(pb.changeCount); '
    'const curItems = pb.pasteboardItems; '
    'const isEmpty = (!curItems || curItems.isNil() || Number(curItems.count) === 0); '
    'const mObj = pb.stringForType("com.viberemote.ephemeral-paste"); '
    'const curMarker = (mObj && !mObj.isNil()) ? ObjC.unwrap(mObj) : ""; '
    'const markerMatch = (typeof payload.markerToken === "string" && payload.markerToken.length > 0 && curMarker === payload.markerToken); '
    'let shouldRestore = false; '
    'let unchanged = false; '
    'let skipReason = "ownership_changed"; '
    'if (payload.failedAfterClear === true) { '
    'if (isEmpty && payload.clearedChangeCount !== null && payload.clearedChangeCount !== undefined && curCount === Number(payload.clearedChangeCount)) { '
    'shouldRestore = true; '
    '} else { skipReason = "write_failed_unrecoverable"; } '
    '} else if (payload.expectedChangeCount !== null && payload.expectedChangeCount !== undefined) { '
    'shouldRestore = markerMatch && (curCount === Number(payload.expectedChangeCount)); '
    '} else if (payload.beforeChangeCount !== null && payload.beforeChangeCount !== undefined) { '
    'if (curCount === Number(payload.beforeChangeCount)) { unchanged = true; } '
    'else if ((markerMatch || (isEmpty && payload.writeAmbiguous === true)) && curCount === Number(payload.beforeChangeCount) + 1) { shouldRestore = true; } '
    'else if (payload.writeAmbiguous === true) { skipReason = "ambiguous_after_write_error"; } '
    '} else { throw new Error("missing_change_count"); } '
    'if (unchanged) { JSON.stringify({restored: true, unchanged: true}); } '
    'else if (!shouldRestore) { JSON.stringify({restored: false, reason: skipReason}); } '
    'else { '
    'pb.clearContents; '
    'if (Number(objs.count) > 0 && !pb.writeObjects(objs)) throw new Error("pb_restore_failed"); '
    'JSON.stringify({restored: true}); '
    '}'
)

_AS_MAC_PROBE_FRONTMOST = (
    'tell application "System Events"\n'
    'set p to first application process whose frontmost is true\n'
    'set pName to ""\n'
    'set pBid to ""\n'
    'set pPid to ""\n'
    'try\nset pName to (name of p) as text\nend try\n'
    'try\nset pBid to (bundle identifier of p) as text\nend try\n'
    'try\nset pPid to (unix id of p) as text\nend try\n'
    'return pName & tab & pBid & tab & pPid\n'
    'end tell'
)

_JXA_FOCUS_CHECK_FN = (
    'const _attrVal = (el, name) => { '
    'try { const a = el && el.attributes && el.attributes.byName ? el.attributes.byName(name) : null; '
    'if (!a) return undefined; const v = a.value(); return (v === undefined) ? null : v; } catch (_e) { return undefined; } '
    '}; '
    'const _attrStr = (el, name, fn) => { '
    'const v = _attrVal(el, name); '
    'if (v !== undefined && v !== null) { return Array.isArray(v) ? v.map(x => String(x)).join(",") : String(v); } '
    'if (fn) { try { const fv = fn(el); if (fv !== undefined && fv !== null) { return Array.isArray(fv) ? fv.map(x => String(x)).join(",") : String(fv); } } catch (_e2) {} } '
    'return ""; '
    '}; '
    'const _attrSettable = (el, name) => { '
    'try { const a = el && el.attributes && el.attributes.byName ? el.attributes.byName(name) : null; return !!(a && a.settable() === true); } catch (_e) { return false; } '
    '}; '
    'const _parsePair = (s) => { '
    'if (!s) return null; '
    'const parts = String(s).split(",").map(x => Number(String(x).trim())); '
    'return (parts.length >= 2 && !isNaN(parts[0]) && !isNaN(parts[1])) ? parts : null; '
    '}; '
    'const inspectFocusedElement = (proc, allowGroup, isSpotlight) => { '
    'let elem = null; '
    'try { elem = proc.attributes.byName("AXFocusedUIElement").value(); } catch (_e) { elem = null; } '
    'if (!elem) return null; '
    'const subrole = _attrStr(elem, "AXSubrole", el => el.subrole()); '
    'if (subrole === "AXSecureTextField") return null; '
    'if (_attrVal(elem, "AXEnabled") === false) return null; '
    'const role = _attrStr(elem, "AXRole", el => el.role()); '
    'const desc = _attrStr(elem, "AXDescription", el => el.description()); '
    'const title = _attrStr(elem, "AXTitle", el => el.title()); '
    'const id = _attrStr(elem, "AXIdentifier", null); '
    'const placeholder = _attrStr(elem, "AXPlaceholderValue", null); '
    'const pos = _attrStr(elem, "AXPosition", el => el.position()); '
    'const size = _attrStr(elem, "AXSize", el => el.size()); '
    'let valReadable = false; let valStr = ""; '
    'try { '
    'const rvAttr = elem.attributes.byName("AXValue"); '
    'if (rvAttr) { '
    'const rv = rvAttr.value(); '
    'if (rv !== undefined && rv !== null && (!rv.isNil || !rv.isNil())) { '
    'const unwrapped = (typeof ObjC !== "undefined" && ObjC.unwrap) ? ObjC.unwrap(rv) : rv; '
    'if (typeof unwrapped === "string") { valReadable = true; valStr = unwrapped; } '
    'else if (typeof unwrapped === "number" || typeof unwrapped === "boolean") { valReadable = true; valStr = String(unwrapped); } '
    '} '
    '} '
    '} catch (_rv) { valReadable = false; valStr = ""; } '
    'const valLen = valStr.trim().length; '
    'let selText = ""; '
    'try { const st = _attrStr(elem, "AXSelectedText", null); if (st) selText = st; } catch (_st) {} '
    'let selLoc = -1; let selLen = -1; '
    'try { '
    'const srAttr = elem.attributes.byName("AXSelectedTextRange"); '
    'if (srAttr) { '
    'const sr = srAttr.value(); '
    'if (sr !== undefined && sr !== null && (!sr.isNil || !sr.isNil())) { '
    'const u = (typeof ObjC !== "undefined" && ObjC.unwrap) ? ObjC.unwrap(sr) : sr; '
    'if (u && typeof u.location === "number" && typeof u.length === "number") { selLoc = u.location; selLen = u.length; } '
    'else { const rp = _parsePair(String(u)); if (rp && rp.length >= 2) { selLoc = rp[0]; selLen = rp[1]; } } '
    '} '
    '} '
    '} catch (_sr) { selLoc = -1; selLen = -1; } '
    'const descLow = desc.toLowerCase(); const titleLow = title.toLowerCase(); '
    'const hasTermLabel = descLow.includes("terminal input") || titleLow.includes("terminal input"); '
    'const termRoles = ["AXTextField", "AXTextArea", "AXSearchField", "AXGroup", "AXScrollArea"]; '
    'const textRoles = ["AXTextField", "AXTextArea", "AXSearchField"]; '
    'const isTerminal = (!isSpotlight) && ((hasTermLabel && termRoles.includes(role)) || (allowGroup && (role === "AXTextArea" || role === "AXGroup" || role === "AXScrollArea"))); '
    'const axEdit = (_attrVal(elem, "AXEditable") === true); '
    'const valSet = _attrSettable(elem, "AXValue"); '
    'const selSet = _attrSettable(elem, "AXSelectedText"); '
    'const isEditable = isTerminal || (textRoles.includes(role) && (axEdit || valSet || selSet)) || (role === "AXComboBox" && (axEdit || selSet)) || (axEdit && selSet); '
    'if (!isEditable) return null; '
    'let win = null; '
    'try { win = elem.attributes.byName("AXWindow").value(); } catch (_ew) { win = null; } '
    'if (!win) { try { win = proc.attributes.byName("AXFocusedWindow").value(); } catch (_fw) { win = null; } } '
    'const hasWin = !!win; '
    'const winTitle = win ? _attrStr(win, "AXTitle", el => el.title()) : ""; '
    'const winSubrole = win ? _attrStr(win, "AXSubrole", el => el.subrole()) : ""; '
    'const winId = win ? _attrStr(win, "AXIdentifier", null) : ""; '
    'const winPos = win ? _attrStr(win, "AXPosition", el => el.position()) : ""; '
    'const winSize = win ? _attrStr(win, "AXSize", el => el.size()) : ""; '
    'if (isSpotlight) { '
    'let hasWinCount = false; try { hasWinCount = !!(proc.windows && proc.windows().length > 0); } catch (_wc) { hasWinCount = false; } '
    'if (!hasWin && !hasWinCount) return null; '
    '} else { '
    'if (!hasWin || (!winPos && !winSize && !winId && !winTitle)) return null; '
    '} '
    'if ((!pos || !size) && !id && !desc && !title && !placeholder) return null; '
    'const szPair = _parsePair(size); '
    'const isSmallCaret = !!(szPair && szPair[0] < 80 && szPair[1] < 40); '
    'let inWebArea = false; let inToolbar = false; '
    'let paneParent = null; let paneChildCount = -1; '
    'let curAnc = elem; '
    'for (let hop = 0; hop < 10 && curAnc; hop++) { '
    'let par = null; try { par = curAnc.attributes.byName("AXParent").value(); } catch (_ep) { par = null; } '
    'if (!par) break; '
    'const pRole = _attrStr(par, "AXRole", el => el.role()); '
    'if (pRole === "AXWebArea") inWebArea = true; '
    'if (pRole === "AXToolbar") inToolbar = true; '
    'if (pRole === "AXWindow" || pRole === "AXApplication") break; '
    'if (!paneParent && pRole !== "AXSplitGroup") { '
    'const pSz = _parsePair(_attrStr(par, "AXSize", el => el.size())); '
    'if (pSz && pSz[0] >= 80 && pSz[1] >= 40) { '
    'paneParent = par; '
    'try { const ch = par.uiElements ? par.uiElements() : null; if (ch && typeof ch.length === "number") paneChildCount = ch.length; } catch (_uc) { paneChildCount = -1; } '
    '} '
    '} '
    'curAnc = par; '
    '} '
    'const hasParent = !!paneParent; '
    'const parentRole = paneParent ? _attrStr(paneParent, "AXRole", el => el.role()) : ""; '
    'const parentId = paneParent ? _attrStr(paneParent, "AXIdentifier", null) : ""; '
    'const parentPos = paneParent ? _attrStr(paneParent, "AXPosition", el => el.position()) : ""; '
    'const parentSize = paneParent ? _attrStr(paneParent, "AXSize", el => el.size()) : ""; '
    'const paneIdentifiable = !!(hasParent && parentId && parentRole !== "AXSplitGroup" && paneChildCount >= 0 && paneChildCount <= 1); '
    'return {role, subrole, id, desc, title, placeholder, pos, size, valReadable, valStr, valLen, selText, selLoc, selLen, isTerminal, isSmallCaret, inWebArea, inToolbar, paneIdentifiable, hasWin, winTitle, winSubrole, winId, winPos, winSize, hasParent, parentRole, parentId, parentPos, parentSize}; '
    '}; '
    'const verifyPasteApplied = (beforeF, afterF, expectedTxt, isFullReplace) => { '
    'const exp = String(expectedTxt || ""); '
    'const expTrim = exp.trim(); '
    'if (!expTrim || !beforeF || !afterF) return false; '
    'if (!beforeF.valReadable || !afterF.valReadable) return false; '
    'const bStr = String(beforeF.valStr || ""); '
    'const aStr = String(afterF.valStr || ""); '
    'if (aStr === bStr) return false; '
    'if (isFullReplace === true) { '
    'return aStr.trim() === expTrim; '
    '} '
    'if (beforeF.selLoc >= 0 && beforeF.selLen >= 0 && beforeF.selLoc + beforeF.selLen <= bStr.length) { '
    'const expectedFull = bStr.slice(0, beforeF.selLoc) + exp + bStr.slice(beforeF.selLoc + beforeF.selLen); '
    'return aStr === expectedFull || aStr.trim() === expectedFull.trim(); '
    '} '
    'if (beforeF.selText && bStr.includes(beforeF.selText) && bStr.indexOf(beforeF.selText) === bStr.lastIndexOf(beforeF.selText)) { '
    'return aStr === bStr.replace(beforeF.selText, exp); '
    '} '
    'return aStr === exp || aStr === (bStr + exp) || aStr === (exp + bStr) || (bStr === "" && aStr.trim() === expTrim); '
    '}; '
    'const focusMatches = (cur, exp, postPaste) => { '
    'if (!cur || !exp) return false; '
    'if (cur.role !== exp.role || cur.subrole !== exp.subrole || cur.id !== exp.id || cur.desc !== exp.desc || cur.title !== exp.title || cur.placeholder !== exp.placeholder || cur.isTerminal !== exp.isTerminal || !!cur.inWebArea !== !!exp.inWebArea || !!cur.inToolbar !== !!exp.inToolbar) return false; '
    'if (exp.hasWin) { '
    'if (!cur.hasWin || cur.winSubrole !== exp.winSubrole || cur.winId !== exp.winId || cur.winPos !== exp.winPos || cur.winSize !== exp.winSize) return false; '
    'if (!postPaste || (!exp.winId && (!exp.winPos || !exp.winSize))) { if (cur.winTitle !== exp.winTitle) return false; } '
    '} '
    'if (exp.hasParent) { '
    'if (!cur.hasParent || cur.parentRole !== exp.parentRole || cur.parentId !== exp.parentId || cur.parentPos !== exp.parentPos || cur.parentSize !== exp.parentSize) return false; '
    '} '
    'if (!postPaste) { return cur.pos === exp.pos && cur.size === exp.size; } '
    'if (!cur.isTerminal) { '
    'if (cur.pos !== exp.pos) return false; '
    'if (cur.role === "AXTextArea") { return String(cur.size).split(",")[0] === String(exp.size).split(",")[0]; } '
    'return cur.size === exp.size; '
    '} '
    'const hasElemId = !!(cur.id && cur.id === exp.id); '
    'const hasVerifiedPane = !!(cur.paneIdentifiable && exp.paneIdentifiable && cur.hasParent && exp.hasParent && cur.parentId === exp.parentId && cur.parentPos === exp.parentPos && cur.parentSize === exp.parentSize); '
    'if (!hasElemId && !hasVerifiedPane) return false; '
    'if (cur.pos === exp.pos && cur.size === exp.size) { return true; } '
    'if (!hasVerifiedPane || !cur.isSmallCaret || !exp.isSmallCaret || cur.size !== exp.size) return false; '
    'const cPos = _parsePair(cur.pos); const pPos = _parsePair(cur.parentPos); const pSz = _parsePair(cur.parentSize); '
    'if (!cPos || !pPos || !pSz) return false; '
    'return cPos[0] >= pPos[0] - 4 && cPos[0] <= pPos[0] + pSz[0] + 4 && cPos[1] >= pPos[1] - 4 && cPos[1] <= pPos[1] + pSz[1] + 4; '
    '}; '
    'const findMatchingFrontProc = (se) => { '
    'const needPid = (payload.expectedPid !== undefined && payload.expectedPid !== null); '
    'const needBundle = (typeof payload.expectedBundleID === "string" && payload.expectedBundleID.length > 0); '
    'const needApps = (Array.isArray(payload.expectedAppNames) && payload.expectedAppNames.length > 0); '
    'const fp = se.processes.whose({frontmost: true})(); '
    'if (!fp || !fp.length) return null; '
    'const proc = fp[0]; '
    'if (needApps) { '
    'const fName = String(proc.name() || "").toLowerCase(); '
    'const allowed = payload.expectedAppNames.map(x => String(x || "").toLowerCase()).filter(Boolean); '
    'if (!fName || !allowed.some(a => fName === a)) return null; '
    '} '
    'if (needPid) { '
    'let uPid = 0; try { uPid = Number(proc.unixId()); } catch (_p) { uPid = 0; } '
    'if (!uPid || uPid !== Number(payload.expectedPid)) return null; '
    '} '
    'if (needBundle) { '
    'let bid = ""; try { bid = String(proc.bundleIdentifier() || "").toLowerCase(); } catch (_b) { bid = ""; } '
    'if (!bid || bid !== String(payload.expectedBundleID).toLowerCase()) return null; '
    '} '
    'return proc; '
    '}; '
    'const checkTargetFocus = (beforeFocus) => { '
    'const needSpotlight = (payload.requireSpotlightFocus === true); '
    'const needPid = (payload.expectedPid !== undefined && payload.expectedPid !== null); '
    'const needBundle = (typeof payload.expectedBundleID === "string" && payload.expectedBundleID.length > 0); '
    'const needApps = (Array.isArray(payload.expectedAppNames) && payload.expectedAppNames.length > 0); '
    'const needEdit = (payload.requireEditableFocus === true); '
    'const needExp = (!!payload.expectedFocus && typeof payload.expectedFocus === "object"); '
    'if (!needSpotlight && !needPid && !needBundle && !needApps && !needEdit && !needExp && !beforeFocus) { return {bypass: true}; } '
    'const se = Application("System Events"); '
    'if (needSpotlight) { '
    'try { '
    'const fp = se.processes.whose({frontmost: true})(); '
    'if (!fp || !fp.length) return null; '
    'const fProc = fp[0]; '
    'const fName = String(fProc.name() || ""); '
    'let fBid = ""; try { fBid = String(fProc.bundleIdentifier() || "").toLowerCase(); } catch (_sb) { fBid = ""; } '
    'if (fName !== "Spotlight" && fBid !== "com.apple.spotlight") return null; '
    'const spInfo = inspectFocusedElement(fProc, false, true); '
    'if (!spInfo) return null; '
    'if (needExp && !focusMatches(spInfo, payload.expectedFocus, !!beforeFocus)) return null; '
    'if (beforeFocus && !focusMatches(spInfo, beforeFocus, true)) return null; '
    'return spInfo; '
    '} catch (_spErr) {} '
    'return null; '
    '} '
    'const proc = findMatchingFrontProc(se); '
    'if (!proc) return null; '
    'if (needEdit || needExp || beforeFocus) { '
    'const info = inspectFocusedElement(proc, payload.allowTerminalGroup === true, false); '
    'if (!info) return null; '
    'if (needExp && !focusMatches(info, payload.expectedFocus, !!beforeFocus)) return null; '
    'if (beforeFocus && !focusMatches(info, beforeFocus, true)) return null; '
    'return info; '
    '} '
    'return {ok: true}; '
    '}; '
)

_JXA_MAC_OWNED_PASTE = (
    'ObjC.import("AppKit"); ObjC.import("Foundation"); '
    'const pb = $.NSPasteboard.generalPasteboard; '
    'const rawIn = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile; '
    'const jsonStr = $.NSString.alloc.initWithDataEncoding(rawIn, $.NSUTF8StringEncoding); '
    'if (!jsonStr || jsonStr.isNil()) throw new Error("invalid_paste_json"); '
    'const payload = JSON.parse(ObjC.unwrap(jsonStr)); '
    'const isStillOwned = () => { '
    'const curCount = Number(pb.changeCount); '
    'const mObj = pb.stringForType("com.viberemote.ephemeral-paste"); '
    'const curMarker = (mObj && !mObj.isNil()) ? ObjC.unwrap(mObj) : ""; '
    'return curCount === Number(payload.expectedChangeCount) && !!payload.markerToken && curMarker === payload.markerToken; '
    '}; '
    'if (!isStillOwned()) { '
    'JSON.stringify({pasted: false, reason: "ownership_changed"}); '
    '} else { '
    + _JXA_FOCUS_CHECK_FN +
    'const beforeFocus = checkTargetFocus(null); '
    'if (!beforeFocus) { '
    'JSON.stringify({pasted: false, reason: "focus_changed"}); '
    '} else if (!isStillOwned()) { '
    'JSON.stringify({pasted: false, reason: "ownership_changed"}); '
    '} else { '
    'const seKey = Application("System Events"); '
    'seKey.keystroke("v", {using: ["command down"]}); '
    'if (payload.submitReturn === true) { '
    '$.NSThread.sleepForTimeInterval(0.05); '
    'const afterFocus = checkTargetFocus(beforeFocus); '
    'if (!afterFocus) { '
    'JSON.stringify({pasted: true, submitted: false, reason: "focus_changed"}); '
    '} else if (!verifyPasteApplied(beforeFocus, afterFocus, payload.expectedText, payload.isFullReplace === true)) { '
    'JSON.stringify({pasted: true, submitted: false, reason: "paste_unverified"}); '
    '} else { '
    'seKey.keyCode(36); '
    'JSON.stringify({pasted: true, submitted: true}); '
    '} '
    '} else { '
    'JSON.stringify({pasted: true}); '
    '} '
    '} '
    '}'
)

_JXA_MAC_PREPARE_INPUT = (
    '(() => { '
    'ObjC.import("Foundation"); '
    'const rawIn = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile; '
    'const jsonStr = $.NSString.alloc.initWithDataEncoding(rawIn, $.NSUTF8StringEncoding); '
    'if (!jsonStr || jsonStr.isNil()) throw new Error("invalid_prepare_json"); '
    'const payload = JSON.parse(ObjC.unwrap(jsonStr)); '
    + _JXA_FOCUS_CHECK_FN +
    'if (payload.isSpotlight === true) { '
    'payload.requireSpotlightFocus = true; payload.requireEditableFocus = true; '
    'const spInfo = checkTargetFocus(null); '
    'if (!spInfo || spInfo.bypass) return JSON.stringify({ok: false, reason: "no_editable_focus"}); '
    'return JSON.stringify({ok: true, surface: "text", focus: spInfo}); '
    '} '
    'const sePrep = Application("System Events"); '
    'const proc0 = findMatchingFrontProc(sePrep); '
    'if (!proc0) return JSON.stringify({ok: false, reason: "pid_changed"}); '
    'const fieldHint = String(payload.fieldHint || ""); '
    'if (fieldHint === "address" && payload.isBrowser !== true) { '
    'return JSON.stringify({ok: false, reason: "unsupported_field"}); '
    '} '
    'let beforeNewFocus = null; let beforeWinCount = -1; '
    'if (fieldHint === "new") { '
    'try { const w0 = proc0.windows ? proc0.windows() : null; if (w0 && typeof w0.length === "number") beforeWinCount = w0.length; } catch (_bw) { beforeWinCount = -1; } '
    'beforeNewFocus = inspectFocusedElement(proc0, false, false); '
    'sePrep.keystroke("n", {using: ["command down"]}); '
    '$.NSThread.sleepForTimeInterval(0.35); '
    '} else if (payload.isBrowser === true && (fieldHint === "address" || fieldHint === "search" || payload.isSubmit === true)) { '
    'sePrep.keystroke("l", {using: ["command down"]}); '
    '$.NSThread.sleepForTimeInterval(0.20); '
    '} else if (fieldHint === "search") { '
    'sePrep.keystroke("f", {using: ["command down"]}); '
    '$.NSThread.sleepForTimeInterval(0.20); '
    '} else if (payload.isNotes === true) { '
    'const curNotes = inspectFocusedElement(proc0, false, false); '
    'let notesReady = !!(curNotes && curNotes.role === "AXTextArea"); '
    'if (!notesReady) { '
    'try { '
    'const wins = proc0.windows(); '
    'const w = (wins && wins.length) ? wins[0] : null; '
    'const tryFocusTA = (el) => { try { if (!el) return false; el.focused = true; return true; } catch (_ft) { return false; } }; '
    'let focusedTA = false; '
    'if (w) { '
    'try { focusedTA = tryFocusTA(w.splitterGroups()[0].splitterGroups()[0].scrollAreas()[0].textAreas()[0]); } catch (_n1) {} '
    'if (!focusedTA) { try { focusedTA = tryFocusTA(w.splitterGroups()[0].scrollAreas()[0].textAreas()[0]); } catch (_n2) {} } '
    'if (!focusedTA) { try { focusedTA = tryFocusTA(w.textAreas()[0]); } catch (_n3) {} } '
    '} '
    'if (focusedTA) { '
    '$.NSThread.sleepForTimeInterval(0.15); '
    'const afterNotes = inspectFocusedElement(proc0, false, false); '
    'notesReady = !!(afterNotes && afterNotes.role === "AXTextArea"); '
    '} '
    '} catch (_ne) {} '
    '} '
    'if (!notesReady) { '
    'sePrep.keystroke("n", {using: ["command down"]}); '
    '$.NSThread.sleepForTimeInterval(0.35); '
    'const afterNew = inspectFocusedElement(proc0, false, false); '
    'if (!(afterNew && afterNew.role === "AXTextArea")) return JSON.stringify({ok: false, reason: "notes_body_not_focused"}); '
    '} '
    '} '
    'payload.requireEditableFocus = true; '
    'const info = checkTargetFocus(null); '
    'if (!info || info.bypass) return JSON.stringify({ok: false, reason: "no_editable_focus"}); '
    'if (payload.isNotes === true && fieldHint !== "search" && info.role !== "AXTextArea") { '
    'return JSON.stringify({ok: false, reason: "notes_body_not_focused"}); '
    '} '
    'const metaText = (info.desc + " " + info.title + " " + info.id + " " + info.placeholder).toLowerCase(); '
    'if (fieldHint === "new") { '
    'if (info.role === "AXSearchField" || /(search|find|filter|address|url|omnibox|搜索|查找|筛选|地址)/.test(metaText)) { '
    'return JSON.stringify({ok: false, reason: "new_document_not_created"}); '
    '} '
    'let afterWinCount = -1; '
    'try { const w1 = proc0.windows ? proc0.windows() : null; if (w1 && typeof w1.length === "number") afterWinCount = w1.length; } catch (_aw) { afterWinCount = -1; } '
    'const winAdded = (beforeWinCount >= 0 && afterWinCount > beforeWinCount); '
    'const ctxChanged = !!beforeNewFocus && (info.winTitle !== beforeNewFocus.winTitle || info.winId !== beforeNewFocus.winId); '
    'const transitionedFromNonEmpty = !!(beforeNewFocus && beforeNewFocus.valReadable && beforeNewFocus.valLen > 0 && info.valReadable && info.valLen === 0); '
    'const newDocProved = winAdded || ctxChanged || transitionedFromNonEmpty; '
    'if (!newDocProved || !info.valReadable || info.valLen > 0) { '
    'return JSON.stringify({ok: false, reason: "new_document_not_created"}); '
    '} '
    '} else if (payload.isBrowser !== true && fieldHint === "search") { '
    'if (info.role !== "AXSearchField" && info.subrole !== "AXSearchField") { '
    'const hasSearchCue = /(?:^|[^a-z])(search|find|filter|query)(?:[^a-z]|$)|(?:搜索|查找|检索|筛选)/.test(metaText); '
    'const hasNonSearchCue = /(?:title|subject|body|content|note|editor|document|memo|comment|bio|profile|rename|标题|主题|正文|内容|笔记|备忘录|文档|评论|简介|重命名)/.test(metaText); '
    'if (info.role !== "AXTextField" || !hasSearchCue || hasNonSearchCue) { '
    'return JSON.stringify({ok: false, reason: "search_field_not_focused"}); '
    '} '
    '} '
    '} else if (payload.isBrowser === true && (fieldHint === "address" || fieldHint === "search" || payload.isSubmit === true)) { '
    'if (info.inWebArea === true) { '
    'return JSON.stringify({ok: false, reason: "address_bar_not_focused"}); '
    '} '
    'if (info.role !== "AXTextField" && info.role !== "AXSearchField" && info.role !== "AXComboBox") { '
    'return JSON.stringify({ok: false, reason: "address_bar_not_focused"}); '
    '} '
    'if (/(comment|reply|post|message|tab\\s*search|search\\s*tabs|find\\s*in\\s*page|评论|留言|正文|标签搜索|搜索标签|页内查找)/.test(metaText)) { '
    'return JSON.stringify({ok: false, reason: "address_bar_not_focused"}); '
    '} '
    'const ePos = _parsePair(info.pos); const wPos = _parsePair(info.winPos); '
    'const inTopChrome = !!(ePos && wPos && (ePos[1] - wPos[1]) >= 0 && (ePos[1] - wPos[1]) <= 140); '
    'const hasNativeAddrHint = /(web_browser_address_and_search_field|address and search|address bar|smart search|omnibox|urlbar|location bar|地址栏|地址和搜索|网址栏|网址)/.test(metaText); '
    'if (!hasNativeAddrHint || (ePos && wPos && !inTopChrome)) { '
    'return JSON.stringify({ok: false, reason: "address_bar_not_focused"}); '
    '} '
    '} else if (fieldHint === "chat") { '
    'if (info.role === "AXSearchField" || /(search|find|filter|address|url|omnibox|title|subject|rename|group.?name|bio|profile|comment|reply.?to.?post|搜索|查找|筛选|地址|标题|群名|群名称|备注|重命名|简介|签名|评论)/.test(metaText)) { '
    'return JSON.stringify({ok: false, reason: "wrong_field_focused"}); '
    '} '
    'const hasChatCue = /(message|chat|compose|im.?input|send.?message|发送|消息|聊天|对话)/.test(metaText); '
    'if (!hasChatCue) { '
    'return JSON.stringify({ok: false, reason: "wrong_field_focused"}); '
    '} '
    '} else if (fieldHint === "body") { '
    'if (info.role === "AXSearchField" || /(search|find|filter|address|url|omnibox|title|subject|rename|bio|profile|comment|搜索|查找|筛选|地址|标题|主题|重命名|简介|签名|评论)/.test(metaText)) { '
    'return JSON.stringify({ok: false, reason: "wrong_field_focused"}); '
    '} '
    'const hasBodyCue = /(body|content|note|editor|document|memo|正文|内容|笔记|备忘录|文档)/.test(metaText); '
    'if (!hasBodyCue) { '
    'return JSON.stringify({ok: false, reason: "wrong_field_focused"}); '
    '} '
    '} '
    'return JSON.stringify({ok: true, surface: info.isTerminal ? "terminal" : "text", focus: info}); '
    '})()'
)

_JXA_MAC_REMOTE_PASTE = (
    '(() => { '
    'ObjC.import("AppKit"); ObjC.import("Foundation"); '
    'const pb = $.NSPasteboard.generalPasteboard; '
    'const rawIn = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile; '
    'const jsonStr = $.NSString.alloc.initWithDataEncoding(rawIn, $.NSUTF8StringEncoding); '
    'if (!jsonStr || jsonStr.isNil()) throw new Error("invalid_remote_paste_json"); '
    'const payload = JSON.parse(ObjC.unwrap(jsonStr)); '
    'const d = $.NSData.alloc.initWithBase64EncodedStringOptions(payload.textB64, 0); '
    'const decStrObj = (d && !d.isNil()) ? $.NSString.alloc.initWithDataEncoding(d, $.NSUTF8StringEncoding) : null; '
    'const expectedText = (decStrObj && !decStrObj.isNil()) ? ObjC.unwrap(decStrObj) : ""; '
    'const tok = String(payload.markerToken || ""); '
    'const m = $.NSString.stringWithString(tok).dataUsingEncoding($.NSUTF8StringEncoding); '
    'if (!d || d.isNil() || !tok || !m || !m.length) throw new Error("invalid_payload_data"); '
    'const ephemeralItem = $.NSPasteboardItem.alloc.init; '
    'if (!ephemeralItem.setDataForType(d, $.NSPasteboardTypeString) || !ephemeralItem.setDataForType(m, "com.viberemote.ephemeral-paste")) '
    'throw new Error("pb_item_failed"); '
    'const ephemeralArr = $.NSArray.arrayWithObject(ephemeralItem); '
    'const beforeCount = Number(pb.changeCount); '
    'const rawItems = pb.pasteboardItems; '
    'const savedObjs = $.NSMutableArray.alloc.init; '
    'if (rawItems && rawItems.count) { '
    'for (let i = 0; i < rawItems.count; i++) { '
    'const it = rawItems.objectAtIndex(i); '
    'const types = it.types; '
    'if (!types || !types.count) { return JSON.stringify({pasted: false, restored: true, reason: "empty_pasteboard_item", restoreReason: null}); } '
    'const cloneItem = $.NSPasteboardItem.alloc.init; '
    'for (let j = 0; j < types.count; j++) { '
    'const t = ObjC.unwrap(types.objectAtIndex(j)); '
    'const repData = it.dataForType(t); '
    'if (!repData || repData.isNil()) { return JSON.stringify({pasted: false, restored: true, reason: "incomplete_representation", restoreReason: null}); } '
    'const detached = $.NSData.dataWithData(repData); '
    'if (!detached || detached.isNil() || !cloneItem.setDataForType(detached, t)) { '
    'return JSON.stringify({pasted: false, restored: true, reason: "incomplete_representation", restoreReason: null}); '
    '} '
    '} '
    'savedObjs.addObject(cloneItem); '
    '} '
    '} '
    'const tryRestore = (restoreObjs) => { '
    'try { '
    'pb.clearContents; '
    'if (Number(restoreObjs.count) > 0 && !pb.writeObjects(restoreObjs)) return false; '
    'return true; '
    '} catch (_rErr) { return false; } '
    '}; '
    'if (Number(pb.changeCount) !== beforeCount) { '
    'return JSON.stringify({pasted: false, restored: true, reason: "ownership_changed", restoreReason: null}); '
    '} '
    'pb.clearContents; '
    'const clearedCount = Number(pb.changeCount); '
    'let writeOk = false; '
    'try { writeOk = !!pb.writeObjects(ephemeralArr); } catch (_wErr) { writeOk = false; } '
    'if (!writeOk) { '
    'const curItems = pb.pasteboardItems; '
    'const isEmpty = (!curItems || curItems.isNil() || Number(curItems.count) === 0); '
    'if (isEmpty && Number(pb.changeCount) === clearedCount) { '
    'const rOk = tryRestore(savedObjs); '
    'return JSON.stringify({pasted: false, restored: rOk, reason: "write_failed_after_clear", restoreReason: rOk ? null : "pb_restore_failed"}); '
    '} '
    'return JSON.stringify({pasted: false, restored: false, reason: "write_failed_after_clear", restoreReason: "write_failed_unrecoverable"}); '
    '} '
    'const expectedCount = Number(pb.changeCount); '
    'let pasted = false; let submitted = false; let pasteReason = null; let restored = false; let restoreReason = null; '
    'const isStillOwned = () => { '
    'const mObj = pb.stringForType("com.viberemote.ephemeral-paste"); '
    'const curMarker = (mObj && !mObj.isNil()) ? ObjC.unwrap(mObj) : ""; '
    'return Number(pb.changeCount) === expectedCount && curMarker === tok; '
    '}; '
    + _JXA_FOCUS_CHECK_FN +
    'try { '
    'let beforeFocus = null; '
    'if (!isStillOwned()) { pasteReason = "ownership_changed"; } '
    'else if (!(beforeFocus = checkTargetFocus(null))) { pasteReason = "focus_changed"; } '
    'else if (!isStillOwned()) { pasteReason = "ownership_changed"; } '
    'else { '
    'const seKey = Application("System Events"); '
    'try { '
    'seKey.keystroke("v", {using: ["command down"]}); pasted = true; '
    'if (payload.submitReturn === true) { '
    '$.NSThread.sleepForTimeInterval(0.05); '
    'const afterFocus = checkTargetFocus(beforeFocus); '
    'if (!afterFocus) { pasteReason = "focus_changed"; } '
    'else if (!verifyPasteApplied(beforeFocus, afterFocus, expectedText, payload.isFullReplace === true)) { pasteReason = "paste_unverified"; } '
    'else { seKey.keyCode(36); submitted = true; } '
    '} '
    '} catch (pasteErr) { pasteReason = String(pasteErr && pasteErr.message ? pasteErr.message : pasteErr) || "paste_failed"; } '
    '} '
    '} finally { '
    'const delayMs = Number(payload.delayMs || 150); '
    'const delaySec = Math.max(0.01, Math.min(2.0, (isNaN(delayMs) ? 150 : delayMs) / 1000.0)); '
    '$.NSThread.sleepForTimeInterval(delaySec); '
    'if (!isStillOwned()) { restored = false; restoreReason = "ownership_changed"; } '
    'else if (tryRestore(savedObjs)) { restored = true; } '
    'else { restored = false; restoreReason = "pb_restore_failed"; } '
    '} '
    'const resObj = {pasted: pasted, restored: restored, reason: pasteReason, restoreReason: restoreReason}; '
    'if (payload.submitReturn === true) { resObj.submitted = submitted; } '
    'return JSON.stringify(resObj); '
    '})()'
)


@contextlib.contextmanager
def _temporary_clipboard(
    run_fn: Callable[..., subprocess.CompletedProcess[Any]],
    new_clip: bytes,
    sleep_fn: Callable[[float], None],
    delay: float,
):
    try:
        snap_proc = run_fn([OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_PB_SNAPSHOT], timeout=3.0)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise FleetError(f"读取当前剪贴板失败，已安全取消粘贴：{type(exc).__name__}") from exc
    if snap_proc.returncode != 0:
        raise FleetError("读取当前剪贴板失败，已安全取消粘贴")
    try:
        snap_obj = json.loads(_decode_out(snap_proc) or "{}")
    except json.JSONDecodeError as exc:
        raise FleetError("读取当前剪贴板失败，已安全取消粘贴") from exc
    if not isinstance(snap_obj, dict):
        raise FleetError("读取当前剪贴板失败，已安全取消粘贴")
    before_change_count = snap_obj.get("changeCount")
    saved_items = snap_obj.get("items")
    if isinstance(before_change_count, bool) or not isinstance(before_change_count, int) or not isinstance(saved_items, list):
        raise FleetError("读取当前剪贴板失败，已安全取消粘贴")

    marker_token = uuid.uuid4().hex
    set_payload = json.dumps(
        {
            "beforeChangeCount": before_change_count,
            "textB64": base64.b64encode(new_clip).decode("ascii"),
            "markerToken": marker_token,
        }
    ).encode("utf-8")

    is_main = threading.current_thread() is threading.main_thread()
    old_handler: Any = None
    cb_state = _ClipboardState()
    attempted_write = False
    failed_after_clear = False
    write_ambiguous = False
    restore_failed = False
    expected_change_count: int | None = None
    cleared_change_count: int | None = None
    primary_exc: BaseException | None = None

    global _DEFERRED_SIGTERM, _IN_CLIPBOARD_RESTORE, _SHUTTING_DOWN
    prev_shutting_down = _SHUTTING_DOWN
    if is_main:
        def _term_handler(_signum: int, _frame: Any) -> None:
            global _DEFERRED_SIGTERM, _SHUTTING_DOWN
            cb_state.term_received = True
            _SHUTTING_DOWN = True
            tok = _SHUTDOWN_TOKEN
            if tok is not None:
                tok.cancelled = True
            if cb_state.interruptible_body and _IN_CLIPBOARD_RESTORE == 0:
                if _IN_CHILD_SPAWN:
                    _DEFERRED_SIGTERM = True
                    return
                cb_state.interruptible_body = False
                terminate_active_children()
                raise SystemExit(143)
        old_handler = signal.signal(signal.SIGTERM, _term_handler)

    try:
        if cb_state.term_received:
            raise SystemExit(143)
        # Mark ambiguous before invoking setter so a SIGTERM mid-write cannot trigger ownership_changed safe skip.
        write_ambiguous = True
        attempted_write = True
        try:
            set_proc = run_fn([OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_PB_SET], timeout=4.0, input_data=set_payload)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise FleetError(f"写入剪贴板失败：{type(exc).__name__}") from exc
        if set_proc.returncode != 0:
            raise FleetError("写入剪贴板失败")
        try:
            set_obj = json.loads(_decode_out(set_proc) or "{}")
        except json.JSONDecodeError as exc:
            raise FleetError("写入剪贴板失败") from exc
        if not isinstance(set_obj, dict):
            raise FleetError("写入剪贴板失败")
        if set_obj.get("wrote") is False and set_obj.get("reason") == "ownership_changed":
            attempted_write = False
            write_ambiguous = False
            raise FleetError("剪贴板已变更，已安全取消粘贴")
        if set_obj.get("wrote") is False and set_obj.get("reason") == "write_failed_after_clear":
            raw_cleared = set_obj.get("clearedCount")
            if not isinstance(raw_cleared, bool) and isinstance(raw_cleared, int):
                cleared_change_count = raw_cleared
            failed_after_clear = True
            write_ambiguous = False
            raise FleetError("写入剪贴板失败")
        cc = set_obj.get("changeCount")
        if set_obj.get("wrote") is not True or isinstance(cc, bool) or not isinstance(cc, int):
            raise FleetError("写入剪贴板失败")
        expected_change_count = cc
        write_ambiguous = False
        if cb_state.term_received:
            raise SystemExit(143)
        try:
            cb_state.interruptible_body = True
            yield (expected_change_count, marker_token)
        finally:
            cb_state.interruptible_body = False
    except BaseException as exc:
        primary_exc = exc
    finally:
        if attempted_write:
            if is_main:
                _IN_CLIPBOARD_RESTORE += 1
                _DEFERRED_SIGTERM = False
            try:
                sleep_fn(delay)
                restore_payload = json.dumps(
                    {
                        "expectedChangeCount": expected_change_count,
                        "beforeChangeCount": before_change_count,
                        "clearedChangeCount": cleared_change_count,
                        "failedAfterClear": failed_after_clear,
                        "writeAmbiguous": write_ambiguous,
                        "markerToken": marker_token,
                        "items": saved_items,
                    }
                ).encode("utf-8")
                try:
                    proc = run_fn(
                        [OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_PB_RESTORE],
                        timeout=3.0,
                        input_data=restore_payload,
                    )
                    if proc.returncode != 0:
                        restore_failed = True
                    else:
                        try:
                            res_obj = json.loads(_decode_out(proc) or "{}")
                        except json.JSONDecodeError:
                            restore_failed = True
                        else:
                            if not isinstance(res_obj, dict):
                                restore_failed = True
                            else:
                                restored_flag = res_obj.get("restored")
                                reason = res_obj.get("reason")
                                if restored_flag is True:
                                    pass
                                elif (
                                    restored_flag is False
                                    and not failed_after_clear
                                    and not write_ambiguous
                                    and reason in ("ownership_changed", "not_owned")
                                ):
                                    pass
                                else:
                                    restore_failed = True
                except BaseException:
                    restore_failed = True
            except BaseException:
                restore_failed = True
            finally:
                if is_main:
                    _IN_CLIPBOARD_RESTORE = max(0, _IN_CLIPBOARD_RESTORE - 1)
        if is_main and old_handler is not None:
            signal.signal(signal.SIGTERM, old_handler)
            _SHUTTING_DOWN = prev_shutting_down

    if cb_state.term_received or isinstance(primary_exc, SystemExit):
        if restore_failed:
            sys.stderr.write(f"{CLIPBOARD_RESTORE_FAILED_SENTINEL}\n")
            sys.stderr.flush()
            if isinstance(primary_exc, BaseException):
                raise CancelledWithRestoreError(143) from primary_exc
            raise CancelledWithRestoreError(143)
        if isinstance(primary_exc, SystemExit):
            raise primary_exc
        if isinstance(primary_exc, BaseException):
            raise SystemExit(143) from primary_exc
        raise SystemExit(143)
    if primary_exc is not None:
        if restore_failed and isinstance(primary_exc, Exception):
            raise FleetError(f"{primary_exc}（且剪贴板恢复失败）") from primary_exc
        raise primary_exc
    if restore_failed:
        raise FleetError("剪贴板恢复失败")


def _ensure_private_dir(path: Path) -> None:
    if path.is_symlink():
        raise FleetError(f"拒绝使用符号链接目录：{path.name}")
    path.mkdir(parents=True, exist_ok=True)
    st = path.lstat()
    if stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid():
        raise FleetError(f"目录属主或权限异常：{path.name}")
    os.chmod(path, 0o700)


def _validate_safe_id(dev_id: str) -> str:
    cleaned = (dev_id or "").strip()
    if not SAFE_ID_RE.fullmatch(cleaned):
        raise FleetError(f"非法的设备标识：{dev_id}")
    return cleaned


def _unique_capture_path(captures_dir: Path, dev_id: str) -> Path:
    safe_id = _validate_safe_id(dev_id)
    _ensure_private_dir(captures_dir)
    nonce = uuid.uuid4().hex[:6]
    return captures_dir / f"{safe_id}-{int(time.time())}-{os.getpid()}-{nonce}.png"


def _adb_escape_text(text: str) -> str:
    """Encode spaces for `adb shell input text` before full POSIX shell quoting."""
    return text.replace(" ", "%s")


def _validate_mirror_command(cmd: Any) -> list[str]:
    if not isinstance(cmd, list) or not cmd or not all(isinstance(x, str) and x for x in cmd):
        raise FleetError("未配置合法的本地投屏命令")
    allowed_actions = {"start", "stop", "status"}
    if cmd[0] == "/bin/bash":
        if len(cmd) not in (2, 3) or (len(cmd) == 3 and cmd[2] not in allowed_actions):
            raise FleetError("拒绝执行非常规参数的本地投屏脚本")
        exe = Path(cmd[1])
    else:
        if len(cmd) not in (1, 2) or (len(cmd) == 2 and cmd[1] not in allowed_actions):
            raise FleetError("拒绝执行非常规参数的本地投屏命令")
        exe = Path(cmd[0])
    if not exe.is_absolute():
        raise FleetError("投屏可执行文件路径必须为绝对路径")
    if exe.name not in ALLOWED_MIRROR_BASENAMES:
        raise FleetError(f"拒绝执行未在白名单内的投屏脚本：{exe.name}")
    if exe.is_symlink() or not exe.is_file():
        raise FleetError("投屏可执行文件不存在或为符号链接")
    st = exe.lstat()
    if st.st_uid != os.getuid() or (st.st_mode & 0o022) != 0:
        raise FleetError("投屏脚本属主或写权限不符合安全要求")
    resolved = str(exe.resolve())
    if cmd[0] == "/bin/bash":
        return ["/bin/bash", resolved, *cmd[2:]]
    return [resolved, *cmd[1:]]


class AndroidPhoneBackend:
    """Controls Android devices via USB or Wi-Fi ADB with strict model verification."""

    def __init__(
        self,
        *,
        run: Callable[..., subprocess.CompletedProcess[Any]] = _default_run,
        port_open: Callable[[str, int, float], bool] | None = None,
        sleep: Callable[[float], None] = time.sleep,
        captures_dir: Path = DEFAULT_CAPTURES_DIR,
    ) -> None:
        self.run = run
        self.port_open = port_open
        self.sleep = sleep
        self.captures_dir = captures_dir

    def _cmd(
        self,
        argv: list[str],
        timeout: float = 6.0,
        input_data: bytes | str | None = None,
        *,
        strict_stdout: bool = False,
    ) -> tuple[int, str]:
        try:
            if input_data is not None:
                proc = self.run(argv, timeout=timeout, input_data=input_data)
            else:
                proc = self.run(argv, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise FleetError(f"命令执行失败：{type(exc).__name__}") from exc
        if not strict_stdout:
            return proc.returncode, _decode_out(proc)
        if proc.returncode or proc.stderr:
            return proc.returncode, ""
        output = proc.stdout
        if isinstance(output, bytes):
            try:
                output = output.decode("utf-8")
            except UnicodeDecodeError:
                return proc.returncode, ""
        if output is None:
            return proc.returncode, ""
        # Preserve indentation. Reject damaged output, including replacement characters
        # used by the subprocess runner when a response cannot be decoded.
        output = output.replace("\r\n", "\n")
        if re.search(r"[\x00-\x08\x0b-\x1f\x7f-\x9f\ufffd]", output):
            return proc.returncode, ""
        return proc.returncode, output

    def _read_media_mute(self, serial: str) -> bool | None:
        try:
            code, output = self._cmd(
                [ADB_BIN, "-s", serial, "exec-out", "dumpsys", "audio"], timeout=3.0, strict_stdout=True,
            )
        except FleetError:
            return None
        if code != 0:
            return None

        # Match a single stream heading and read only its own top-level field.
        lines = [line.expandtabs().rstrip(" \t") for line in output.split("\n") if line.strip(" \t")]
        headings = [i for i, line in enumerate(lines) if re.match(r"^ *(?:- +)?STREAM_MUSIC:", line)]
        if len(headings) != 1:
            return None
        heading = headings[0]
        if not re.fullmatch(r" *(?:- +)?STREAM_MUSIC:", lines[heading]):
            return None
        indent = len(lines[heading]) - len(lines[heading].lstrip(" "))
        fields = []
        for line in lines[heading + 1:]:
            field_indent = len(line) - len(line.lstrip(" "))
            if field_indent <= indent:
                break
            fields.append((field_indent, line.lstrip(" ")))
        if not fields:
            return None
        direct_indent = min(depth for depth, _ in fields)
        values = [field for depth, field in fields if depth == direct_indent and field.startswith("Muted:")]
        if len(values) != 1:
            return None
        value = re.fullmatch(r"Muted: +(true|false)", values[0])
        return value[1] == "true" if value else None

    def _connected_adb_serials(self) -> set[str]:
        code, out = self._cmd([ADB_BIN, "devices"], timeout=3.0)
        if code != 0:
            return set()
        serials: set[str] = set()
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[1] == "device":
                serials.add(parts[0])
        return serials

    def _verify_model(self, serial: str, expected_model: str, *, require_model: bool) -> bool:
        if not expected_model:
            return not require_model
        code, out = self._cmd([ADB_BIN, "-s", serial, "exec-out", "getprop", "ro.product.model"], timeout=2.5)
        if code != 0:
            return False
        return out.strip() == expected_model

    def resolve_serial(self, dev_id: str, cfg: dict[str, Any], *, allow_wifi_probe: bool = True) -> tuple[str | None, str]:
        """Resolve an online ADB target (USB first, then Wi-Fi hosts) with model verification."""
        name = str(cfg.get("name") or dev_id)
        usb_serial = str(cfg.get("serial") or "").strip()
        expected_model = str(cfg.get("model") or "").strip()
        online = self._connected_adb_serials()

        if usb_serial:
            if ":" in usb_serial:
                raise FleetError(f"{name} USB 序列号配置包含非法端口分隔符")
            if usb_serial in online:
                if not self._verify_model(usb_serial, expected_model, require_model=False):
                    raise FleetError(f"{name} USB 型号校验不匹配，已拒绝操作")
                return usb_serial, "usb"

        wifi_hosts = [str(h).strip() for h in (cfg.get("wifi_hosts") or []) if str(h).strip()]
        if not allow_wifi_probe or not wifi_hosts or not expected_model:
            return None, "offline"

        for target in wifi_hosts:
            if not SAFE_HOST_RE.fullmatch(target):
                continue
            host, _, port_str = target.partition(":")
            port = int(port_str) if port_str.isdigit() else 5555
            if target not in online and self.port_open is not None:
                if not self.port_open(host, port, 0.35):
                    continue
            if target not in online:
                code, out = self._cmd([ADB_BIN, "connect", target], timeout=2.5)
                if code != 0 or ("connected to" not in out and "already connected" not in out):
                    continue
            if not self._verify_model(target, expected_model, require_model=True):
                continue
            return target, "wifi"
        return None, "offline"

    def _screen_size(self, serial: str, cfg: dict[str, Any]) -> tuple[int, int]:
        raw_sz = cfg.get("screen_size")
        if isinstance(raw_sz, list) and len(raw_sz) == 2:
            w, h = int(raw_sz[0]), int(raw_sz[1])
            if w > 0 and h > 0:
                return w, h
        code, out = self._cmd([ADB_BIN, "-s", serial, "shell", "wm", "size"], timeout=3.0)
        if code == 0:
            m = re.search(r"(\d+)x(\d+)", out)
            if m:
                return int(m.group(1)), int(m.group(2))
        return 1080, 1920

    def _is_awake(self, serial: str) -> bool | None:
        code, out = self._cmd([ADB_BIN, "-s", serial, "shell", "dumpsys", "power"], timeout=3.0)
        if code != 0:
            return None
        m = re.search(r"mWakefulness=(\w+)", out)
        return (m.group(1) == "Awake") if m else None

    def _battery_info(self, serial: str) -> dict[str, Any]:
        code, out = self._cmd([ADB_BIN, "-s", serial, "shell", "dumpsys", "battery"], timeout=3.0)
        if code != 0:
            raise FleetError("读取手机电量失败")
        lvl_m = re.search(r"level:\s*(\d+)", out)
        level = int(lvl_m.group(1)) if lvl_m else None
        charging = any(
            k in out
            for k in ("AC powered: true", "USB powered: true", "Wireless powered: true")
        )
        if level is None:
            c2, out2 = self._cmd(
                [
                    ADB_BIN,
                    "-s",
                    serial,
                    "shell",
                    'for d in /sys/class/power_supply/Battery /sys/class/power_supply/battery; do '
                    'if [ -r "$d/capacity" ]; then echo "CAP=$(cat "$d/capacity")"; '
                    '[ -r "$d/status" ] && echo "STAT=$(cat "$d/status")"; break; fi; done',
                ],
                timeout=3.0,
            )
            if c2 == 0:
                cap_m = re.search(r"(?m)^CAP=(\d+)\r?$", out2)
                if cap_m:
                    pct = int(cap_m.group(1))
                    if 0 <= pct <= 100:
                        level = pct
                stat_m = re.search(
                    r"(?m)^STAT=(charging|full|discharging|not charging|unknown)\r?$",
                    out2,
                    re.IGNORECASE,
                )
                if stat_m and stat_m.group(1).lower() in ("charging", "full"):
                    charging = True
        return {"level": level, "charging": charging}

    def _resolve_package(self, app_raw: str, cfg: dict[str, Any]) -> str:
        cleaned = (app_raw or "").strip()
        if not cleaned:
            raise FleetError("请指定要打开的手机应用名称或包名")
        custom_apps = {str(k).lower(): str(v) for k, v in (cfg.get("apps") or {}).items()}
        key = cleaned.lower()
        pkg = custom_apps.get(key) or ANDROID_APP_ALIASES.get(key) or cleaned
        if not SAFE_PKG_RE.fullmatch(pkg):
            raise FleetError(f"未识别或不支持的手机应用：{cleaned}")
        return pkg

    def status(self, dev_id: str, cfg: dict[str, Any]) -> dict[str, Any]:
        name = str(cfg.get("name") or dev_id)
        try:
            serial, transport = self.resolve_serial(dev_id, cfg, allow_wifi_probe=True)
        except FleetError as exc:
            return {"online": False, "transport": "mismatch", "name": name, "error": exc.speech}
        if not serial:
            return {"online": False, "transport": "offline", "name": name}
        battery = None
        try:
            battery = self._battery_info(serial).get("level")
        except FleetError:
            pass
        awake = self._is_awake(serial)
        return {
            "online": True,
            "transport": transport,
            "name": name,
            "battery": battery,
            "awake": awake,
        }

    def execute(
        self,
        dev_id: str,
        cfg: dict[str, Any],
        op: str,
        state: dict[str, Any],
        *,
        app: str | None = None,
        text: str | None = None,
        value: int | None = None,
    ) -> dict[str, Any]:
        name = str(cfg.get("name") or dev_id)

        if op == "mirror_on":
            cmd = _validate_mirror_command(cfg.get("mirror_cmd"))
            c, _ = self._cmd(cmd, timeout=15.0)
            if c != 0:
                raise FleetError(f"{name} 启动投屏失败")
            return {"ok": True, "speech": f"📱 {name} 已启动竖屏投屏"}

        if op == "mirror_off":
            if cfg.get("mirror_off_cmd") is not None:
                cmd = _validate_mirror_command(cfg.get("mirror_off_cmd"))
                c, _ = self._cmd(cmd, timeout=8.0)
                if c != 0:
                    raise FleetError(f"{name} 关闭投屏失败")
                return {"ok": True, "speech": f"📱 {name} 已关闭投屏"}
            mirror_cmd = _validate_mirror_command(cfg.get("mirror_cmd"))
            if str(mirror_cmd[-1]).endswith(".sh"):
                c, _ = self._cmd([*mirror_cmd, "stop"], timeout=8.0)
                if c != 0:
                    raise FleetError(f"{name} 关闭投屏失败")
                return {"ok": True, "speech": f"📱 {name} 已关闭投屏"}
            raise FleetError(f"{name} 未配置关闭投屏命令")

        serial, _ = self.resolve_serial(dev_id, cfg, allow_wifi_probe=True)
        if not serial:
            raise FleetError(f"{name} 未连接（请插好 USB 线或开启无线 ADB）")

        if op == "toggle_nav":
            nav_map = state.setdefault("phone_nav_mode", {})
            cur = str(nav_map.get(dev_id) or cfg.get("nav_mode") or "swipe")
            nxt = "dpad" if cur == "swipe" else "swipe"
            nav_map[dev_id] = nxt
            label = "方向键模式" if nxt == "dpad" else "滑动翻页模式"
            return {"ok": True, "speech": f"📱 {name} 已切为{label}", "save_state": True}

        if op == "power":
            awake = self._is_awake(serial)
            code_num = 223 if awake else 224
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", str(code_num)], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 电源键执行失败")
            return {"ok": True, "speech": f"📱 {name} {'已熄屏' if awake else '已唤醒'}"}

        if op == "unlock_wake":
            w, h = self._screen_size(serial, cfg)
            c1, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", "224"], timeout=4.0)
            if c1 != 0:
                raise FleetError(f"{name} 唤醒屏幕失败")
            c2, _ = self._cmd(
                [ADB_BIN, "-s", serial, "shell", "input", "swipe", str(w // 2), str(int(h * 0.80)), str(w // 2), str(int(h * 0.25)), "260"],
                timeout=4.0,
            )
            if c2 != 0:
                raise FleetError(f"{name} 亮屏上滑失败")
            return {"ok": True, "speech": f"📱 {name} 已亮屏上滑"}

        nav_mode = str((state.get("phone_nav_mode") or {}).get(dev_id) or cfg.get("nav_mode") or "swipe")
        if op in ("up", "down", "left", "right"):
            if nav_mode == "dpad":
                mapped = {"up": "dpad_up", "down": "dpad_down", "left": "dpad_left", "right": "dpad_right"}[op]
                kc, desc = ADB_KEYCODES[mapped]
                c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", str(kc)], timeout=4.0)
                if c != 0:
                    raise FleetError(f"{name} 方向键失败")
                return {"ok": True, "speech": f"📱 {name}：{desc}"}
            op = {"up": "scroll_up", "down": "scroll_down", "left": "swipe_left", "right": "swipe_right"}[op]

        if op in ("scroll_down", "scroll_up", "swipe_left", "swipe_right"):
            w, h = self._screen_size(serial, cfg)
            cx, cy = w // 2, h // 2
            swipe_coords = {
                "scroll_down": (cx, int(h * 0.75), cx, int(h * 0.28), "下一页 / 下滑"),
                "scroll_up": (cx, int(h * 0.28), cx, int(h * 0.75), "上一页 / 上滑"),
                "swipe_left": (int(w * 0.85), cy, int(w * 0.15), cy, "向左滑"),
                "swipe_right": (int(w * 0.15), cy, int(w * 0.85), cy, "向右滑"),
            }[op]
            c, _ = self._cmd(
                [
                    ADB_BIN,
                    "-s",
                    serial,
                    "shell",
                    "input",
                    "swipe",
                    str(swipe_coords[0]),
                    str(swipe_coords[1]),
                    str(swipe_coords[2]),
                    str(swipe_coords[3]),
                    "240",
                ],
                timeout=4.0,
            )
            if c != 0:
                raise FleetError(f"{name} 滑动失败")
            return {"ok": True, "speech": f"📱 {name}：{swipe_coords[4]}"}

        if op == "tap":
            w, h = self._screen_size(serial, cfg)
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "tap", str(w // 2), str(h // 2)], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 点击失败")
            return {"ok": True, "speech": f"📱 {name} 已点击屏幕中心"}

        if op == "double_tap":
            w, h = self._screen_size(serial, cfg)
            cx, cy = str(w // 2), str(h // 2)
            c1, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "tap", cx, cy], timeout=4.0)
            self.sleep(0.08)
            c2, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "tap", cx, cy], timeout=4.0)
            if c1 != 0 or c2 != 0:
                raise FleetError(f"{name} 双击失败")
            return {"ok": True, "speech": f"📱 {name} 已双击屏幕"}

        if op == "tap_text":
            label = (text or app or "").strip()
            if not label or len(label) > 40 or any(ord(ch) < 32 or ord(ch) == 127 for ch in label):
                raise FleetError(f"请指定 {name} 屏幕上要点击的按钮文字")
            dump_path = f"/data/local/tmp/vr_tap_{uuid.uuid4().hex[:12]}.xml"
            dump_script = (
                f'p="{dump_path}"; umask 077; '
                'cleanup() { rm -f "$p" 2>/dev/null; }; '
                'trap cleanup EXIT HUP INT TERM; '
                'uiautomator dump "$p" >/dev/null 2>&1 || exit 2; '
                'cat "$p" || exit 3; '
                'rm -f "$p" && [ ! -e "$p" ] || exit 4'
            )
            dc, xml_text = self._cmd([ADB_BIN, "-s", serial, "shell", dump_script], timeout=9.0)
            if dc == 4:
                raise FleetError(f"{name} 清理临时屏幕结构文件失败，已取消点击")
            if dc != 0 or "<hierarchy" not in xml_text:
                raise FleetError(f"{name} 未获取到屏幕界面结构")
            try:
                root = ET.fromstring(xml_text[xml_text.find("<hierarchy") :])
            except ET.ParseError as exc:
                raise FleetError(f"{name} 解析屏幕元素失败") from exc
            target_low = label.lower()
            exact_hits: list[tuple[int, int]] = []
            partial_hits: list[tuple[int, int]] = []

            def _walk(elem: ET.Element, ancestor_clickable: bool) -> None:
                is_node = elem.tag == "node"
                node_enabled = elem.attrib.get("enabled", "true").lower() != "false"
                if is_node and not node_enabled:
                    return
                own_clickable = elem.attrib.get("clickable") == "true"
                actionable = ancestor_clickable or own_clickable
                if is_node and actionable:
                    bounds = elem.attrib.get("bounds", "")
                    m = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", bounds)
                    if m:
                        x1, y1, x2, y2 = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4))
                        if x2 > x1 and y2 > y1:
                            pt = ((x1 + x2) // 2, (y1 + y2) // 2)
                            txt = (elem.attrib.get("text") or "").strip()
                            desc = (elem.attrib.get("content-desc") or "").strip()
                            vals = [v.lower() for v in (txt, desc) if v]
                            if any(v == target_low for v in vals):
                                if pt not in exact_hits:
                                    exact_hits.append(pt)
                            elif any(target_low in v for v in vals):
                                if pt not in partial_hits:
                                    partial_hits.append(pt)
                next_anc = ancestor_clickable or own_clickable
                for child in elem:
                    _walk(child, next_anc)

            _walk(root, False)
            if len(exact_hits) == 1:
                hit = exact_hits[0]
            elif len(exact_hits) > 1:
                raise FleetError(f"{name} 屏幕上有多个「{label}」按钮，已取消点击以防误触")
            elif len(partial_hits) == 1:
                hit = partial_hits[0]
            elif len(partial_hits) > 1:
                raise FleetError(f"{name} 屏幕上有多个包含「{label}」的按钮，请说出更完整名称")
            else:
                raise FleetError(f"{name} 当前屏幕未找到可点击的「{label}」")
            tc, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "tap", str(hit[0]), str(hit[1])], timeout=4.0)
            if tc != 0:
                raise FleetError(f"{name} 点击「{label}」失败")
            return {"ok": True, "speech": f"📱 {name} 已点击「{label}」"}

        if op == "notifications":
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "cmd", "statusbar", "expand-notifications"], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 打开通知栏失败")
            return {"ok": True, "speech": f"📱 {name} 已打开通知栏"}

        if op == "quick_settings":
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "cmd", "statusbar", "expand-settings"], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 打开控制中心失败")
            return {"ok": True, "speech": f"📱 {name} 已打开控制中心"}

        if op == "collapse_panels":
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "cmd", "statusbar", "collapse"], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 收起通知栏失败")
            return {"ok": True, "speech": f"📱 {name} 已收起通知栏"}

        if op in ("brightness", "brightness_up", "brightness_down"):
            cur_val: int | None = None
            if op in ("brightness_up", "brightness_down"):
                gc, gout = self._cmd([ADB_BIN, "-s", serial, "shell", "settings", "get", "system", "screen_brightness"], timeout=3.0)
                if gc == 0 and gout.strip().isdigit():
                    cur_val = int(gout.strip())
                cur_pct = round((cur_val if cur_val is not None else 128) * 100 / 255)
                pct = max(5, min(100, cur_pct + (20 if op == "brightness_up" else -20)))
            else:
                if value is None:
                    raise FleetError(f"请指定 {name} 亮度百分比（0-100）")
                pct = max(0, min(100, int(value)))
            raw_b = max(1, min(255, round(pct * 255 / 100))) if pct > 0 else 1
            self._cmd([ADB_BIN, "-s", serial, "shell", "settings", "put", "system", "screen_brightness_mode", "0"], timeout=3.0)
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "settings", "put", "system", "screen_brightness", str(raw_b)], timeout=3.0)
            if c != 0:
                raise FleetError(f"{name} 亮度调节失败")
            return {"ok": True, "speech": f"🔆 {name} 亮度已调至 {pct}%"}

        if op == "close_app":
            if app or text:
                pkg = self._resolve_package(app or text or "", cfg)
                label = app or pkg
            else:
                c_act, out_act = self._cmd([ADB_BIN, "-s", serial, "shell", "dumpsys", "activity", "activities"], timeout=4.0)
                if c_act != 0:
                    raise FleetError(f"{name} 读取前台应用失败")
                m_act = re.search(r"ResumedActivity:.*?u\d+\s+([A-Za-z0-9._]+)/([A-Za-z0-9._$]+)", out_act)
                if not m_act:
                    raise FleetError(f"{name} 当前无前台应用可关闭")
                pkg = m_act.group(1)
                label = pkg
            if pkg in PROTECTED_ANDROID_PACKAGES or pkg.startswith(("com.huawei.android.", "com.android.system")):
                raise FleetError(f"{name} 为保护系统与投屏稳定，拒绝强停 {pkg}")
            c_stop, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "am", "force-stop", pkg], timeout=4.0)
            if c_stop != 0:
                raise FleetError(f"{name} 关闭 {label} 失败")
            return {"ok": True, "speech": f"📱 {name} 已关闭 {label}"}

        if op == "ok" and nav_mode == "swipe":
            w, h = self._screen_size(serial, cfg)
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "tap", str(w // 2), str(h // 2)], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 点击失败")
            return {"ok": True, "speech": f"📱 {name} 已点击屏幕中心"}

        if op == "mute_on":
            media_muted = self._read_media_mute(serial)
            if media_muted is True:
                return {"ok": True, "speech": f"🔇 {name} 的媒体声音已静音"}
            # The legacy volume-mute key toggles the active stream, which may not be media.
            if media_muted is False:
                raise FleetError(f"{name} 的媒体声音目前未静音，无法安全地设置静音。需要切换时，请说「切换静音」。")
            raise FleetError(f"无法确认 {name} 的媒体静音状态，本次未操作。需要切换时，请说「切换静音」。")

        if op == "unmute":
            # Ensure audio is unmuted by nudging volume up then back down if needed, or sending keyevent
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", "24"], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 取消静音失败")
            return {"ok": True, "speech": f"🔊 {name} 已恢复声音"}

        if op in ADB_KEYCODES:
            kc, desc = ADB_KEYCODES[op]
            c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", str(kc)], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 按键失败：{op}")
            return {"ok": True, "speech": f"📱 {name}：{desc}"}

        if op == "open_app":
            pkg = self._resolve_package(app or text or "", cfg)
            c, out = self._cmd(
                [ADB_BIN, "-s", serial, "shell", "monkey", "-p", pkg, "-c", "android.intent.category.LAUNCHER", "1"],
                timeout=6.0,
            )
            if c != 0 or "No activities found" in out:
                raise FleetError(f"{name} 找不到或无法打开 {app or pkg}")
            return {"ok": True, "speech": f"📱 {name} 已打开 {app or pkg}"}

        if op == "current_app":
            c, out = self._cmd([ADB_BIN, "-s", serial, "shell", "dumpsys", "activity", "activities"], timeout=4.0)
            if c != 0:
                raise FleetError(f"{name} 读取前台应用失败")
            m = re.search(r"ResumedActivity:.*?u\d+\s+([A-Za-z0-9._]+)/([A-Za-z0-9._$]+)", out)
            if not m:
                return {"ok": True, "speech": f"📱 {name} 当前无前台活动"}
            return {"ok": True, "speech": f"📱 {name} 当前应用：{m.group(1)}", "package": m.group(1), "activity": m.group(2)}

        if op == "battery":
            info = self._battery_info(serial)
            lvl = info.get("level")
            chg = "（充电中）" if info.get("charging") else ""
            if lvl is None:
                raise FleetError(f"{name} 未读到电量")
            return {"ok": True, "speech": f"🔋 {name} 电量 {lvl}%{chg}", "battery": info}

        if op == "input_text":
            raw_in = text or ""
            if any(ord(ch) < 32 or ord(ch) == 127 for ch in raw_in):
                raise FleetError(f"{name} ADB 原生输入禁止包含换行或控制字符")
            raw_t = raw_in.strip()
            if not raw_t:
                raise FleetError("要输入的文本为空")
            if not raw_t.isascii():
                raise FleetError(f"{name} ADB 原生输入仅支持单行可打印英文/数字")
            escaped = _adb_escape_text(raw_t)
            c, _ = self._cmd(
                [ADB_BIN, "-s", serial, "shell", 'IFS= read -r t && input text "$t"'],
                timeout=5.0,
                input_data=(escaped + "\n").encode("ascii"),
            )
            if c != 0:
                raise FleetError(f"{name} 文本输入失败")
            return {"ok": True, "speech": f"⌨️ 已输入到 {name}"}

        if op == "screenshot":
            out_path = _unique_capture_path(self.captures_dir, dev_id)
            try:
                proc = self.run([ADB_BIN, "-s", serial, "exec-out", "screencap", "-p"], timeout=8.0)
            except (OSError, subprocess.TimeoutExpired) as exc:
                raise FleetError(f"{name} 截图失败：{type(exc).__name__}") from exc
            data = proc.stdout if isinstance(proc.stdout, bytes) else (proc.stdout or "").encode("latin-1", errors="ignore")
            if proc.returncode != 0 or not data.startswith(b"\x89PNG"):
                raise FleetError(f"{name} 截图未返回有效 PNG")
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
            fd = os.open(out_path, flags, 0o600)
            with os.fdopen(fd, "wb") as fh:
                fh.write(data)
            return {"ok": True, "speech": f"📸 {name} 截图已保存", "path": str(out_path)}

        if op == "set_volume" and value is not None:
            pct = max(0, min(100, int(value)))
            steps = round(pct * 15 / 100)
            mc, mout = self._cmd(
                [ADB_BIN, "-s", serial, "shell", "media", "volume", "--stream", "3", "--set", str(steps)],
                timeout=3.5,
            )
            if mc == 0 and ("will set volume" in mout or "Connecting to AudioService" in mout):
                return {"ok": True, "speech": f"🔊 {name} 音量已调至约 {pct}%"}
            for _ in range(15):
                c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", "25"], timeout=2.0)
                if c != 0:
                    raise FleetError(f"{name} 音量调节失败")
            for _ in range(steps):
                c, _ = self._cmd([ADB_BIN, "-s", serial, "shell", "input", "keyevent", "24"], timeout=2.0)
                if c != 0:
                    raise FleetError(f"{name} 音量调节失败")
            return {"ok": True, "speech": f"🔊 {name} 音量已调至约 {pct}%"}

        raise FleetError(f"{name} 暂不支持操作：{op}")


class MacComputerBackend:
    """Controls local macOS and SSH-accessible remote Macs without shell=True."""

    _MUTE_TARGETS = {"mute": None, "mute_on": True, "unmute": False}

    def __init__(
        self,
        *,
        run: Callable[..., subprocess.CompletedProcess[Any]] = _default_run,
        sleep: Callable[[float], None] = time.sleep,
        captures_dir: Path = DEFAULT_CAPTURES_DIR,
    ) -> None:
        self.run = run
        self.sleep = sleep
        self.captures_dir = captures_dir

    def _cmd(
        self,
        argv: list[str],
        timeout: float = 8.0,
        input_data: bytes | str | None = None,
    ) -> tuple[int, str]:
        try:
            if input_data is not None:
                proc = self.run(argv, timeout=timeout, input_data=input_data)
            else:
                proc = self.run(argv, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise FleetError(f"命令执行失败：{type(exc).__name__}") from exc
        return proc.returncode, _decode_out(proc)

    def _require_backend(self, cfg: dict[str, Any]) -> str:
        backend = str(cfg.get("backend") or "").strip().lower()
        if backend not in ("local", "ssh"):
            raise FleetError(f"不支持的电脑后端类型：{backend or '未配置'}")
        return backend

    def _ssh_prefix(self, cfg: dict[str, Any]) -> list[str]:
        host = str(cfg.get("ssh_host") or "").strip()
        alias = str(cfg.get("host_key_alias") or "").strip()
        if not host or not SAFE_ALIAS_RE.fullmatch(host):
            raise FleetError("远程 Mac 未配置有效的 ssh_host")
        if alias and not SAFE_ALIAS_RE.fullmatch(alias):
            raise FleetError("远程 Mac 的 host_key_alias 无效")
        _ensure_private_dir(SSH_CONTROL_DIR)
        argv = [
            SSH_BIN,
            "-4",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            "-o",
            "ControlMaster=auto",
            "-o",
            "ControlPersist=120",
            "-o",
            f"ControlPath={SSH_CONTROL_DIR}/s-%C",
        ]
        if alias:
            argv.extend(["-o", f"HostKeyAlias={alias}"])
        argv.append(host)
        return argv

    def _run_target(
        self,
        cfg: dict[str, Any],
        remote_argv: list[str],
        *,
        timeout: float = 8.0,
        input_data: bytes | str | None = None,
    ) -> subprocess.CompletedProcess[Any]:
        backend = self._require_backend(cfg)
        argv = [*self._ssh_prefix(cfg), " ".join(shlex.quote(arg) for arg in remote_argv)] if backend == "ssh" else remote_argv
        eff_timeout = max(timeout, 6.0) if backend == "ssh" else timeout
        if input_data is not None:
            return self.run(argv, timeout=eff_timeout, input_data=input_data)
        return self.run(argv, timeout=eff_timeout)

    def _exec_target(
        self,
        cfg: dict[str, Any],
        remote_argv: list[str],
        *,
        timeout: float = 8.0,
        input_data: bytes | str | None = None,
    ) -> tuple[int, str]:
        backend = self._require_backend(cfg)
        if backend == "ssh":
            remote_cmd = " ".join(shlex.quote(arg) for arg in remote_argv)
            return self._cmd([*self._ssh_prefix(cfg), remote_cmd], timeout=timeout, input_data=input_data)
        return self._cmd(remote_argv, timeout=timeout, input_data=input_data)

    def _bd_volume_display(self, cfg: dict[str, Any]) -> str | None:
        disp = str(cfg.get("volume_display") or "").strip()
        if disp and SAFE_DISPLAY_NAME_RE.fullmatch(disp):
            return disp
        return None

    def _run_stdout_only(self, argv: list[str], timeout: float = 5.0) -> tuple[int, str]:
        try:
            proc = self.run(argv, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired):
            return 124, ""
        return int(proc.returncode), str(proc.stdout or "").strip()

    @staticmethod
    def _parse_strict_betterdisplay_volume(text: str, *, ddc_int_only: bool = False) -> int | None:
        raw = (text or "").strip()
        if not raw or "\n" in raw:
            return None
        if ddc_int_only:
            if not re.fullmatch(r"\d{1,3}", raw):
                return None
            val = int(raw)
            return val if 0 <= val <= 100 else None
        if not re.fullmatch(r"\d{1,3}(?:\.\d+)?", raw):
            return None
        f = float(raw)
        if f < 0.0:
            return None
        if f <= 1.0:
            return max(0, min(100, int(round(f * 100))))
        if f <= 100.0:
            return max(0, min(100, int(round(f))))
        return None

    @staticmethod
    def _parse_strict_betterdisplay_mute(text: str) -> bool | None:
        raw = (text or "").strip().lower()
        if raw in ("on", "true", "1"):
            return True
        if raw in ("off", "false", "0"):
            return False
        return None

    @staticmethod
    def _remaining_timeout(deadline: float, cap: float = 5.0) -> float:
        rem = deadline - time.monotonic()
        if rem <= 0.05:
            raise FleetError("显示器控制超时")
        return min(cap, max(0.2, rem))

    def _get_betterdisplay_volume_only(self, disp: str, deadline: float) -> tuple[int | None, str | None]:
        vc, vout = self._run_stdout_only(
            [BETTER_DISPLAY_BIN, "get", f"-name={disp}", "-volume"],
            timeout=self._remaining_timeout(deadline),
        )
        vol_val: int | None = self._parse_strict_betterdisplay_volume(vout) if vc == 0 else None
        if vol_val is not None:
            return vol_val, "volume"
        dc, dout = self._run_stdout_only(
            [BETTER_DISPLAY_BIN, "get", f"-name={disp}", "-ddc", "-vcp=audioSpeakerVolume"],
            timeout=self._remaining_timeout(deadline),
        )
        if dc == 0:
            ddc_val = self._parse_strict_betterdisplay_volume(dout, ddc_int_only=True)
            if ddc_val is not None:
                return ddc_val, "ddc"
        return None, None

    def _get_betterdisplay_mute_only(self, disp: str, deadline: float) -> bool | None:
        mc, mout = self._run_stdout_only(
            [BETTER_DISPLAY_BIN, "get", f"-name={disp}", "-mute"],
            timeout=self._remaining_timeout(deadline),
        )
        return self._parse_strict_betterdisplay_mute(mout) if mc == 0 else None

    def execute_betterdisplay_volume(self, name: str, disp: str, op: str) -> dict[str, Any]:
        """Directly adjust volume or mute via BetterDisplay without guessing unknown state or calling osascript."""
        if not SAFE_DISPLAY_NAME_RE.fullmatch(disp):
            raise FleetError("显示器名称非法")
        deadline = time.monotonic() + 14.0
        if op in ("volume_up", "volume_down"):
            cur, source = self._get_betterdisplay_volume_only(disp, deadline)
            if cur is None or source is None:
                raise FleetError(f"无法读取 {disp} 当前音量，已取消调节")
            lvl = max(0, min(100, cur + (8 if op == "volume_up" else -8)))
            if source == "ddc":
                c2, out2 = self._cmd(
                    [BETTER_DISPLAY_BIN, "set", f"-name={disp}", "-ddc", "-vcp=audioSpeakerVolume", f"-value={lvl}"],
                    timeout=self._remaining_timeout(deadline),
                )
                if c2 != 0 or "Failed" in out2:
                    raise FleetError("显示器音量设置失败")
            else:
                c, out = self._cmd(
                    [BETTER_DISPLAY_BIN, "set", f"-name={disp}", f"-volume={lvl / 100:.2f}"],
                    timeout=self._remaining_timeout(deadline),
                )
                if c != 0 or "Failed" in out:
                    c2, out2 = self._cmd(
                        [BETTER_DISPLAY_BIN, "set", f"-name={disp}", "-ddc", "-vcp=audioSpeakerVolume", f"-value={lvl}"],
                        timeout=self._remaining_timeout(deadline),
                    )
                    if c2 != 0 or "Failed" in out2:
                        raise FleetError("显示器音量设置失败")
            return {"ok": True, "speech": f"🔊 {name}（{disp}）音量 {lvl}%", "volume": lvl}
        if op in self._MUTE_TARGETS:
            target_muted = self._MUTE_TARGETS[op]
            if target_muted is None:
                cur_muted = self._get_betterdisplay_mute_only(disp, deadline)
                if cur_muted is None:
                    raise FleetError(f"无法读取 {disp} 当前静音状态，已取消切换")
                target_muted = not cur_muted
            nxt = "on" if target_muted else "off"
            c, out = self._cmd(
                [BETTER_DISPLAY_BIN, "set", f"-name={disp}", f"-mute={nxt}"],
                timeout=self._remaining_timeout(deadline),
            )
            if c != 0 or "Failed" in out:
                raise FleetError("切换显示器静音失败")
            return {"ok": True, "speech": f"🔇 {name}（{disp}）{'已静音' if target_muted else '已取消静音'}"}
        raise FleetError(f"不支持的显示器音量操作：{op}")

    def _get_volume(self, cfg: dict[str, Any]) -> tuple[int | None, bool, str]:
        """Return (volume_0_100, muted, provider_name)."""
        code, out = self._exec_target(
            cfg,
            [OSASCRIPT_BIN, "-e", 'set v to get volume settings\nreturn ((output volume of v) as string) & "|" & ((output muted of v) as string)'],
            timeout=5.0,
        )
        if code == 0 and "|" in out:
            vol_s, mute_s = [p.strip() for p in out.splitlines()[-1].split("|", 1)]
            if vol_s.isdigit():
                return max(0, min(100, int(vol_s))), (mute_s.lower() == "true"), "osascript"

        disp = self._bd_volume_display(cfg)
        if disp and self._require_backend(cfg) == "local":
            vc, vout = self._cmd([BETTER_DISPLAY_BIN, "get", f"-name={disp}", "-volume"], timeout=5.0)
            mc, mout = self._cmd([BETTER_DISPLAY_BIN, "get", f"-name={disp}", "-mute"], timeout=5.0)
            vol_val: int | None = None
            if vc == 0:
                m = re.search(r"(\d+(?:\.\d+)?)", vout)
                if m:
                    f = float(m.group(1))
                    vol_val = max(0, min(100, int(round(f * 100 if f <= 1.0 else f))))
            if vol_val is None:
                dc, dout = self._cmd([BETTER_DISPLAY_BIN, "get", f"-name={disp}", "-ddc", "-vcp=audioSpeakerVolume"], timeout=5.0)
                if dc == 0:
                    m = re.search(r"\b(\d{1,3})\b", dout)
                    if m:
                        vol_val = max(0, min(100, int(m.group(1))))
            muted = (mc == 0 and "on" in mout.lower())
            if vol_val is not None:
                return vol_val, muted, f"betterdisplay:{disp}"
        return None, False, "unknown"

    def _set_volume(self, cfg: dict[str, Any], level: int) -> int:
        lvl = max(0, min(100, int(level)))
        _, _, provider = self._get_volume(cfg)
        if provider.startswith("betterdisplay:"):
            disp = provider.split(":", 1)[1]
            c, out = self._cmd([BETTER_DISPLAY_BIN, "set", f"-name={disp}", f"-volume={lvl / 100:.2f}"], timeout=5.0)
            if c != 0 or "Failed" in out:
                c2, out2 = self._cmd([BETTER_DISPLAY_BIN, "set", f"-name={disp}", "-ddc", "-vcp=audioSpeakerVolume", f"-value={lvl}"], timeout=5.0)
                if c2 != 0 or "Failed" in out2:
                    raise FleetError("显示器音量设置失败")
            return lvl
        c, _ = self._exec_target(
            cfg,
            [OSASCRIPT_BIN, "-e", "on run argv\nset volume output volume (item 1 of argv as integer)\nend run", "--", str(lvl)],
            timeout=5.0,
        )
        if c != 0:
            raise FleetError("设置电脑音量失败")
        return lvl

    def _set_mute(self, cfg: dict[str, Any], desired: bool | None) -> bool:
        _, cur_muted, provider = self._get_volume(cfg)
        target_muted = (not cur_muted) if desired is None else desired
        if provider.startswith("betterdisplay:"):
            disp = provider.split(":", 1)[1]
            nxt = "on" if target_muted else "off"
            c, out = self._cmd([BETTER_DISPLAY_BIN, "set", f"-name={disp}", f"-mute={nxt}"], timeout=5.0)
            if c != 0 or "Failed" in out:
                raise FleetError("切换显示器静音失败")
            return target_muted
        nxt_bool = "true" if target_muted else "false"
        c, _ = self._exec_target(
            cfg,
            [OSASCRIPT_BIN, "-e", f"set volume output muted {nxt_bool}"],
            timeout=5.0,
        )
        if c != 0:
            raise FleetError("切换电脑静音失败")
        return target_muted

    def _resolve_app_name(self, raw_app: str, cfg: dict[str, Any]) -> str:
        cleaned = (raw_app or "").strip()
        if not cleaned:
            raise FleetError("请指定要打开的电脑应用名称")
        custom_apps = {str(k).lower(): str(v) for k, v in (cfg.get("apps") or {}).items()}
        app = custom_apps.get(cleaned.lower()) or MAC_APP_ALIASES.get(cleaned.lower()) or cleaned
        if not SAFE_APP_NAME_RE.fullmatch(app):
            raise FleetError(f"不支持的应用名称：{cleaned}")
        return app

    def status(self, dev_id: str, cfg: dict[str, Any]) -> dict[str, Any]:
        name = str(cfg.get("name") or dev_id)
        try:
            backend = self._require_backend(cfg)
        except FleetError as exc:
            return {"online": False, "transport": "invalid", "name": name, "error": exc.speech}
        if backend == "ssh":
            try:
                c, out = self._exec_target(cfg, ["/bin/echo", "ok"], timeout=4.0)
                reachable = (c == 0 and "ok" in out)
            except FleetError:
                reachable = False
            if not reachable:
                return {"online": False, "transport": "ssh", "name": name}
            vol, muted, _ = self._get_volume(cfg)
            return {"online": True, "transport": "ssh", "name": name, "volume": vol, "muted": muted}
        vol, muted, provider = self._get_volume(cfg)
        return {"online": True, "transport": "local", "name": name, "volume": vol, "muted": muted, "audio_provider": provider}

    def execute(
        self,
        dev_id: str,
        cfg: dict[str, Any],
        op: str,
        *,
        app: str | None = None,
        text: str | None = None,
        value: int | None = None,
        field: str | None = None,
        submit: bool = False,
    ) -> dict[str, Any]:
        name = str(cfg.get("name") or dev_id)
        backend = self._require_backend(cfg)

        if op in ("volume_up", "volume_down"):
            cur, _, _ = self._get_volume(cfg)
            base = 50 if cur is None else cur
            delta = 8 if op == "volume_up" else -8
            new_lvl = self._set_volume(cfg, base + delta)
            return {"ok": True, "speech": f"🔊 {name} 音量 {new_lvl}%", "volume": new_lvl}

        if op == "set_volume" and value is not None:
            new_lvl = self._set_volume(cfg, value)
            return {"ok": True, "speech": f"🔊 {name} 音量已调到 {new_lvl}%", "volume": new_lvl}

        if op in self._MUTE_TARGETS:
            now_muted = self._set_mute(cfg, self._MUTE_TARGETS[op])
            return {"ok": True, "speech": f"🔇 {name} {'已静音' if now_muted else '已取消静音'}"}

        if op in ("play_pause", "next", "prev"):
            script = {
                "play_pause": (
                    'tell application "System Events"\n'
                    'if exists process "Spotify" then tell application "Spotify" to playpause\n'
                    'else if exists process "Music" then tell application "Music" to playpause\n'
                    'else key code 49\nend if\nend tell'
                ),
                "next": (
                    'tell application "System Events"\n'
                    'if exists process "Spotify" then tell application "Spotify" to next track\n'
                    'else if exists process "Music" then tell application "Music" to next track\n'
                    'else key code 124 using {command down}\nend if\nend tell'
                ),
                "prev": (
                    'tell application "System Events"\n'
                    'if exists process "Spotify" then tell application "Spotify" to previous track\n'
                    'else if exists process "Music" then tell application "Music" to previous track\n'
                    'else key code 123 using {command down}\nend if\nend tell'
                ),
            }[op]
            c, _ = self._exec_target(cfg, [OSASCRIPT_BIN, "-e", script], timeout=6.0)
            if c != 0:
                raise FleetError(f"{name} 媒体控制失败")
            label = {"play_pause": "已切换播放 / 暂停", "next": "下一首", "prev": "上一首"}[op]
            return {"ok": True, "speech": f"🎵 {name}：{label}"}

        if op in ("screen_off", "off", "lock", "power"):
            c, _ = self._exec_target(cfg, [PMSET_BIN, "displaysleepnow"], timeout=6.0)
            if c != 0:
                raise FleetError(f"{name} 息屏 / 锁屏失败")
            return {"ok": True, "speech": f"💻 {name} 已息屏"}

        if op in ("screen_on", "on"):
            c, _ = self._exec_target(cfg, [CAFFEINATE_BIN, "-u", "-t", "2"], timeout=6.0)
            if c != 0:
                raise FleetError(f"{name} 唤醒失败")
            return {"ok": True, "speech": f"💻 {name} 已唤醒"}

        if op == "brightness" and value is not None:
            lvl = max(0, min(100, int(value)))
            disp = str(cfg.get("brightness_display") or "Built-in Display")
            if not SAFE_DISPLAY_NAME_RE.fullmatch(disp):
                raise FleetError("显示器名称配置无效")
            c, out = self._exec_target(
                cfg,
                [BETTER_DISPLAY_BIN, "set", f"-name={disp}", f"-brightness={lvl / 100:.2f}"],
                timeout=6.0,
            )
            if c != 0 or "Failed" in out:
                raise FleetError(f"{name} 亮度调节失败")
            return {"ok": True, "speech": f"💻 {name} 亮度已调到 {lvl}%"}

        if op == "open_app":
            target_app = self._resolve_app_name(app or text or "", cfg)
            c, _ = self._exec_target(cfg, [OPEN_BIN, "-a", target_app], timeout=6.0)
            if c != 0:
                raise FleetError(f"{name} 打开 {target_app} 失败")
            return {"ok": True, "speech": f"💻 {name} 已打开 {target_app}"}

        if op == "frontmost":
            script = (
                'tell application "System Events"\n'
                'set p to first application process whose frontmost is true\n'
                'set n to name of p\n'
                'set w to ""\n'
                'try\nset w to name of front window of p\nend try\n'
                'return n & " | " & w\n'
                'end tell'
            )
            c, out = self._exec_target(cfg, [OSASCRIPT_BIN, "-e", script], timeout=6.0)
            if c != 0:
                raise FleetError(f"{name} 读取当前窗口失败")
            return {"ok": True, "speech": f"💻 {name} 当前窗口：{out.strip()}"}

        if op in ("window_left", "window_right", "window_full", "swap_screen"):
            if backend == "local" and Path(HS_BIN).exists():
                hs_expr = {
                    "window_left": "hs.eventtap.keyStroke({'ctrl','alt','cmd'}, 'left')",
                    "window_right": "hs.eventtap.keyStroke({'ctrl','alt','cmd'}, 'right')",
                    "window_full": "hs.eventtap.keyStroke({'ctrl','alt','cmd'}, 'return')",
                    "swap_screen": "hs.eventtap.keyStroke({'ctrl','alt','cmd'}, 'space')",
                }[op]
                c, _ = self._cmd([HS_BIN, "-q", "-t", "5", "-c", hs_expr], timeout=6.0)
                if c == 0:
                    desc = {"window_left": "窗口移至左屏", "window_right": "窗口移至右屏", "window_full": "窗口铺满当前屏", "swap_screen": "已切换屏幕焦点"}[op]
                    return {"ok": True, "speech": f"💻 {name}：{desc}"}
            kc = {"window_left": 123, "window_right": 124, "window_full": 36, "swap_screen": 49}[op]
            c, _ = self._exec_target(
                cfg,
                [OSASCRIPT_BIN, "-e", f'tell application "System Events" to key code {kc} using {{control down, option down, command down}}'],
                timeout=6.0,
            )
            if c != 0:
                raise FleetError(f"{name} 窗口操作失败")
            return {"ok": True, "speech": f"💻 {name} 已执行窗口操作"}

        key_map = {
            "up": ("key code 126", "上"),
            "down": ("key code 125", "下"),
            "left": ("key code 123", "左"),
            "right": ("key code 124", "右"),
            "scroll_up": ("key code 116", "上翻页"),
            "scroll_down": ("key code 121", "下翻页"),
            "swipe_left": ("key code 123", "左"),
            "swipe_right": ("key code 124", "右"),
            "page_up": ("key code 116", "上翻页"),
            "page_down": ("key code 121", "下翻页"),
            "ok": ("key code 36", "回车确认"),
            "back": ("key code 53", "Esc 返回"),
            "space": ("key code 49", "空格"),
            "spotlight": ("key code 49 using {command down}", "聚焦搜索"),
            "home": ("key code 126 using {control down}", "调度中心"),
            "recents": ("key code 126 using {control down}", "调度中心"),
            "mission_control": ("key code 126 using {control down}", "调度中心"),
        }
        if op in key_map:
            expr, label = key_map[op]
            c, _ = self._exec_target(
                cfg,
                [OSASCRIPT_BIN, "-e", f'tell application "System Events" to {expr}'],
                timeout=5.0,
            )
            if c != 0:
                raise FleetError(f"{name} 按键失败：{op}")
            return {"ok": True, "speech": f"💻 {name}：{label}"}

        if op == "input_text":
            raw_t = (text or "").strip(" \t")
            if not raw_t.strip():
                raise FleetError("要输入的文本为空")
            if backend == "ssh":
                marker_token = uuid.uuid4().hex
                payload = json.dumps(
                    {
                        "textB64": base64.b64encode(raw_t.encode("utf-8")).decode("ascii"),
                        "markerToken": marker_token,
                        "delayMs": 150,
                    }
                ).encode("utf-8")
                c, out = self._exec_target(
                    cfg,
                    [OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_MAC_REMOTE_PASTE],
                    timeout=8.0,
                    input_data=payload,
                )
                if c != 0:
                    raise FleetError(f"{name} 粘贴输入失败（远程剪贴板状态未确认）")
                try:
                    r_obj = json.loads(out.splitlines()[-1] if out.strip() else "{}")
                except json.JSONDecodeError as exc:
                    raise FleetError(f"{name} 粘贴输入失败（远程剪贴板状态未确认）") from exc
                if not isinstance(r_obj, dict):
                    raise FleetError(f"{name} 粘贴输入失败（远程剪贴板状态未确认）")
                pasted = r_obj.get("pasted") is True
                restored = r_obj.get("restored") is True
                reason = r_obj.get("reason")
                restore_reason = r_obj.get("restoreReason")
                safe_restore_skip = (not restored) and restore_reason in ("ownership_changed", "not_owned")
                restore_err = (not restored) and (not safe_restore_skip)
                if pasted:
                    if restore_err:
                        raise FleetError(f"{name} 已粘贴但剪贴板恢复失败")
                    return {"ok": True, "speech": f"⌨️ 已输入到 {name}"}
                suffix = "（且剪贴板恢复失败）" if restore_err else ""
                if reason == "ownership_changed":
                    raise FleetError(f"{name} 剪贴板已变更，已安全取消粘贴{suffix}")
                if reason in ("incomplete_representation", "empty_pasteboard_item"):
                    raise FleetError(f"{name} 读取当前剪贴板失败，已安全取消粘贴{suffix}")
                raise FleetError(f"{name} 粘贴输入失败{suffix}")

            with _temporary_clipboard(
                lambda argv, timeout=8.0, input_data=None: self._run_target(cfg, argv, timeout=timeout, input_data=input_data),
                raw_t.encode("utf-8"),
                time.sleep,
                0.15,
            ) as (exp_cc, marker_token):
                c, out = self._exec_target(
                    cfg,
                    [OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_MAC_OWNED_PASTE],
                    timeout=5.0,
                    input_data=json.dumps({"expectedChangeCount": exp_cc, "markerToken": marker_token}).encode("utf-8"),
                )
                if c != 0:
                    raise FleetError(f"{name} 粘贴输入失败")
                try:
                    p_obj = json.loads(out.splitlines()[-1] if out.strip() else "{}")
                except json.JSONDecodeError as exc:
                    raise FleetError(f"{name} 粘贴输入失败") from exc
                if not isinstance(p_obj, dict):
                    raise FleetError(f"{name} 粘贴输入失败")
                if p_obj.get("pasted") is False and p_obj.get("reason") == "ownership_changed":
                    raise FleetError(f"{name} 剪贴板已变更，已安全取消粘贴")
                if p_obj.get("pasted") is not True:
                    raise FleetError(f"{name} 粘贴输入失败")
            return {"ok": True, "speech": f"⌨️ 已输入到 {name}"}

        if op == "app_input_text":
            raw_t = text or ""
            target_app = self._resolve_app_name(app or "", cfg)
            if not raw_t.strip():
                raise FleetError("要输入的文本为空")
            candidates = MAC_APP_FALLBACK_NAMES.get(target_app, [target_app])
            field_hint = (field or "").strip().lower()
            is_browser = target_app in MAC_BROWSER_APPS
            if field_hint == "address" and not is_browser:
                raise FleetError(f"{target_app} 不支持地址栏输入")
            if field_hint == "new" and target_app not in MAC_NEW_DOC_APPS:
                raise FleetError(f"{target_app} 不支持新建文档输入")
            # Browser submit targets the address/search bar. With any other named field it would ignore that
            # field and send Return from the address bar, so refuse before a key is pressed.
            if is_browser and submit and field_hint not in ("", "address", "search"):
                raise FleetError(f"{target_app} 的「{field_hint}」字段不支持直接提交，已取消，未输入任何内容")

            def _paste_with_guard(
                paste_text: str,
                expected_names: list[str] | None = None,
                *,
                expected_pid: int | None = None,
                expected_bundle_id: str | None = None,
                expected_focus: dict[str, Any] | None = None,
                require_editable: bool = True,
                allow_terminal_group: bool = False,
                require_spotlight_focus: bool = False,
                submit_return: bool = False,
            ) -> None:
                if backend == "ssh":
                    marker_token = uuid.uuid4().hex
                    r_payload: dict[str, Any] = {
                        "textB64": base64.b64encode(paste_text.encode("utf-8")).decode("ascii"),
                        "markerToken": marker_token,
                        "delayMs": 150,
                    }
                    if expected_names:
                        r_payload["expectedAppNames"] = expected_names
                    if expected_pid is not None:
                        r_payload["expectedPid"] = expected_pid
                    if expected_bundle_id:
                        r_payload["expectedBundleID"] = expected_bundle_id
                    if expected_focus:
                        r_payload["expectedFocus"] = expected_focus
                    if require_editable:
                        r_payload["requireEditableFocus"] = True
                    if allow_terminal_group:
                        r_payload["allowTerminalGroup"] = True
                    if require_spotlight_focus:
                        r_payload["requireSpotlightFocus"] = True
                    if submit_return:
                        r_payload["submitReturn"] = True
                    if is_browser or target_app == "Spotlight":
                        r_payload["isFullReplace"] = True
                    c_p, out_p = self._exec_target(
                        cfg,
                        [OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_MAC_REMOTE_PASTE],
                        timeout=8.0,
                        input_data=json.dumps(r_payload).encode("utf-8"),
                    )
                    if c_p != 0:
                        raise FleetError(f"{name} 粘贴输入失败")
                    try:
                        r_obj = json.loads(out_p.splitlines()[-1] if out_p.strip() else "{}")
                    except json.JSONDecodeError as exc:
                        raise FleetError(f"{name} 粘贴输入失败") from exc
                    if not isinstance(r_obj, dict):
                        raise FleetError(f"{name} 粘贴输入失败")
                    if r_obj.get("pasted") is False and r_obj.get("reason") == "focus_changed":
                        raise FleetError(f"未能聚焦 {target_app} 输入框，已安全取消输入")
                    if r_obj.get("pasted") is False and r_obj.get("reason") == "ownership_changed":
                        raise FleetError(f"{name} 剪贴板已变更，已安全取消粘贴")
                    if r_obj.get("pasted") is not True:
                        raise FleetError(f"{name} 粘贴输入失败")
                    if r_obj.get("restored") is not True and r_obj.get("restoreReason") not in ("ownership_changed", "not_owned"):
                        raise FleetError(f"{name} 已粘贴但剪贴板恢复失败")
                    if submit_return and r_obj.get("submitted") is not True:
                        if r_obj.get("reason") == "paste_unverified":
                            raise FleetError(f"已粘贴到 {target_app}，但未确认内容写入，已取消发送回车")
                        raise FleetError(f"未能聚焦 {target_app}，已取消发送回车")
                    return

                with _temporary_clipboard(
                    lambda argv, timeout=8.0, input_data=None: self._run_target(cfg, argv, timeout=timeout, input_data=input_data),
                    paste_text.encode("utf-8"),
                    self.sleep,
                    0.15,
                ) as (exp_cc, marker_token):
                    paste_req: dict[str, Any] = {
                        "expectedChangeCount": exp_cc,
                        "markerToken": marker_token,
                        "expectedText": paste_text,
                    }
                    if expected_names:
                        paste_req["expectedAppNames"] = expected_names
                    if expected_pid is not None:
                        paste_req["expectedPid"] = expected_pid
                    if expected_bundle_id:
                        paste_req["expectedBundleID"] = expected_bundle_id
                    if expected_focus:
                        paste_req["expectedFocus"] = expected_focus
                    if require_editable:
                        paste_req["requireEditableFocus"] = True
                    if allow_terminal_group:
                        paste_req["allowTerminalGroup"] = True
                    if require_spotlight_focus:
                        paste_req["requireSpotlightFocus"] = True
                    if submit_return:
                        paste_req["submitReturn"] = True
                    if is_browser or target_app == "Spotlight":
                        paste_req["isFullReplace"] = True
                    c_p, out_p = self._exec_target(
                        cfg,
                        [OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_MAC_OWNED_PASTE],
                        timeout=5.0,
                        input_data=json.dumps(paste_req).encode("utf-8"),
                    )
                    if c_p != 0:
                        raise FleetError(f"{name} 粘贴输入失败")
                    try:
                        p_obj = json.loads(out_p.splitlines()[-1] if out_p.strip() else "{}")
                    except json.JSONDecodeError as exc:
                        raise FleetError(f"{name} 粘贴输入失败") from exc
                    if not isinstance(p_obj, dict):
                        raise FleetError(f"{name} 粘贴输入失败")
                    if p_obj.get("pasted") is False and p_obj.get("reason") == "focus_changed":
                        raise FleetError(f"未能聚焦 {target_app} 输入框，已安全取消输入")
                    if p_obj.get("pasted") is False and p_obj.get("reason") == "ownership_changed":
                        raise FleetError(f"{name} 剪贴板已变更，已安全取消粘贴")
                    if p_obj.get("pasted") is not True:
                        raise FleetError(f"{name} 粘贴输入失败")
                    if submit_return and p_obj.get("submitted") is not True:
                        if p_obj.get("reason") == "paste_unverified":
                            raise FleetError(f"已粘贴到 {target_app}，但未确认内容写入，已取消发送回车")
                        raise FleetError(f"未能聚焦 {target_app}，已取消发送回车")

            def _run_prepare(prep_payload: dict[str, Any]) -> dict[str, Any]:
                c_prep, out_prep = self._exec_target(
                    cfg,
                    [OSASCRIPT_BIN, "-l", "JavaScript", "-e", _JXA_MAC_PREPARE_INPUT],
                    timeout=5.0,
                    input_data=json.dumps(prep_payload).encode("utf-8"),
                )
                if c_prep != 0:
                    return {"ok": False}
                try:
                    parsed = json.loads(out_prep.splitlines()[-1] if out_prep.strip() else "{}")
                except json.JSONDecodeError:
                    return {"ok": False}
                return parsed if isinstance(parsed, dict) else {"ok": False}

            if target_app == "Spotlight":
                clean_sp = _sanitize_for_terminal(raw_t)
                if not clean_sp:
                    raise FleetError("要输入的文本为空")
                c_sp, _ = self._exec_target(
                    cfg,
                    [OSASCRIPT_BIN, "-e", 'tell application "System Events" to key code 49 using {command down}'],
                    timeout=5.0,
                )
                if c_sp != 0:
                    raise FleetError(f"{name} 打开聚焦搜索失败")
                self.sleep(0.25)
                prep_sp = _run_prepare({"isSpotlight": True})
                if prep_sp.get("ok") is not True or not isinstance(prep_sp.get("focus"), dict):
                    raise FleetError("未能聚焦 Spotlight 输入框，已安全取消输入")
                _paste_with_guard(
                    clean_sp,
                    expected_names=["Spotlight"],
                    expected_focus=prep_sp["focus"],
                    require_editable=True,
                    require_spotlight_focus=True,
                    submit_return=bool(submit),
                )
                preview = clean_sp[:40]
                return {"ok": True, "speech": f"⌨️ 已在 Spotlight 输入：{preview}"}

            opened_app = None
            for cand in candidates:
                c_open, _ = self._exec_target(cfg, [OPEN_BIN, "-a", cand], timeout=6.0)
                if c_open == 0:
                    opened_app = cand
                    break
            if not opened_app:
                raise FleetError(f"{name} 找不到或无法打开 {target_app}")

            expected_front = list(dict.fromkeys(candidates + [opened_app]))
            expected_front_low = {a.lower() for a in expected_front if a}
            front_ok = False
            front_pid: int | None = None
            front_bundle_id: str | None = None
            for _ in range(15):
                c_fm, out_fm = self._exec_target(
                    cfg,
                    [OSASCRIPT_BIN, "-e", _AS_MAC_PROBE_FRONTMOST],
                    timeout=3.0,
                )
                if c_fm == 0:
                    parts = out_fm.strip().split("\t")
                    fm_low = parts[0].strip().lower() if parts else ""
                    if fm_low and fm_low in expected_front_low:
                        front_ok = True
                        if len(parts) >= 2 and parts[1].strip():
                            front_bundle_id = parts[1].strip()
                        if len(parts) >= 3 and parts[2].strip().isdigit():
                            front_pid = int(parts[2].strip())
                        break
                self.sleep(0.15)
            if not front_ok:
                raise FleetError(f"等待 {opened_app} 切到前台超时，已安全取消输入")

            prep_req: dict[str, Any] = {
                "appName": opened_app,
                "fieldHint": field_hint,
                "isBrowser": bool(is_browser),
                "isSubmit": bool(submit),
                "expectedAppNames": expected_front,
                "allowTerminalGroup": (target_app in MAC_PURE_TERMINAL_APPS),
                # By canonical name or bundle id: the opened name can be the localized "备忘录".
                "isNotes": target_app == "Notes" or (front_bundle_id or "").lower() == "com.apple.notes",
            }
            if front_pid is not None:
                prep_req["expectedPid"] = front_pid
            if front_bundle_id:
                prep_req["expectedBundleID"] = front_bundle_id
            prep_res = _run_prepare(prep_req)
            if prep_res.get("ok") is not True or not isinstance(prep_res.get("focus"), dict):
                raise FleetError(f"{opened_app} 准备输入框失败，已安全取消输入")
            is_terminal_surface = (target_app in MAC_PURE_TERMINAL_APPS) or (prep_res.get("surface") == "terminal")
            sanitized_t = _sanitize_for_terminal(raw_t) if is_terminal_surface else _sanitize_for_desktop_composer(raw_t)
            if not sanitized_t:
                raise FleetError("要输入的文本为空")
            _paste_with_guard(
                sanitized_t,
                expected_names=expected_front,
                expected_pid=front_pid,
                expected_bundle_id=front_bundle_id,
                expected_focus=prep_res["focus"],
                require_editable=True,
                allow_terminal_group=(target_app in MAC_PURE_TERMINAL_APPS),
                submit_return=bool(submit),
            )
            preview = sanitized_t.replace("\n", " ")[:40]
            return {"ok": True, "speech": f"⌨️ 已在 {opened_app} 输入：{preview}"}

        if op == "screenshot":
            if backend != "local":
                raise FleetError("远程 Mac 截图暂仅支持本机")
            out_path = _unique_capture_path(self.captures_dir, dev_id)
            c, _ = self._cmd([SCREENCAPTURE_BIN, "-x", str(out_path)], timeout=6.0)
            if c != 0 or not out_path.exists():
                raise FleetError(f"{name} 截图失败")
            return {"ok": True, "speech": f"📸 {name} 截图已保存", "path": str(out_path)}

        if op == "run_shortcut":
            sc_name = (app or text or "").strip()
            if not sc_name or not SAFE_SHORTCUT_RE.fullmatch(sc_name):
                raise FleetError("快捷指令名称无效")
            c, _ = self._exec_target(cfg, [SHORTCUTS_BIN, "run", sc_name], timeout=12.0)
            if c != 0:
                raise FleetError(f"运行快捷指令「{sc_name}」失败")
            return {"ok": True, "speech": f"⚡ {name} 已执行快捷指令：{sc_name}"}

        raise FleetError(f"{name} 暂不支持操作：{op}")


class IPhoneMirrorBackend:
    """Controls an iPhone through macOS iPhone Mirroring and Shortcuts."""

    def __init__(
        self,
        *,
        run: Callable[..., subprocess.CompletedProcess[Any]] = _default_run,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self.run = run
        self.sleep = sleep

    def _cmd(
        self,
        argv: list[str],
        timeout: float = 8.0,
        input_data: bytes | str | None = None,
    ) -> tuple[int, str]:
        try:
            if input_data is not None:
                proc = self.run(argv, timeout=timeout, input_data=input_data)
            else:
                proc = self.run(argv, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise FleetError(f"命令执行失败：{type(exc).__name__}") from exc
        return proc.returncode, _decode_out(proc)

    def status(self, dev_id: str, cfg: dict[str, Any]) -> dict[str, Any]:
        name = str(cfg.get("name") or dev_id)
        script = (
            'tell application "System Events"\n'
            f'set matches to every application process whose bundle identifier is "{IPHONE_MIRROR_BUNDLE_ID}"\n'
            'if (count of matches) is 0 then return "not_running"\n'
            'tell item 1 of matches\n'
            'try\n'
            'set m to menu 1 of menu bar item 4 of menu bar 1\n'
            'repeat with mi in menu items of m\n'
            'try\n'
            'if value of attribute "AXMenuItemCmdChar" of mi is "1" then\n'
            'if enabled of mi then\n'
            'return "connected"\n'
            'else\n'
            'return "standby"\n'
            'end if\n'
            'end if\n'
            'end try\n'
            'end repeat\n'
            'end try\n'
            'return "running"\n'
            'end tell\n'
            'end tell'
        )
        try:
            c, out = self._cmd([OSASCRIPT_BIN, "-e", script], timeout=3.0)
        except FleetError:
            return {"online": False, "running": False, "state": "error", "name": name}
        st = out.splitlines()[-1].strip() if (c == 0 and out.strip()) else "not_running"
        return {
            "online": st == "connected",
            "running": st != "not_running",
            "state": st,
            "name": name,
        }

    def _verify_frontmost_mirror(self) -> bool:
        script = (
            'tell application "System Events"\n'
            'set p to first application process whose frontmost is true\n'
            'set pBid to ""\n'
            'try\nset pBid to (bundle identifier of p) as text\nend try\n'
            f'if pBid is not "{IPHONE_MIRROR_BUNDLE_ID}" then return "not_frontmost"\n'
            'if (count of windows of p) is 0 then return "no_window"\n'
            'return pBid\n'
            'end tell'
        )
        c, out = self._cmd([OSASCRIPT_BIN, "-e", script], timeout=2.5)
        return c == 0 and out.strip() == IPHONE_MIRROR_BUNDLE_ID

    def _ensure_frontmost_or_fail(self, cfg: dict[str, Any]) -> None:
        st = self.status("iphone", cfg)
        if not st.get("running"):
            self._cmd([OPEN_BIN, "-b", IPHONE_MIRROR_BUNDLE_ID], timeout=5.0)
            self.sleep(0.8)
        self._cmd([OSASCRIPT_BIN, "-e", f'tell application id "{IPHONE_MIRROR_BUNDLE_ID}" to activate'], timeout=4.0)
        for _ in range(6):
            if self._verify_frontmost_mirror():
                return
            self.sleep(0.1)
        raise FleetError("iPhone 镜像窗口未处于前台或无可见窗口，已安全取消输入")

    def _guarded_keystroke(
        self,
        expr: str,
        *,
        menu_char: str | None = None,
        ownership: tuple[int, str] | None = None,
    ) -> None:
        # Bind menu actions directly to verified ScreenContinuity process and recheck clipboard ownership atomically before paste.
        header = ""
        ownership_block = ""
        if ownership is not None:
            exp_cc, marker_token = ownership
            if not re.fullmatch(r"[0-9a-f]{32}", marker_token):
                raise FleetError("剪贴板归属令牌无效")
            header = 'use framework "AppKit"\nuse scripting additions\n'
            ownership_block = (
                "set pb to current application's NSPasteboard's generalPasteboard()\n"
                f'if ((pb\'s changeCount()) as integer) is not {int(exp_cc)} then error "ownership_changed"\n'
                f'set mObj to pb\'s stringForType:"{EPHEMERAL_PASTE_MARKER_UTI}"\n'
                f'if mObj is missing value or (mObj as text) is not "{marker_token}" then error "ownership_changed"\n'
            )

        if menu_char is not None:
            safe_ch = menu_char[:1]
            menu_block = (
                'set didClick to false\n'
                'try\n'
                'repeat with mb in menu bar items of menu bar 1 of p\n'
                'repeat with mi in menu items of menu 1 of mb\n'
                'try\n'
                f'if (value of attribute "AXMenuItemCmdChar" of mi as text) is "{safe_ch}" and (enabled of mi) then\n'
                f'{ownership_block}'
                'click mi\n'
                'set didClick to true\n'
                'exit repeat\n'
                'end if\n'
                'on error errMsg\n'
                'if errMsg contains "ownership_changed" then error "ownership_changed"\n'
                'end try\n'
                'end repeat\n'
                'if didClick then exit repeat\n'
                'end repeat\n'
                'on error errOuter\n'
                'if errOuter contains "ownership_changed" then error "ownership_changed"\n'
                'end try\n'
                'if not didClick then error "menu_not_found"\n'
            )
        else:
            menu_block = (
                'if not (frontmost of p) then error "lost_focus"\n'
                f'{ownership_block}'
                f'{expr}\n'
            )
        atomic_script = (
            f'{header}'
            'tell application "System Events"\n'
            'set p to first application process whose frontmost is true\n'
            'set pBid to ""\n'
            'try\nset pBid to (bundle identifier of p) as text\nend try\n'
            f'if pBid is not "{IPHONE_MIRROR_BUNDLE_ID}" then error "not_frontmost"\n'
            'if (count of windows of p) is 0 then error "no_window"\n'
            f'{menu_block}'
            'end tell'
        )
        c, out = self._cmd([OSASCRIPT_BIN, "-e", atomic_script], timeout=4.0)
        if c != 0:
            if "ownership_changed" in out:
                raise FleetError("剪贴板已变更，已安全取消粘贴")
            raise FleetError("iPhone 镜像窗口未聚焦或已切走，已安全取消按键")

    def _paste_text(self, text: str) -> None:
        if not self._verify_frontmost_mirror():
            raise FleetError("iPhone 镜像焦点已切走，已安全取消粘贴")
        with _temporary_clipboard(self.run, text.encode("utf-8"), self.sleep, 0.20) as ownership:
            self._guarded_keystroke('keystroke "v" using {command down}', menu_char="v", ownership=ownership)

    def execute(
        self,
        dev_id: str,
        cfg: dict[str, Any],
        op: str,
        *,
        app: str | None = None,
        text: str | None = None,
    ) -> dict[str, Any]:
        name = str(cfg.get("name") or dev_id)
        app_name = str(cfg.get("app_name") or IPHONE_MIRROR_APP)
        if not SAFE_APP_NAME_RE.fullmatch(app_name):
            app_name = IPHONE_MIRROR_APP

        if op in ("open", "connect", "on", "wake"):
            c, _ = self._cmd([OPEN_BIN, "-b", IPHONE_MIRROR_BUNDLE_ID], timeout=6.0)
            if c != 0:
                raise FleetError(f"无法打开 {name}")
            return {"ok": True, "speech": f"📱 已打开 {name} 镜像"}

        if op in ("close", "disconnect", "off", "sleep"):
            c, _ = self._cmd([OSASCRIPT_BIN, "-e", f'tell application id "{IPHONE_MIRROR_BUNDLE_ID}" to quit'], timeout=5.0)
            if c != 0:
                raise FleetError(f"无法关闭 {name} 镜像")
            return {"ok": True, "speech": f"📱 已关闭 {name} 镜像"}

        if op == "power":
            st = self.status(dev_id, cfg)
            if st.get("running"):
                c, _ = self._cmd([OSASCRIPT_BIN, "-e", f'tell application id "{IPHONE_MIRROR_BUNDLE_ID}" to quit'], timeout=5.0)
                if c != 0:
                    raise FleetError(f"无法关闭 {name} 镜像")
                return {"ok": True, "speech": f"📱 已关闭 {name} 镜像"}
            c, _ = self._cmd([OPEN_BIN, "-b", IPHONE_MIRROR_BUNDLE_ID], timeout=6.0)
            if c != 0:
                raise FleetError(f"无法打开 {name} 镜像")
            return {"ok": True, "speech": f"📱 已打开 {name} 镜像"}

        if op == "shortcut":
            sc_name = (app or text or "").strip()
            if not sc_name or not SAFE_SHORTCUT_RE.fullmatch(sc_name):
                raise FleetError("请提供有效的 iPhone/Mac 快捷指令名称")
            c, _ = self._cmd([SHORTCUTS_BIN, "run", sc_name], timeout=12.0)
            if c != 0:
                raise FleetError(f"执行快捷指令「{sc_name}」失败")
            return {"ok": True, "speech": f"⚡ 已通过快捷指令触发：{sc_name}"}

        if op in ("volume_up", "volume_down", "mute", "unmute"):
            raise FleetError(f"{name} 镜像暂不支持远端物理音量键，请使用手机侧键或快捷指令")

        if op == "screenshot":
            raise FleetError(f"{name} 镜像暂不支持远端静默截屏，请在手机上触发或使用快捷指令")

        self._ensure_frontmost_or_fail(cfg)

        if op == "open_app":
            target_app = (app or text or "").strip()
            if not target_app or not SAFE_APP_NAME_RE.fullmatch(target_app):
                raise FleetError("请说出要打开的 iPhone 应用名")
            self._guarded_keystroke('keystroke "3" using {command down}', menu_char="3")
            self.sleep(0.35)
            self._paste_text(target_app)
            self.sleep(0.35)
            self._guarded_keystroke("key code 36")
            return {"ok": True, "speech": f"📱 {name} 正在打开 {target_app}"}

        if op == "input_text":
            raw_t = (text or "").strip(" \t")
            if not raw_t.strip():
                raise FleetError("要输入的文本为空")
            self._paste_text(raw_t)
            return {"ok": True, "speech": f"⌨️ 已输入到 {name}"}

        cmd_map = {
            "home": ('keystroke "1" using {command down}', "已回主屏幕", "1"),
            "recents": ('keystroke "2" using {command down}', "已打开应用切换器", "2"),
            "app_switcher": ('keystroke "2" using {command down}', "已打开应用切换器", "2"),
            "spotlight": ('keystroke "3" using {command down}', "已打开 Spotlight 搜索", "3"),
            "back": ("key code 53", "已返回", None),
            "ok": ("key code 36", "已确认", None),
            "tap": ("key code 36", "已点击", None),
            "up": ("key code 126", "上滑", None),
            "down": ("key code 125", "下滑", None),
            "left": ("key code 123", "左滑", None),
            "right": ("key code 124", "右滑", None),
            "scroll_up": ("key code 126", "上滑", None),
            "scroll_down": ("key code 125", "下滑", None),
            "swipe_left": ("key code 123", "左滑", None),
            "swipe_right": ("key code 124", "右滑", None),
        }
        if op in cmd_map:
            expr, label, menu_char = cmd_map[op]
            self._guarded_keystroke(expr, menu_char=menu_char)
            return {"ok": True, "speech": f"📱 {name}：{label}"}

        raise FleetError(f"{name} 暂不支持操作：{op}")
