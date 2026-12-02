#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROBE_BIN="${ROOT_DIR}/dist/vibe-remote-probe"
PYTHON_BIN="${VIBE_REMOTE_ASR_PYTHON:-${HOME}/.local/share/vibe-remote-asr/venv/bin/python}"
RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vibe-remote-phase2.XXXXXX")"
chmod 700 "${RUN_DIR}"
WAV_PATH="${RUN_DIR}/v.wav"
QUAL_PATH="${RUN_DIR}/q.json"
echo "Artifacts dir: ${RUN_DIR}"

echo "=== [1/3] G9N9N 实机按键 + 语音能力验收 ==="
if ! "${PROBE_BIN}" qualify --no-output --source iohid --button-trials 3 --voice-seconds 5 --save-wav "${WAV_PATH}" --json "${QUAL_PATH}"; then
  echo ""
  echo "=== 验收未通过：请查看上方报告中的 Failures 字段 ===" >&2
  exit 2
fi

echo ""
echo "=== [2/3] 本地 MLX Qwen3-ASR 实测转写 ==="
"${PYTHON_BIN}" "${ROOT_DIR}/worker/asr_worker.py" --wav "${WAV_PATH}"

echo ""
echo "=== [3/3] Phase 2 门禁校验与写入 ==="
"${ROOT_DIR}/scripts/acceptance.sh" --app "${HOME}/Applications/VibeRemote.app" --qualification "${QUAL_PATH}"
