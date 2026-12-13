#!/usr/bin/env python3
"""Deterministic dictation cleanup, filler-word removal, terminology normalization, and polish guardrails."""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
from typing import Any

DEFAULT_GLOSSARY_PATH = Path.home() / ".local/share/vibe-remote/glossary.json"

# Focused high-signal hotwords for Qwen3-ASR (kept compact to preserve fast decoding latency).
DEFAULT_HOTWORDS: tuple[str, ...] = (
    "Codex",
    "Claude Code",
    "Gemini",
    "Antigravity",
    "DeepSeek",
    "Cursor",
    "Ghostty",
    "GitHub",
    "Playwright",
    "Cloudflare",
    "Supabase",
    "Vercel",
    "Next.js",
    "TypeScript",
    "Swift",
    "Python",
    "pytest",
    "MCP",
    "Skill",
    "API",
    "SDK",
    "CLI",
    "JSON",
    "Markdown",
    "Docker",
    "SQLite",
    "OAuth",
    "Webhook",
    "PR",
    "git commit",
    "worktree",
    "LaunchAgent",
    "VibeRemote",
    "Obsidian",
    "Hammerspoon",
    "macOS",
    "iCloud",
    "飞书",
    "竖屏",
    "横屏",
    "主屏",
    "副屏",
    "智能电视",
    "松下空调",
    "奥克斯空调",
    "扫风",
    "风向",
)

# Built-in Chinese phonetic ASR misrecognitions -> accurate technical terms.
# Ordered longest-first at compile time; only unambiguous phonetic spellings live here.
_PHONETIC_REPLACEMENTS: tuple[tuple[str, str], ...] = (
    ("克劳德扣", "Claude Code"),
    ("克劳德code", "Claude Code"),
    ("克劳德 code", "Claude Code"),
    ("安提格拉维蒂", "Antigravity"),
    ("克劳德福莱尔", "Cloudflare"),
    ("克劳福莱尔", "Cloudflare"),
    ("盖特哈布", "GitHub"),
    ("给它哈布", "GitHub"),
    ("扣代克斯", "Codex"),
    ("口带克斯", "Codex"),
    ("普莱瑞特", "Playwright"),
    ("迪普西克", "DeepSeek"),
    ("苏帕贝斯", "Supabase"),
    ("杰米尼", "Gemini"),
    ("哲米尼", "Gemini"),
    ("斯威夫特", "Swift"),
    ("派斯特", "pytest"),
    ("麦西批", "MCP"),
    ("沃克垂", "worktree"),
    ("高斯蒂", "Ghostty"),
    ("派森", "Python"),
    ("马克当", "Markdown"),
    ("艾斯迪凯", "SDK"),
    ("西艾尔艾", "CLI"),
)

