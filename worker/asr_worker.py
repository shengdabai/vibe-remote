#!/usr/bin/env python3
"""Persistent offline MLX Qwen3-ASR worker for VibeRemote (stdin/stdout JSONL + benchmark mode)."""
import argparse
import base64
import contextlib
import gc
import json
import os
from pathlib import Path
import sys
import threading
import time
import unicodedata
import wave

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"

DEFAULT_MODEL_DIR = Path(
    os.environ.get("VIBE_REMOTE_ASR_MODEL_DIR", str(Path.home() / ".local/share/vibe-remote-asr/qwen-0.6b"))
).expanduser()
RATE = 16000
CHUNK_DURATION_SECONDS = 35.0
PER_CHUNK_MAX_TOKENS = 1024
REPETITION_PENALTY = 1.08

_WORKER_DIR = str(Path(__file__).resolve().parent)
if _WORKER_DIR not in sys.path:
    sys.path.insert(0, _WORKER_DIR)

from text_postprocess import (  # noqa: E402
    DEFAULT_HOTWORDS,
    clean_dictation_text,
    merge_hotwords_with_glossary,
)


def is_model_available(model_dir: Path) -> bool:
    return (model_dir / "model.safetensors").is_file() and (model_dir / "config.json").is_file()


def prepare_pcm(pcm: bytes, sample_rate: int = RATE):
    import numpy as np
    from scipy.signal import butter, resample_poly, sosfilt
    import webrtcvad

    sr = int(sample_rate) if sample_rate else RATE
    if sr not in (8000, 16000):
        raise ValueError(f"Unsupported sample rate: {sr}")
    if not pcm or len(pcm) < sr * 2 * 0.18 or len(pcm) % 2 != 0:
        return None, 0.0

    raw = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
    if sr == 8000:
        raw = resample_poly(raw, 2, 1).astype(np.float32)
    clipping = float(np.mean(np.abs(raw) >= 0.99))
    sos = butter(2, 75, fs=RATE, btype="highpass", output="sos")
    audio = sosfilt(sos, raw).astype(np.float32)
    peak = float(np.max(np.abs(audio)))
    if peak < 0.0015:
        return None, clipping

    pcm_for_vad = (np.clip(audio, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
    vad = webrtcvad.Vad(2)
    frame = RATE * 20 // 1000
    voiced = [
        start
        for start in range(0, len(audio) - frame + 1, frame)
        if vad.is_speech(pcm_for_vad[start * 2 : (start + frame) * 2], RATE)
    ]
    if len(voiced) < 5:
        return None, clipping

    margin = RATE * 4 // 10
    start = max(0, voiced[0] - margin)
    end = min(len(audio), voiced[-1] + frame + margin)
    level = float(np.quantile(np.abs(audio[voiced[0] : voiced[-1] + frame]), 0.98))
    gain = min(5.6, max(1.0, 0.32 / max(level, 0.001)))
    return np.clip(audio[start:end] * gain, -0.96, 0.96), clipping


def normalize_text(text: str) -> str:
    from opencc import OpenCC

    text = " ".join(text.split())
    clean = "".join(ch for ch in text if unicodedata.category(ch) not in {"Cc", "Cf"})
    return OpenCC("t2s").convert(clean).strip()


def read_wav_pcm16(path: Path) -> tuple[bytes, int]:
    with wave.open(str(path), "rb") as wf:
        sr = wf.getframerate()
        if sr not in (8000, 16000) or wf.getnchannels() != 1 or wf.getsampwidth() != 2:
            raise ValueError(f"Expected 8/16 kHz mono PCM16, got {sr}Hz {wf.getnchannels()}ch")
        frames = wf.getnframes()
        return wf.readframes(frames), sr


class ModelManager:
    def __init__(self, model_dir: Path, idle_unload_seconds: float):
        self.model_dir = model_dir
        self.idle_unload_seconds = idle_unload_seconds
        self._lock = threading.Lock()
        self._model = None
        self._last_used = 0.0
        self._stop_event = threading.Event()
        self._watchdog = None

    def start_watchdog(self):
        if self.idle_unload_seconds <= 0:
            return
        self._watchdog = threading.Thread(target=self._watch_loop, daemon=True)
        self._watchdog.start()

    def stop_watchdog(self):
        self._stop_event.set()
        if self._watchdog is not None:
            self._watchdog.join(timeout=1.0)

    def _watch_loop(self):
        while not self._stop_event.wait(timeout=5.0):
            with self._lock:
                if self._model is not None and (time.monotonic() - self._last_used) >= self.idle_unload_seconds:
                    self._unload_locked()

    def is_loaded(self) -> bool:
        with self._lock:
            return self._model is not None

    def ensure_loaded(self):
        with self._lock:
            if not is_model_available(self.model_dir):
                raise FileNotFoundError("model-not-found")
            if self._model is None:
                from mlx_audio.stt.utils import load_model

                with contextlib.redirect_stdout(sys.stderr):
                    self._model = load_model(self.model_dir, strict=True)
            self._last_used = time.monotonic()
            return self._model

    def unload(self):
        with self._lock:
            self._unload_locked()

    def _unload_locked(self):
        if self._model is not None:
            self._model = None
            gc.collect()
            try:
                import mlx.core as mx

                mx.clear_cache()
            except Exception:
                pass

    def transcribe_pcm(
        self,
        pcm: bytes,
        hotwords=None,
        sample_rate: int = RATE,
        postprocess: bool = True,
    ):
        t0 = time.monotonic()
        with contextlib.redirect_stdout(sys.stderr):
            audio, clipping = prepare_pcm(pcm, sample_rate=sample_rate)
            if audio is None:
                return None, "no-speech", (time.monotonic() - t0) * 1000.0, clipping

            model = self.ensure_loaded()
            chunk_secs = min(CHUNK_DURATION_SECONDS, max(1.0, len(audio) / RATE))
            token_limit = min(PER_CHUNK_MAX_TOKENS, max(64, int(chunk_secs * 14) + 32))
            if hotwords is None:
                hw = merge_hotwords_with_glossary(DEFAULT_HOTWORDS)
            elif len(hotwords) == 0:
                hw = []
            else:
                hw = merge_hotwords_with_glossary(hotwords)
            options = dict(
                max_tokens=token_limit,
                temperature=0.0,
                chunk_duration=CHUNK_DURATION_SECONDS,
                repetition_penalty=REPETITION_PENALTY,
                hotwords=hw,
            )
            result = model.generate(audio, **options)
            if len(audio) < RATE and result.language and not {"Chinese", "English", "Cantonese"}.intersection(result.language):
                result = model.generate(audio, language="Chinese", **options)
            text = normalize_text(result.text)
            if postprocess and text:
                text = clean_dictation_text(text)
            with self._lock:
                self._last_used = time.monotonic()
        latency_ms = (time.monotonic() - t0) * 1000.0
        if not text:
            return None, "no-speech", latency_ms, clipping
        return text, None, latency_ms, clipping


def make_response(req_id, ok: bool, **fields):
    payload = {"v": 1, "id": req_id, "ok": ok}
    payload.update(fields)
    return payload


def handle_request(req: dict, manager: ModelManager) -> dict:
    req_id = req.get("id")
    cmd = req.get("cmd")
    if cmd == "ping":
        avail = is_model_available(manager.model_dir)
        return make_response(
            req_id,
            avail,
            error=None if avail else "model-not-found",
            message="ready" if avail else "Voice unavailable — ASR model not found",
            model_loaded=manager.is_loaded(),
        )
    if cmd == "warmup":
        try:
            t0 = time.monotonic()
            manager.ensure_loaded()
            return make_response(
                req_id,
                True,
                latency_ms=round((time.monotonic() - t0) * 1000.0, 2),
                model_loaded=True,
            )
        except FileNotFoundError:
            return make_response(req_id, False, error="model-not-found", message="Voice unavailable — ASR model not found", model_loaded=False)
    if cmd == "unload":
        manager.unload()
        return make_response(req_id, True, model_loaded=False)
    if cmd in ("transcribe_pcm", "transcribe_wav"):
        try:
            if cmd == "transcribe_pcm":
                b64 = req.get("pcm_base64") or ""
                pcm = base64.b64decode(b64)
                sr = int(req.get("sample_rate") or RATE)
            else:
                wav_path = Path(req["wav_path"])
                pcm, sr = read_wav_pcm16(wav_path)
            hotwords = req.get("hotwords", None)
            postprocess = bool(req.get("postprocess", True))
            text, err, latency_ms, _ = manager.transcribe_pcm(
                pcm,
                hotwords=hotwords,
                sample_rate=sr,
                postprocess=postprocess,
            )
            if err:
                return make_response(req_id, False, error=err, latency_ms=round(latency_ms, 2), model_loaded=manager.is_loaded())
            return make_response(req_id, True, text=text, latency_ms=round(latency_ms, 2), model_loaded=manager.is_loaded())
        except FileNotFoundError:
            return make_response(req_id, False, error="model-not-found", message="Voice unavailable — ASR model not found", model_loaded=False)
        except Exception as exc:
            return make_response(req_id, False, error="engine", message=str(exc), model_loaded=manager.is_loaded())
    if cmd == "shutdown":
        manager.unload()
        return make_response(req_id, True, model_loaded=False)
    return make_response(req_id, False, error="unknown-cmd", message=f"Unknown command: {cmd}")


def run_server(model_dir: Path, idle_unload_seconds: float):
    manager = ModelManager(model_dir=model_dir, idle_unload_seconds=idle_unload_seconds)
    manager.start_watchdog()
    try:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except json.JSONDecodeError as exc:
                resp = make_response(None, False, error="bad-json", message=str(exc))
                print(json.dumps(resp, ensure_ascii=False), flush=True)
                continue
            resp = handle_request(req, manager)
            print(json.dumps(resp, ensure_ascii=False), flush=True)
            if req.get("cmd") == "shutdown":
                break
    finally:
        manager.stop_watchdog()
        manager.unload()


def run_benchmark(model_dir: Path, manifest_path: Path, assert_mode: bool) -> int:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manager = ModelManager(model_dir=model_dir, idle_unload_seconds=0)
    results = []
    failures = []

    # Missing-model graceful check first (without touching real model)
    missing_mgr = ModelManager(model_dir=Path("/nonexistent-vibe-remote-model-dir"), idle_unload_seconds=0)
    missing_resp = handle_request({"v": 1, "id": "missing-check", "cmd": "ping"}, missing_mgr)
    if missing_resp.get("error") != "model-not-found":
        failures.append(f"missing-model check expected model-not-found, got {missing_resp}")

    # Cold warmup
    warm = handle_request({"v": 1, "id": "cold-warmup", "cmd": "warmup"}, manager)
    cold_load_ms = warm.get("latency_ms", 0.0)
    if not warm.get("ok"):
        failures.append(f"warmup failed: {warm}")

    warm_latencies = []
    for idx, item in enumerate(manifest.get("cases", [])):
        wav_path = Path(item["wav_path"])
        if not wav_path.is_absolute():
            wav_path = (manifest_path.parent / wav_path).resolve()
        if not wav_path.exists():
            # Allow generated silence fixture on demand
            if item.get("generate_silence_seconds"):
                wav_path.parent.mkdir(parents=True, exist_ok=True)
                n_frames = int(RATE * float(item["generate_silence_seconds"]))
                with wave.open(str(wav_path), "wb") as wf:
                    wf.setnchannels(1)
                    wf.setsampwidth(2)
                    wf.setframerate(RATE)
                    wf.writeframes(b"\x00\x00" * n_frames)
            else:
                failures.append(f"missing wav: {wav_path}")
                continue

        hw_resp = handle_request(
            {
                "v": 1,
                "id": f"bench-hw-{idx}",
                "cmd": "transcribe_wav",
                "wav_path": str(wav_path),
                "hotwords": list(DEFAULT_HOTWORDS),
            },
            manager,
        )
        no_hw_resp = handle_request(
            {
                "v": 1,
                "id": f"bench-nohw-{idx}",
                "cmd": "transcribe_wav",
                "wav_path": str(wav_path),
                "hotwords": [],
            },
            manager,
        )

        expect = item.get("expect", "speech")
        if expect == "no-speech":
            if hw_resp.get("ok") or hw_resp.get("error") != "no-speech":
                failures.append(f"{item['name']}: expected no-speech, got {hw_resp}")
        else:
            if not hw_resp.get("ok") or not hw_resp.get("text"):
                failures.append(f"{item['name']}: expected speech, got {hw_resp}")
            else:
                warm_latencies.append(float(hw_resp.get("latency_ms", 0.0)))
                for substr in item.get("must_contain_any", []):
                    pass
                must_any = item.get("must_contain_any")
                if must_any and not any(s in hw_resp["text"] for s in must_any):
                    failures.append(
                        f"{item['name']}: text '{hw_resp['text']}' missing any of {must_any}"
                    )

        results.append(
            {
                "name": item["name"],
                "expect": expect,
                "with_hotwords": hw_resp,
                "without_hotwords": no_hw_resp,
            }
        )

    # Verify unload & reload recovery
    unload_resp = handle_request({"v": 1, "id": "unload", "cmd": "unload"}, manager)
    if unload_resp.get("model_loaded") is not False:
        failures.append("unload did not set model_loaded=False")

    report = {
        "model_dir": str(model_dir),
        "cold_load_ms": cold_load_ms,
        "warm_speech_latencies_ms": warm_latencies,
        "warm_max_ms": max(warm_latencies) if warm_latencies else None,
        "missing_model_check": missing_resp,
        "unload_check": unload_resp,
        "results": results,
        "failures": failures,
    }
    print(json.dumps(report, ensure_ascii=False, indent=2))
    if assert_mode and failures:
        return 1
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, default=DEFAULT_MODEL_DIR)
    parser.add_argument("--idle-unload-seconds", type=float, default=300.0)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--serve", action="store_true")
    mode.add_argument("--bench", type=Path)
    mode.add_argument("--wav", type=Path)
    parser.add_argument("--assert", dest="assert_mode", action="store_true")
    args = parser.parse_args()

    if args.serve:
        run_server(args.model, args.idle_unload_seconds)
    elif args.wav:
        manager = ModelManager(model_dir=args.model, idle_unload_seconds=0)
        resp = handle_request(
            {
                "v": 1,
                "id": "cli-wav",
                "cmd": "transcribe_wav",
                "wav_path": str(args.wav),
                "hotwords": [],
            },
            manager,
        )
        print(json.dumps(resp, ensure_ascii=False, indent=2))
        sys.exit(0 if resp.get("ok") else 1)
    else:
        sys.exit(run_benchmark(args.model, args.bench, args.assert_mode))


if __name__ == "__main__":
    main()
