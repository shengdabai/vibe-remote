#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SDK_ROOT="${ANDROID_SDK_ROOT:-/opt/homebrew/share/android-commandlinetools}"
BUILD_TOOLS="${SDK_ROOT}/build-tools/34.0.0"
ANDROID_JAR="${SDK_ROOT}/platforms/android-34/android.jar"
JDK_BIN="/opt/homebrew/opt/openjdk@17/bin"

MODE="all"
if [[ "${1:-}" == "--build-only" ]]; then
  MODE="build"
elif [[ "${1:-}" == "--install-only" ]]; then
  MODE="install"
fi

if [[ -d "${JDK_BIN}" ]]; then
  export PATH="${JDK_BIN}:${PATH}"
fi

OUT_DIR="${HOME}/.local/share/vibe-remote"
OUT_APK="${OUT_DIR}/home-remote-ir.apk"
mkdir -p "${OUT_DIR}"
chmod 700 "${OUT_DIR}"

if [[ "${MODE}" != "install" ]]; then
  for tool in javac keytool "${BUILD_TOOLS}/aapt2" "${BUILD_TOOLS}/d8" "${BUILD_TOOLS}/zipalign" "${BUILD_TOOLS}/apksigner"; do
    if ! command -v "${tool}" >/dev/null 2>&1 && [[ ! -x "${tool}" ]]; then
      echo "Missing required tool: ${tool}" >&2
      exit 1
    fi
  done
  if [[ ! -f "${ANDROID_JAR}" ]]; then
    echo "Missing android.jar at ${ANDROID_JAR}" >&2
    exit 1
  fi

  KEYSTORE="${OUT_DIR}/android-debug.keystore"
  if [[ ! -f "${KEYSTORE}" ]]; then
    keytool -genkeypair \
      -v \
      -keystore "${KEYSTORE}" \
      -storepass android \
      -alias androiddebugkey \
      -keypass android \
      -keyalg RSA \
      -keysize 2048 \
      -validity 10000 \
      -dname "CN=VibeRemote Local IR,O=VibeRemote,C=US" >/dev/null 2>&1
    chmod 600 "${KEYSTORE}"
  fi

  WORK_DIR="/tmp/home-remote-ir-build"
  rm -rf "${WORK_DIR}"
  mkdir -p "${WORK_DIR}/classes" "${WORK_DIR}/dex"

  "${BUILD_TOOLS}/aapt2" link \
    -o "${WORK_DIR}/base.apk" \
    --manifest "${ROOT_DIR}/AndroidManifest.xml" \
    -I "${ANDROID_JAR}"

  find "${ROOT_DIR}/src" -name '*.java' -print0 | xargs -0 \
    javac --release 11 \
      -classpath "${ANDROID_JAR}" \
      -d "${WORK_DIR}/classes"

  find "${WORK_DIR}/classes" -name '*.class' -print0 | xargs -0 \
    "${BUILD_TOOLS}/d8" --lib "${ANDROID_JAR}" --min-api 24 --output "${WORK_DIR}/dex"

  cp "${WORK_DIR}/base.apk" "${WORK_DIR}/unsigned.apk"
  /usr/bin/zip -j "${WORK_DIR}/unsigned.apk" "${WORK_DIR}/dex/classes.dex" >/dev/null

  "${BUILD_TOOLS}/zipalign" -f 4 "${WORK_DIR}/unsigned.apk" "${WORK_DIR}/aligned.apk"
  "${BUILD_TOOLS}/apksigner" sign \
    --ks "${KEYSTORE}" \
    --ks-pass pass:android \
    --ks-key-alias androiddebugkey \
    --key-pass pass:android \
    --out "${OUT_APK}" \
    "${WORK_DIR}/aligned.apk"

  "${BUILD_TOOLS}/apksigner" verify "${OUT_APK}"
  echo "Built signed APK at ${OUT_APK}"
fi

if [[ "${MODE}" != "build" ]]; then
  if [[ ! -f "${OUT_APK}" ]]; then
    echo "Missing built APK at ${OUT_APK}; run without --install-only first." >&2
    exit 1
  fi
  SERIAL="${ANDROID_SERIAL:-}"
  if [[ -z "${SERIAL}" ]]; then
    echo "Set ANDROID_SERIAL=<adb-device-serial> before running install (see 'adb devices')." >&2
    exit 1
  fi
  adb -s "${SERIAL}" install -r --no-streaming "${OUT_APK}"
  adb -s "${SERIAL}" shell dumpsys deviceidle whitelist +com.viberemote.ir >/dev/null 2>&1 || true
  adb -s "${SERIAL}" shell am start -n com.viberemote.ir/.WakeActivity >/dev/null 2>&1 || true
  adb -s "${SERIAL}" shell content call --uri content://com.viberemote.ir.provider --method status
  echo "Installed ${OUT_APK} onto ${SERIAL}"
fi