# Case-insensitive ASCII multi-word / product spellings protected from corrupting URLs, paths, or snake_case.
_ASCII_BOUNDARY_REPLACEMENTS: tuple[tuple[str, str], ...] = (
    (r"claude[\s_-]+code", "Claude Code"),
    (r"vibe[\s_-]+remote", "VibeRemote"),
    (r"pull[\s_-]+request", "Pull Request"),
    (r"launch[\s_-]+agent", "LaunchAgent"),
    (r"core[\s_-]+bluetooth", "CoreBluetooth"),
    (r"cloud[\s_-]+flare", "Cloudflare"),
    (r"deep[\s_-]+seek", "DeepSeek"),
    (r"supa[\s_-]+base", "Supabase"),
    (r"play[\s_-]+right", "Playwright"),
    (r"play[\s_-]+wright", "Playwright"),
    (r"work[\s_-]+tree", "worktree"),
    (r"next[\s._-]+js", "Next.js"),
    (r"type[\s_-]+script", "TypeScript"),
    (r"java[\s_-]+script", "JavaScript"),
    (r"tail[\s_-]+wind", "Tailwind"),
    (r"vs[\s_-]+code", "VS Code"),
    (r"py[\s_-]+test", "pytest"),
    (r"git[\s]+commit", "git commit"),
    (r"git[\s]+push", "git push"),
    (r"git[\s]+pull", "git pull"),
    (r"git[\s]+status", "git status"),
    (r"git[\s]+diff", "git diff"),
    (r"git[\s]+merge", "git merge"),
    (r"git[\s]+rebase", "git rebase"),
    (r"github", "GitHub"),
    (r"codex", "Codex"),
    (r"antigravity", "Antigravity"),
    (r"gemini", "Gemini"),
    (r"deepseek", "DeepSeek"),
    (r"cloudflare", "Cloudflare"),
    (r"wrangler", "Wrangler"),
    (r"supabase", "Supabase"),
    (r"vercel", "Vercel"),
    (r"playwright", "Playwright"),
    (r"typescript", "TypeScript"),
    (r"javascript", "JavaScript"),
    (r"tailwind", "Tailwind"),
    (r"ghostty", "Ghostty"),
    (r"ghosty", "Ghostty"),
    (r"cursor", "Cursor"),
    (r"xcode", "Xcode"),
    (r"obsidian", "Obsidian"),
    (r"hammerspoon", "Hammerspoon"),
    (r"sqlite", "SQLite"),
    (r"postgresql", "PostgreSQL"),
    (r"docker", "Docker"),
    (r"python", "Python"),
    (r"pytest", "pytest"),
    (r"swift", "Swift"),
    (r"markdown", "Markdown"),
    (r"oauth", "OAuth"),
    (r"webhook", "Webhook"),
    (r"macos", "macOS"),
    (r"icloud", "iCloud"),
    (r"macbook", "MacBook"),
    (r"iphone", "iPhone"),
    (r"android", "Android"),
    (r"ffmpeg", "FFmpeg"),
    (r"openai", "OpenAI"),
    (r"anthropic", "Anthropic"),
    (r"stripe", "Stripe"),
    (r"qwen", "Qwen"),
    (r"mcp", "MCP"),
    (r"api", "API"),
    (r"sdk", "SDK"),
    (r"cli", "CLI"),
    (r"json", "JSON"),
    (r"yaml", "YAML"),
    (r"html", "HTML"),
    (r"css", "CSS"),
    (r"sql", "SQL"),
    (r"ssh", "SSH"),
    (r"adb", "ADB"),
    (r"pdf", "PDF"),
    (r"ppt", "PPT"),
    (r"ui", "UI"),
    (r"ux", "UX"),
    (r"mvp", "MVP"),
    (r"prd", "PRD"),
    (r"seo", "SEO"),
    (r"geo", "GEO"),
    (r"rag", "RAG"),
    (r"llm", "LLM"),
    (r"asr", "ASR"),
    (r"tts", "TTS"),
    (r"mlx", "MLX"),
    (r"nsfw", "NSFW"),
    (r"byok", "BYOK"),
    (r"atvv", "ATVV"),
    (r"adpcm", "ADPCM"),
    (r"hid", "HID"),
    (r"ble", "BLE"),
    (r"pr", "PR"),
)

_ASCII_BOUNDARY_COMPILED: tuple[tuple[re.Pattern[str], str], ...] = tuple(
    (
        re.compile(r"(?<![A-Za-z0-9_./:-])(?:" + pat + r")(?![A-Za-z0-9_./:-])", re.IGNORECASE),
        repl,
    )
    for pat, repl in _ASCII_BOUNDARY_REPLACEMENTS
)

_PHONETIC_COMPILED: tuple[tuple[re.Pattern[str], str], ...] = tuple(
    (re.compile(re.escape(src), re.IGNORECASE), dst)
    for src, dst in sorted(_PHONETIC_REPLACEMENTS, key=lambda kv: len(kv[0]), reverse=True)
)

# Spoken hesitation fillers that are safe to remove ONLY at clause boundaries or when punctuated.
# Note: bare "那个" / "就是" / "然后" directly inside a noun/verb phrase (e.g. "那个文件", "问题就是这里")
# are intentionally NOT stripped so real meaning is never altered.
_LEADING_FILLER_RE = re.compile(
    r"^(?:"
    r"(?:嗯+|呃+|啊+|哦+|哎+|诶+|唉+|嗯哼|那个那个|这个这个|就是就是|然后然后)"
    r"|(?:那个|就是说|怎么说呢|然后呢|其实吧|反正就是|也就是说|这么说吧|行吧|好吧)"
    r")(?:[\s，,、；;…~～]+|$)"
)

