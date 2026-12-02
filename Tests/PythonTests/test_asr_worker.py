import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
_DEFAULT_PY = Path.home() / ".local/share/vibe-remote-asr/venv/bin/python"
_ENV_PY = os.environ.get("VIBE_REMOTE_ASR_PYTHON", "").strip()
if _ENV_PY:
    PYTHON_BIN = Path(_ENV_PY).expanduser()
elif _DEFAULT_PY.is_file():
    PYTHON_BIN = _DEFAULT_PY
else:
    PYTHON_BIN = Path(sys.executable)

WORKER_SCRIPT = ROOT / "worker" / "asr_worker.py"
MODEL_DIR = Path(
    os.environ.get("VIBE_REMOTE_ASR_MODEL_DIR", str(Path.home() / ".local/share/vibe-remote-asr/qwen-0.6b"))
).expanduser()


class ASRWorkerIntegrationTests(unittest.TestCase):
    @unittest.skipUnless(
        (MODEL_DIR / "model.safetensors").is_file() and (MODEL_DIR / "config.json").is_file(),
        "Local Qwen3-ASR model directory is not installed",
    )
    def test_persistent_serve_ping_transcribe_8khz_and_16khz_unload(self):
        proc = subprocess.Popen(
            [str(PYTHON_BIN), str(WORKER_SCRIPT), "--model", str(MODEL_DIR), "--serve", "--idle-unload-seconds", "300"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            def rpc(obj):
                proc.stdin.write(json.dumps(obj) + "\n")
                proc.stdin.flush()
                line = proc.stdout.readline()
                return json.loads(line)

            ping = rpc({"v": 1, "id": "p1", "cmd": "ping"})
            self.assertTrue(ping["ok"])
            self.assertFalse(ping["model_loaded"])

            bench_wav = os.environ.get("VIBE_REMOTE_BENCH_WAV", "").strip()
            if bench_wav:
                wav = Path(bench_wav).expanduser()
                if wav.exists():
                    r1 = rpc({"v": 1, "id": "t1", "cmd": "transcribe_wav", "wav_path": str(wav)})
                    self.assertTrue(r1["ok"], f"transcribe failed: {r1}")
                    self.assertTrue(r1["text"])
                    self.assertTrue(r1["model_loaded"])

                    r2 = rpc({"v": 1, "id": "t2", "cmd": "transcribe_wav", "wav_path": str(wav)})
                    self.assertTrue(r2["ok"])
                    self.assertLess(r2["latency_ms"], r1["latency_ms"] + 500.0)

            # Verify 8 kHz PCM path resamples cleanly without raising sample-rate error
            silence_8k = b"\x00\x00" * 4000
            r8k = rpc({
                "v": 1,
                "id": "t8k",
                "cmd": "transcribe_pcm",
                "sample_rate": 8000,
                "pcm_base64": base64.b64encode(silence_8k).decode("ascii"),
            })
            self.assertFalse(r8k["ok"])
            self.assertEqual(r8k["error"], "no-speech")

            unl = rpc({"v": 1, "id": "u1", "cmd": "unload"})
            self.assertTrue(unl["ok"])
            self.assertFalse(unl["model_loaded"])

            shut = rpc({"v": 1, "id": "s1", "cmd": "shutdown"})
            self.assertTrue(shut["ok"])
        finally:
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                if stream:
                    stream.close()
            proc.terminate()
            proc.wait(timeout=5)

    def test_missing_model_returns_clean_error(self):
        proc = subprocess.Popen(
            [str(sys.executable), str(WORKER_SCRIPT), "--model", "/tmp/nonexistent-vibe-remote-model/qwen-0.6b", "--serve"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            proc.stdin.write(json.dumps({"v": 1, "id": "m1", "cmd": "ping"}) + "\n")
            proc.stdin.flush()
            resp = json.loads(proc.stdout.readline())
            self.assertFalse(resp["ok"])
            self.assertEqual(resp["error"], "model-not-found")
            proc.stdin.write(json.dumps({"v": 1, "id": "m2", "cmd": "shutdown"}) + "\n")
            proc.stdin.flush()
        finally:
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                if stream:
                    stream.close()
            proc.terminate()
            proc.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
