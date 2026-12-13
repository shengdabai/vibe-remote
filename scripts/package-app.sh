#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT_HASH="$(printf '%s' "${ROOT_DIR}" | /usr/bin/shasum -a 256 | cut -c1-12)"
SCRATCH_PATH="/tmp/vibe-remote-build-${ROOT_HASH}"
STAGE_DIR="$(mktemp -d /tmp/vibe-remote-stage.XXXXXX)"
DIST_DIR="${ROOT_DIR}/dist"
APP_DEST="${HOME}/Applications/VibeRemote.app"
BUNDLE_ID="${VIBE_REMOTE_BUNDLE_ID:-com.viberemote.app}"
CONFIG="release"
STAGE_ONLY=0
trap 'if [[ "${STAGE_ONLY}" != "1" ]]; then rm -rf "${STAGE_DIR}"; fi' EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --configuration)
      CONFIG="$2"
      shift 2
      ;;
    --stage-only)
      STAGE_ONLY=1
      shift
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

echo "[package] Building Swift targets (config=${CONFIG}, scratch=${SCRATCH_PATH})..."
swift build --package-path "${ROOT_DIR}" --scratch-path "${SCRATCH_PATH}" -c "${CONFIG}"

BIN_DIR="$(swift build --package-path "${ROOT_DIR}" --scratch-path "${SCRATCH_PATH}" -c "${CONFIG}" --show-bin-path)"

# Stage and sign outside iCloud Desktop so FileProvider does not inject com.apple.FinderInfo detritus
mkdir -p "${STAGE_DIR}/VibeRemote.app/Contents/MacOS" \
  "${STAGE_DIR}/VibeRemote.app/Contents/Resources/worker" \
  "${STAGE_DIR}/VibeRemote.app/Contents/Resources/integrations" \
  "${STAGE_DIR}/VibeRemote.app/Contents/Resources/Profiles"

cp "${BIN_DIR}/VibeRemoteApp" "${STAGE_DIR}/VibeRemote.app/Contents/MacOS/VibeRemoteApp"
cp "${BIN_DIR}/vibe-remote-probe" "${STAGE_DIR}/vibe-remote-probe"
cp "${ROOT_DIR}/worker/asr_worker.py" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/worker/asr_worker.py"
cp "${ROOT_DIR}/worker/text_postprocess.py" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/worker/text_postprocess.py"
cp "${ROOT_DIR}/worker/codex_voice.py" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/worker/codex_voice.py"
cp "${ROOT_DIR}/worker/ir_protocols.py" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/worker/ir_protocols.py"
cp "${ROOT_DIR}/worker/device_fleet.py" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/worker/device_fleet.py"
cp "${ROOT_DIR}/worker/home_devices.py" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/worker/home_devices.py"
cp "${ROOT_DIR}/integrations/claude-hook.py" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/integrations/claude-hook.py"
cp "${ROOT_DIR}/Resources/VibeRemote-G9N9N-BluetoothLogging.mobileconfig" "${STAGE_DIR}/VibeRemote.app/Contents/Resources/Profiles/VibeRemote-G9N9N-BluetoothLogging.mobileconfig"

cat > "${STAGE_DIR}/VibeRemote.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleExecutable</key>
	<string>VibeRemoteApp</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>VibeRemote</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.2.0</string>
	<key>CFBundleVersion</key>
	<string>2</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSBluetoothAlwaysUsageDescription</key>
	<string>VibeRemote 需要蓝牙权限以直连 Google TV G9N9N 遥控器并接收 ATVV 语音流。</string>
</dict>
</plist>
PLIST

xattr -cr "${STAGE_DIR}/VibeRemote.app" "${STAGE_DIR}/vibe-remote-probe"

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  if [[ "${CODESIGN_IDENTITY}" == "-" && "${ALLOW_ADHOC_SIGN:-0}" != "1" ]]; then
    echo "Refusing ad-hoc CODESIGN_IDENTITY=- without ALLOW_ADHOC_SIGN=1." >&2
    exit 1
  fi
  IDENTITY="${CODESIGN_IDENTITY}"