_CLAUSE_FILLER_RE = re.compile(
    r"([，,。！？!?；;、]\s*)"
    r"(?:嗯+|呃+|啊+|哦+|哎+|诶+|嗯哼|那个|就是说|怎么说呢|然后呢|其实吧|反正就是|也就是说|这么说吧|对吧|对不对|你知道吧|你知道吗|你懂吧)"
    r"(?=[，,、；;…~～])"
)

_INLINE_HESITATION_RE = re.compile(
    r"(?:^|(?<=[\s，,。！？!?；;、]))(?:呃+|嗯+|嗯哼)(?=[\u4e00-\u9fffA-Za-z0-9])"
)

_MID_FILLER_PHRASE_RE = re.compile(
    r"(?:就是说|怎么说呢|然后呢|其实吧|反正就是|这么说吧)(?=[，,、])"
)

# Trailing conversational filler tags only before declarative period/end (NEVER strip real questions ending in ?/？).
_TRAILING_TAG_RE = re.compile(
    r"[，,、\s]*(?:对吧|你知道吧|你知道吗|怎么说呢|嗯哼|呃+|嗯+)(?=[。\.!！]?$)"
)

# Explicit spoken stutters (never includes valid Chinese reduplication like 看看/试试/好好/慢慢/一步步).
_STUTTER_RE = re.compile(
    r"(就是|然后|这个|那个|所以|但是|因为|而且|如果|需要|应该|可以|把|我|你|他|在|要)\1+"
)

# Filler-only short replies that must not be erased when the whole utterance is just a short confirmation.
_PUNCT_CLEAN_RULES: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"[，,、]{2,}"), "，"),
    (re.compile(r"[，,、]\s*([。！？!?；;])"), r"\1"),
    (re.compile(r"([。！？!?；;])\s*[，,、]+"), r"\1"),
    (re.compile(r"^[，,、；;\s]+"), ""),
    (re.compile(r"[ \t]{2,}"), " "),
)

_GLOSSARY_CACHE: dict[str, Any] = {"path": None, "mtime": None, "data": {"hotwords": [], "replacements": {}}}

_ASSISTANT_REFUSAL_PREFIXES = (
    "好的，我",
    "好的,我",
    "我可以帮你",
    "我无法",
    "抱歉，我",
    "抱歉,我",
    "作为AI",
    "作为人工智能",
    "以下是",
    "整理后的",
    "精修后的",
    "润色后的",
    "请问你",
    "Sure,",
    "Here is",
    "I cannot",
    "I can't",
)


def resolve_glossary_path(explicit_path: Path | str | None = None) -> Path:
    if explicit_path is not None:
        return Path(explicit_path).expanduser()
    env_path = os.environ.get("VIBE_REMOTE_GLOSSARY_PATH", "").strip()
    if env_path:
        return Path(env_path).expanduser()
    return DEFAULT_GLOSSARY_PATH


def load_user_glossary(path: Path | str | None = None) -> dict[str, Any]:
    """Loads optional JSON glossary with mtime caching. Never raises on missing/corrupt files."""
    resolved = resolve_glossary_path(path)
    try:
        st = resolved.stat()
    except OSError:
        return {"hotwords": [], "replacements": {}}

    if _GLOSSARY_CACHE["path"] == str(resolved) and _GLOSSARY_CACHE["mtime"] == st.st_mtime_ns:
        return _GLOSSARY_CACHE["data"]

    try:
        raw = json.loads(resolved.read_text(encoding="utf-8"))
    except Exception:
        return {"hotwords": [], "replacements": {}}

    hotwords: list[str] = []
    if isinstance(raw, dict) and isinstance(raw.get("hotwords"), list):
        for item in raw["hotwords"]:
            if isinstance(item, str) and item.strip():
                hotwords.append(item.strip())

    replacements: dict[str, str] = {}
    if isinstance(raw, dict) and isinstance(raw.get("replacements"), dict):
        for k, v in raw["replacements"].items():
            if isinstance(k, str) and isinstance(v, str) and k.strip() and v.strip():
                replacements[k.strip()] = v.strip()

    data = {"hotwords": hotwords, "replacements": replacements}
    _GLOSSARY_CACHE["path"] = str(resolved)
    _GLOSSARY_CACHE["mtime"] = st.st_mtime_ns
    _GLOSSARY_CACHE["data"] = data
    return data


