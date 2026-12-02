#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BIN="${HOME}/Applications/VibeRemote.app/Contents/MacOS/VibeRemoteApp"
LABEL="${VIBE_REMOTE_LABEL:-com.viberemote.app}"
LAUNCH_DIR="${HOME}/Library/LaunchAgents"
PLIST_PATH="${LAUNCH_DIR}/${LABEL}.plist"
LOG_DIR="${HOME}/Library/Logs/VibeRemote"
LOG_PATH="${LOG_DIR}/vibe-remote.log"
HOOK_BIN="${ROOT_DIR}/integrations/claude-hook.py"
GUI_DOMAIN="gui/$(id -u)"

if [[ ! -x "${APP_BIN}" ]]; then
  echo "Missing ${APP_BIN}; run ./scripts/package-app.sh first." >&2
  exit 1
fi
if [[ -L "${PLIST_PATH}" ]]; then
  echo "Refusing to overwrite symlinked LaunchAgent plist: ${PLIST_PATH}" >&2
  exit 1
fi

mkdir -p "${LAUNCH_DIR}" "${LOG_DIR}"
TMP_PLIST="$(mktemp "${LAUNCH_DIR}/.${LABEL}.plist.XXXXXX")"
chmod 644 "${TMP_PLIST}"
trap 'rm -f "${TMP_PLIST}"' EXIT

/usr/bin/python3 - "${TMP_PLIST}" "${LABEL}" "${APP_BIN}" "${LOG_PATH}" <<'PY'
import plistlib
import sys
from pathlib import Path

tmp_path = Path(sys.argv[1])
label = sys.argv[2]
app_bin = sys.argv[3]
log_path = sys.argv[4]
payload = {
    "Label": label,
    "ProgramArguments": [app_bin, "--background"],
    "RunAtLoad": True,
    "KeepAlive": True,
    "ThrottleInterval": 3,
    "LimitLoadToSessionType": "Aqua",
    "ProcessType": "Interactive",
    "StandardOutPath": log_path,
    "StandardErrorPath": log_path,
}
with tmp_path.open("wb") as handle:
    plistlib.dump(payload, handle)
PY

plutil -lint "${TMP_PLIST}" >/dev/null
mv -f "${TMP_PLIST}" "${PLIST_PATH}"
trap - EXIT

if launchctl print "${GUI_DOMAIN}/${LABEL}" >/dev/null 2>&1; then
  launchctl bootout "${GUI_DOMAIN}/${LABEL}"
fi

find_app_pids() {
  /usr/bin/python3 - "${APP_BIN}" <<'PY'
import os
import subprocess
import sys

target = sys.argv[1]
skip = {os.getpid(), os.getppid()}
out = subprocess.check_output(["/bin/ps", "-axo", "pid=,command="], text=True)
for line in out.splitlines():
    parts = line.strip().split(None, 1)
    if len(parts) != 2:
        continue
    pid = int(parts[0])
    cmd = parts[1]
    if pid not in skip and (cmd == target or cmd.startswith(target + " ")):
        print(pid)
PY
}

# Stop any manually launched instance matching the exact literal executable path
EXISTING_PIDS="$(find_app_pids || true)"
if [[ -n "${EXISTING_PIDS}" ]]; then
  kill ${EXISTING_PIDS} >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    if [[ -z "$(find_app_pids || true)" ]]; then
      break
    fi
    sleep 0.1
  done
fi

launchctl bootstrap "${GUI_DOMAIN}" "${PLIST_PATH}"
launchctl kickstart -k "${GUI_DOMAIN}/${LABEL}"

LAUNCHD_PID=""
for _ in $(seq 1 50); do
  PRINT_OUT="$(launchctl print "${GUI_DOMAIN}/${LABEL}" 2>/dev/null || true)"
  LAUNCHD_PID="$(printf '%s\n' "${PRINT_OUT}" | awk '/pid =/{print $3; exit}')"
  if [[ -n "${LAUNCHD_PID}" && "${LAUNCHD_PID}" =~ ^[0-9]+$ ]]; then
    if STATUS_JSON="$(/usr/bin/python3 "${HOOK_BIN}" --status 2>/dev/null)"; then
      MATCHED_OK="$(/usr/bin/python3 -c 'import json, sys; d=json.loads(sys.argv[1]); print("1" if d.get("ok") and str(d.get("pid")) == sys.argv[2] else "0")' "${STATUS_JSON}" "${LAUNCHD_PID}" 2>/dev/null || echo 0)"
      if [[ "${MATCHED_OK}" == "1" ]]; then
        printf '%s\n' "${STATUS_JSON}"
        exit 0
      fi
    fi
  fi
  sleep 0.1
done

echo "LaunchAgent loaded, but verified launchd PID (${LAUNCHD_PID:-unknown}) IPC status check timed out." >&2
exit 1
