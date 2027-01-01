#!/usr/bin/env bash
# Create and trust a stable local self-signed Code Signing certificate in the
# user's login keychain so macOS TCC permissions (Screen Recording, Microphone,
# Camera, Accessibility, etc.) persist across local AgyPet.app rebuilds.

set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: scripts/setup-local-signing.sh requires macOS." >&2
  exit 1
fi

CERT_NAME="${1:-${AGY_PET_LOCAL_CERT_NAME:-AgyPet Local Signing}}"
LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
OPENSSL_BIN="/usr/bin/openssl"

if [[ ! -f "${LOGIN_KEYCHAIN}" ]]; then
  echo "Error: login keychain not found at ${LOGIN_KEYCHAIN}" >&2
  exit 1
fi

if [[ ! -x "${OPENSSL_BIN}" ]]; then
  echo "Error: system LibreSSL not found at ${OPENSSL_BIN}" >&2
  exit 1
fi

find_valid_identity() {
  security find-identity -v -p codesigning "${LOGIN_KEYCHAIN}" 2>/dev/null \
    | awk -v pat="\"${CERT_NAME}\"" 'index($0, pat) { print $2; exit }'
}

EXISTING_HASH="$(find_valid_identity || true)"
if [[ -n "${EXISTING_HASH}" ]]; then
  echo "==> Valid local code signing identity already exists:"
  echo "    CN:    ${CERT_NAME}"
  echo "    SHA-1: ${EXISTING_HASH}"
  exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agy-pet-codesign.XXXXXX")"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

TMP_CFG="${TMP_DIR}/codesign.cnf"
TMP_KEY="${TMP_DIR}/codesign.key"
TMP_CRT="${TMP_DIR}/codesign.crt"
TMP_P12="${TMP_DIR}/codesign.p12"

cat > "${TMP_CFG}" <<EOF
[req]
prompt = no
distinguished_name = dn
x509_extensions = codesign_ext

[dn]
CN = ${CERT_NAME}

[codesign_ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

echo "==> Generating 10-year self-signed code signing certificate '${CERT_NAME}'..."
"${OPENSSL_BIN}" req -x509 -newkey rsa:2048 -nodes \
  -keyout "${TMP_KEY}" \
  -out "${TMP_CRT}" \
  -days 3650 \
  -subj "/CN=${CERT_NAME}" \
  -config "${TMP_CFG}" \
  -extensions codesign_ext

P12_PASS="$("${OPENSSL_BIN}" rand -hex 16)"

echo "==> Exporting PKCS#12 bundle..."
"${OPENSSL_BIN}" pkcs12 -export \
  -inkey "${TMP_KEY}" \
  -in "${TMP_CRT}" \
  -out "${TMP_P12}" \
  -passout "pass:${P12_PASS}" \
  -name "${CERT_NAME}"

echo "==> Importing identity into ${LOGIN_KEYCHAIN}..."
security import "${TMP_P12}" \
  -k "${LOGIN_KEYCHAIN}" \
  -P "${P12_PASS}" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "==> Trusting certificate for Code Signing (macOS may prompt for Touch ID or login password)..."
security add-trusted-cert \
  -r trustRoot \
  -p codeSign \
  -k "${LOGIN_KEYCHAIN}" \
  "${TMP_CRT}"

VERIFIED_HASH="$(find_valid_identity || true)"
if [[ -z "${VERIFIED_HASH}" ]]; then
  echo "Error: certificate '${CERT_NAME}' was imported but is not listed as a valid codesigning identity." >&2
  security find-identity -p codesigning "${LOGIN_KEYCHAIN}" >&2 || true
  exit 1
fi

echo "==> Ready! Local code signing identity is trusted:"
echo "    CN:    ${CERT_NAME}"
echo "    SHA-1: ${VERIFIED_HASH}"
echo "    Rebuilds via ./app/bundle.sh will automatically sign with this identity."