def merge_hotwords_with_glossary(
    base_hotwords: list[str] | tuple[str, ...] | None = None,
    glossary: dict[str, Any] | None = None,
    max_terms: int = 72,
) -> list[str]:
    """Merges caller hotwords + user glossary hotwords (user terms prioritized), deduped and bounded."""
    gloss = glossary if glossary is not None else load_user_glossary()
    base = list(DEFAULT_HOTWORDS) if base_hotwords is None else list(base_hotwords)
    seen: set[str] = set()
    merged: list[str] = []
    for term in list(gloss.get("hotwords", [])) + base:
        t = str(term).strip()
        if not t:
            continue
        key = t.lower()
        if key in seen:
            continue
        seen.add(key)
        merged.append(t)
        if len(merged) >= max_terms:
            break
    return merged


# Literal spans protected verbatim across ALL cleanup passes (filler removal, terminology, punctuation):
# 1. Inline backtick code spans
# 2. HTTP(S) URLs (preserves ASCII `?` query strings; stops at whitespace or CJK punctuation)
# 3. POSIX / home / relative file paths (including non-ASCII filenames like /tmp/杰森.json or /tmp/我我.txt)
# 4. Lowercase CLI command lines (e.g. "docker run python", "swift test", "python3 -m unittest")
_LITERAL_SPAN_RE = re.compile(
    r"`[^`\n]+`"
    r"|https?://[^\s，,、。！；;？）)\]`]+"
    r"|(?<![A-Za-z0-9])(?:~/|/|\./|\.\./)[^\s，,、。！？!?；;）)\]`]+"
    r"|(?<![A-Za-z0-9_./:-])(?:docker|python3?|swift|pytest|git|npm|pnpm|yarn|uv|curl|ssh|adb|wrangler|ffmpeg)"
    r"(?:\s+[a-z0-9_./:@=-]+)+"
)

# High-value literal spans (code, URLs, file paths) that LLM polish must never alter or drop.
_STRICT_PRESERVE_SPAN_RE = re.compile(
    r"`[^`\n]+`"
    r"|https?://[^\s，,、。！；;？）)\]`]+"
    r"|(?<![A-Za-z0-9])(?:~/|/|\./|\.\./)[^\s，,、。！？!?；;）)\]`]+"
)


def _protect_literal_spans(text: str) -> tuple[str, list[str]]:
    saved: list[str] = []

    def _repl(match: re.Match[str]) -> str:
        idx = len(saved)
        saved.append(match.group(0))
        return f"\uE000LIT{idx}\uE001"

    return _LITERAL_SPAN_RE.sub(_repl, text), saved


def _restore_literal_spans(text: str, saved: list[str]) -> str:
    if not saved:
        return text
    out = text
    for idx, original in enumerate(saved):
        out = out.replace(f"\uE000LIT{idx}\uE001", original)
    return out


def apply_terminology(text: str, glossary: dict[str, Any] | None = None) -> str:
    """Applies built-in + user glossary terminology corrections safely without mutating literal spans."""
    if not text:
        return ""
    out, saved_literals = _protect_literal_spans(text)

    for pattern, repl in _PHONETIC_COMPILED:
        out = pattern.sub(repl, out)

    for pattern, repl in _ASCII_BOUNDARY_COMPILED:
        out = pattern.sub(repl, out)

    gloss = glossary if glossary is not None else load_user_glossary()
    user_repls = gloss.get("replacements") or {}
    if user_repls:
        for src, dst in sorted(user_repls.items(), key=lambda kv: len(kv[0]), reverse=True):
            if src.isascii():
                pat = re.compile(
                    r"(?<![A-Za-z0-9_./:-])" + re.escape(src) + r"(?![A-Za-z0-9_./:-])",
                    re.IGNORECASE,
                )
            else:
                pat = re.compile(re.escape(src), re.IGNORECASE)
            out = pat.sub(lambda _m, d=dst: d, out)

    return _restore_literal_spans(out, saved_literals)


