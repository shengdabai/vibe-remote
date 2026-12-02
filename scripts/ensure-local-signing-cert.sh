#!/usr/bin/env bash
set -euo pipefail

# Resolves or provisions a stable local Code Signing certificate in the user's
# login keychain so macOS TCC preserves Bluetooth / Accessibility grants across
# local rebuilds without falling back to ad-hoc cdhash signatures.

CERT_CN="VibeRemote Local Signing"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  if [[ "${CODESIGN_IDENTITY}" == "-" && "${ALLOW_ADHOC_SIGN:-0}" != "1" ]]; then
    echo "Refusing ad-hoc CODESIGN_IDENTITY=- without ALLOW_ADHOC_SIGN=1." >&2
    exit 1
  fi
  printf '%s\n' "${CODESIGN_IDENTITY}"
  exit 0
fi

find_identity_sha1() {
  local mode="$1"
  local pattern="$2"
  local args=()
  if [[ "${mode}" == "valid" ]]; then
    args+=(-v)
  fi
  args+=(-p codesigning "${KEYCHAIN}")
  security find-identity "${args[@]}" 2>/dev/null \
    | /usr/bin/awk -v pat="${pattern}" '
        index($0, pat) > 0 && $0 !~ /CSSMERR_TP_CERT_EXPIRED/ && $0 !~ /CSSMERR_TP_CERT_REVOKED/ {
          for (i = 1; i <= NF; i++) {
            if ($i ~ /^[0-9A-Fa-f]{40}$/) {
              print toupper($i)
              exit
            }
          }
        }
      '
}

if [[ -n "${PINNED_CODESIGN_SHA1:-}" ]]; then
  PINNED_UPPER="$(printf '%s' "${PINNED_CODESIGN_SHA1}" | tr '[:lower:]' '[:upper:]')"
  MATCHED_PINNED="$(find_identity_sha1 all "${PINNED_UPPER}" || true)"
  if [[ -n "${MATCHED_PINNED}" ]]; then
    printf '%s\n' "${MATCHED_PINNED}"
    exit 0
  fi
  echo "Pinned code signing identity ${PINNED_UPPER} is missing, expired, or revoked in ${KEYCHAIN}." >&2
  exit 1
fi

# Prefer existing stable local signing cert BEFORE checking Apple Development so
# newly installed certs never silently change the installed app's designated requirement.
LOCAL_SHA1="$(find_identity_sha1 all "\"${CERT_CN}\"" || true)"
if [[ -n "${LOCAL_SHA1}" ]]; then
  printf '%s\n' "${LOCAL_SHA1}"
  exit 0
fi

APPLE_DEV_SHA1="$(find_identity_sha1 valid '"Apple Development:' || true)"
if [[ -n "${APPLE_DEV_SHA1}" ]]; then
  printf '%s\n' "${APPLE_DEV_SHA1}"
  exit 0
fi

if [[ ! -f "${KEYCHAIN}" ]]; then
  echo "Login keychain not found at ${KEYCHAIN}" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
chmod 700 "${TMP_DIR}"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

OPENSSL_CFG="${TMP_DIR}/codesign.cnf"
KEY_FILE="${TMP_DIR}/key.pem"
CERT_FILE="${TMP_DIR}/cert.pem"
P12_FILE="${TMP_DIR}/identity.p12"
P12_PASS="$(/usr/bin/openssl rand -hex 24)"

cat > "${OPENSSL_CFG}" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[req_distinguished_name]
CN = ${CERT_CN}

[v3_codesign]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "${KEY_FILE}" \
  -out "${CERT_FILE}" \
  -days 3650 \
  -sha256 \
  -config "${OPENSSL_CFG}" >/dev/null 2>&1

/usr/bin/openssl pkcs12 -export \
  -inkey "${KEY_FILE}" \
  -in "${CERT_FILE}" \
  -out "${P12_FILE}" \
  -name "${CERT_CN}" \
  -passout "pass:${P12_PASS}" >/dev/null 2>&1

security import "${P12_FILE}" \
  -k "${KEYCHAIN}" \
  -f pkcs12 \
  -P "${P12_PASS}" \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null 2>&1

LOCAL_SHA1="$(find_identity_sha1 all "\"${CERT_CN}\"" || true)"
if [[ -z "${LOCAL_SHA1}" ]]; then
  echo "Failed to resolve ${CERT_CN} after keychain import" >&2
  exit 1
fi

echo "[signing] Provisioned stable local certificate ${CERT_CN} (${LOCAL_SHA1})" >&2
printf '%s\n' "${LOCAL_SHA1}"