elif [[ "${ALLOW_ADHOC_SIGN:-0}" == "1" ]]; then
  IDENTITY="-"
else
  PINNED_SHA1=""
  if [[ -d "${APP_DEST}" ]]; then
    if ! SIGN_INFO="$(codesign -dv "${APP_DEST}" 2>&1)"; then
      echo "Failed to inspect existing installed signature at ${APP_DEST}; aborting instead of replacing blindly." >&2
      exit 1
    fi
    if ! printf '%s\n' "${SIGN_INFO}" | grep -q '^Signature=adhoc$'; then
      CERT_TMP="$(mktemp -d)"
      chmod 700 "${CERT_TMP}"
      if ! codesign -d --extract-certificates="${CERT_TMP}/cert" "${APP_DEST}" >/dev/null 2>&1 || [[ ! -f "${CERT_TMP}/cert0" ]]; then
        rm -rf "${CERT_TMP}"
        echo "Failed to extract installed leaf certificate from ${APP_DEST}; aborting." >&2
        exit 1
      fi
      PINNED_SHA1="$(/usr/bin/openssl x509 -inform DER -in "${CERT_TMP}/cert0" -noout -fingerprint -sha1 2>/dev/null \
        | /usr/bin/sed -E 's/.*=//; s/://g' | tr '[:lower:]' '[:upper:]' || true)"
      rm -rf "${CERT_TMP}"
      if [[ ! "${PINNED_SHA1}" =~ ^[0-9A-F]{40}$ ]]; then
        echo "Failed to parse installed leaf certificate SHA-1 from ${APP_DEST}; aborting." >&2
        exit 1
      fi
    fi
  fi
  if [[ -n "${PINNED_SHA1}" ]]; then
    IDENTITY="$(PINNED_CODESIGN_SHA1="${PINNED_SHA1}" "${ROOT_DIR}/scripts/ensure-local-signing-cert.sh")"
  else
    IDENTITY="$("${ROOT_DIR}/scripts/ensure-local-signing-cert.sh")"
  fi
  if [[ -z "${IDENTITY}" ]]; then
    echo "Refusing to sign with ad-hoc fallback; pass ALLOW_ADHOC_SIGN=1 only when explicitly intended." >&2
    exit 1
  fi
fi
echo "[package] Signing in ${STAGE_DIR} with identity: ${IDENTITY}"
codesign --force --deep --sign "${IDENTITY}" "${STAGE_DIR}/VibeRemote.app"
codesign --verify --deep --strict "${STAGE_DIR}/VibeRemote.app"
codesign --force --sign "${IDENTITY}" "${STAGE_DIR}/vibe-remote-probe"
codesign --verify --strict "${STAGE_DIR}/vibe-remote-probe"

if [[ "$STAGE_ONLY" == 1 ]]; then
    echo "[package] Signed stage ready: ${STAGE_DIR}/VibeRemote.app"
    echo "[package] Signed stage probe: ${STAGE_DIR}/vibe-remote-probe"
    exit 0
fi

# Install app bundle to ~/Applications (outside iCloud Desktop) and standalone probe CLI to dist/
mkdir -p "${HOME}/Applications"
rm -rf "${APP_DEST}"
ditto --norsrc --noextattr "${STAGE_DIR}/VibeRemote.app" "${APP_DEST}"
xattr -cr "${APP_DEST}"
codesign --verify --deep --strict "${APP_DEST}"

if [[ -L "${DIST_DIR}" ]]; then
  rm -f "${DIST_DIR}"
fi
mkdir -p "${DIST_DIR}"
cp "${STAGE_DIR}/vibe-remote-probe" "${DIST_DIR}/vibe-remote-probe"
codesign --force --sign "${IDENTITY}" "${DIST_DIR}/vibe-remote-probe"
codesign --verify --strict "${DIST_DIR}/vibe-remote-probe"

echo "[package] Verified strict signature on ${APP_DEST} and ${DIST_DIR}/vibe-remote-probe"
