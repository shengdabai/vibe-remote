#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BIN="${HOME}/Applications/VibeRemote.app/Contents/MacOS/VibeRemoteApp"
LABEL="${VIBE_REMOTE_LABEL:-com.viberemote.app}"
PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
GUI_DOMAIN="gui/$(id -u)"

if [[ "${1:-}" == "--with-hooks" ]]; then
  /usr/bin/python3 "${ROOT_DIR}/scripts/install-ai-hooks.py" --uninstall
fi

if launchctl print "${GUI_DOMAIN}/${LABEL}" >/dev/null 2>&1; then
  launchctl bootout "${GUI_DOMAIN}/${LABEL}"
fi

if launchctl print "${GUI_DOMAIN}/${LABEL}" >/dev/null 2>&1; then
  echo "LaunchAgent ${LABEL} is still registered after bootout." >&2
  exit 1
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

rm -f "${PLIST_PATH}"
EXISTING_PIDS="$(find_app_pids || true)"
if [[ -n "${EXISTING_PIDS}" ]]; then
  kill ${EXISTING_PIDS} >/dev/null 2>&1 || true
  for _ in $(seq 1 15); do
    if [[ -z "$(find_app_pids || true)" ]]; then
      break
    fi
    sleep 0.2
  done
  REMAINING_PIDS="$(find_app_pids || true)"
  if [[ -n "${REMAINING_PIDS}" ]]; then
    kill -9 ${REMAINING_PIDS} >/dev/null 2>&1 || true
    sleep 0.2
  fi
  if [[ -n "$(find_app_pids || true)" ]]; then
    echo "VibeRemoteApp process did not terminate cleanly after uninstall." >&2
    exit 1
  fi
fi
echo "Removed ${LABEL} LaunchAgent."