def remove_spoken_fillers(text: str) -> str:
    """Removes Chinese spoken hesitation fillers and stutter repetitions without altering real semantics."""
    if not text:
        return ""
    original = text.strip()
    if len(original) <= 4:
        return original

    out = original

    # Collapse explicit spoken stutters ("这个这个" -> "这个", "我我" -> "我")
    out = _STUTTER_RE.sub(r"\1", out)

    # Strip repeated leading hesitation fillers ("嗯，那个，就是说，帮我..." -> "帮我...")
    for _ in range(5):
        next_out = _LEADING_FILLER_RE.sub("", out).strip()
        if next_out == out:
            break
        out = next_out

    # Strip filler clauses surrounded by punctuation ("，嗯，" / "，对吧，" -> "，")
    for _ in range(4):
        next_out = _CLAUSE_FILLER_RE.sub(r"\1", out)
        if next_out == out:
            break
        out = next_out

    # Strip mid-sentence filler phrases immediately followed by a pause comma
    out = _MID_FILLER_PHRASE_RE.sub("", out)

    # Strip isolated hesitation sounds ("呃", "嗯") directly at clause starts
    out = _INLINE_HESITATION_RE.sub("", out)

    # Strip trailing conversational filler tags unless sentence is a question
    if not out.endswith(("?", "？")):
        out = _TRAILING_TAG_RE.sub("", out)

    for pat, repl in _PUNCT_CLEAN_RULES:
        out = pat.sub(repl, out)

    out = out.strip()
    # Never erase an entire utterance down to empty or bare punctuation.
    if not out or not re.search(r"[\u4e00-\u9fffA-Za-z0-9]", out):
        return original
    return out


def clean_dictation_text(text: str, glossary: dict[str, Any] | None = None) -> str:
    """Full deterministic post-processing with literal spans protected through every pass."""
    if not text:
        return ""
    protected, saved_literals = _protect_literal_spans(text)
    cleaned = remove_spoken_fillers(protected)
    cleaned = apply_terminology(cleaned, glossary=glossary)
    for pat, repl in _PUNCT_CLEAN_RULES:
        cleaned = pat.sub(repl, cleaned)
    restored = _restore_literal_spans(cleaned, saved_literals).strip()
    return restored or text.strip()


def validate_polished_text(raw: str, polished: str) -> str | None:
    """Validates LLM-polished dictation against hallucination, assistant-reply leakage, literal drift, and extreme distortion."""
    if not polished:
        return None
    candidate = polished.strip()
    # Unwrap accidental single pair of quotes or markdown code fence
    if candidate.startswith("```") and candidate.endswith("```"):
        lines = candidate.splitlines()
        if len(lines) >= 3:
            candidate = "\n".join(lines[1:-1]).strip()
    if len(candidate) >= 2 and (
        (candidate[0] == '"' and candidate[-1] == '"')
        or (candidate[0] == "“" and candidate[-1] == "”")
    ):
        if not (raw.strip().startswith(('"', "“")) and raw.strip().endswith(('"', "”"))):
            candidate = candidate[1:-1].strip()

    if not candidate or not re.search(r"[\u4e00-\u9fffA-Za-z0-9]", candidate):
        return None

    for prefix in _ASSISTANT_REFUSAL_PREFIXES:
        if candidate.startswith(prefix) and not raw.strip().startswith(prefix):
            return None

    # Every backticked span, URL, and file path present in the raw text must survive unchanged.
    for span in _STRICT_PRESERVE_SPAN_RE.findall(raw):
        if span not in candidate:
            return None

    raw_len = len(raw.strip())
    cand_len = len(candidate)
    # Guard against runaway expansion (answering the prompt instead of cleaning it)
    if cand_len > max(int(raw_len * 1.65) + 24, 90):
        return None
    # Guard against severe unintended truncation on long passages
    if raw_len >= 50 and cand_len < int(raw_len * 0.25):
        return None

    return candidate
