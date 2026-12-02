#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON_BIN="${VIBE_REMOTE_ASR_PYTHON:-${HOME}/.local/share/vibe-remote-asr/venv/bin/python}"
MODE="phase1"
APP_PATH="${HOME}/Applications/VibeRemote.app"
PROBE_PATH="${ROOT_DIR}/dist/vibe-remote-probe"
QUAL_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --phase1)
      MODE="phase1"
      shift
      ;;
    --app)
      MODE="phase2"
      APP_PATH="$2"
      shift 2
      ;;
    --qualification)
      QUAL_PATH="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "${MODE}" == "phase1" ]]; then
  echo "=== [1/5] Swift Unit Tests ==="
  swift test --package-path "${ROOT_DIR}" --scratch-path /tmp/vibe-remote-build

  echo "=== [2/5] Local MLX Qwen3-ASR Real WAV Benchmark ==="
  "${PYTHON_BIN}" "${ROOT_DIR}/worker/asr_worker.py" \
    --bench "${ROOT_DIR}/Tests/Fixtures/asr/manifest.json" \
    --assert

  echo "=== [3/5] Python Worker & Claude Hook Integration Tests ==="
  PY_OUT="$("${PYTHON_BIN}" -m unittest discover -s "${ROOT_DIR}/Tests/PythonTests" -p "test_*.py" -v 2>&1)"
  echo "${PY_OUT}"
  echo "${PY_OUT}" | grep -Eq "Ran [6-9]|[1-9][0-9]+ tests"

  echo "=== [4/5] Package & Strict Codesign Verify ==="
  "${ROOT_DIR}/scripts/package-app.sh" --configuration release
  codesign --verify --deep --strict "${APP_PATH}"
  codesign --verify --strict "${PROBE_PATH}"

  echo "=== [5/5] Headless App Smoke Test ==="
  "${APP_PATH}/Contents/MacOS/VibeRemoteApp" --smoke-test
  echo "PHASE 1 ACCEPTANCE: PASS"
else
  echo "=== Phase 2 Post-Pairing Qualification Verification ==="
  if [[ -z "${QUAL_PATH}" || ! -f "${QUAL_PATH}" ]]; then
    echo "Missing --qualification <json> file. Run vibe-remote-probe qualify first." >&2
    exit 1
  fi
  codesign --verify --deep --strict "${APP_PATH}"
  "${PROBE_PATH}" validate "${QUAL_PATH}"
  mkdir -p "${HOME}/.cache/vibe-remote"
  cp "${QUAL_PATH}" "${HOME}/.cache/vibe-remote/qualification.json"
  echo "Saved validated qualification to ${HOME}/.cache/vibe-remote/qualification.json"
  echo "Verify your default microphone and audio output remain unaffected, then launch ${APP_PATH}."
fi
