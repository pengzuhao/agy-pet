#!/usr/bin/env bash
# Stamp packaging/homebrew/agy-pet.rb with the real release version and DMG SHA-256
# from a release SHA256SUMS.txt manifest. Never fabricates hashes or writes :no_check.
#
# Usage:
#   scripts/stamp-homebrew-cask.sh --version 0.2.1 --checksums dist/SHA256SUMS.txt --out dist/agy-pet.rb

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMPLATE="${REPO_ROOT}/packaging/homebrew/agy-pet.rb"
VERSION=""
CHECKSUMS_FILE=""
OUT_FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      shift; VERSION="${1:-}" ;;
    --checksums)
      shift; CHECKSUMS_FILE="${1:-}" ;;
    --template)
      shift; TEMPLATE="${1:-}" ;;
    --out)
      shift; OUT_FILE="${1:-}" ;;
    -h|--help)
      echo "Usage: $0 --version <ver> --checksums <SHA256SUMS.txt> [--template <rb>] [--out <path>]"
      exit 0 ;;
    *)
      echo "Error: unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

VERSION="${VERSION#v}"
if [[ -z "${VERSION}" || -z "${CHECKSUMS_FILE}" ]]; then
  echo "Error: --version and --checksums are required" >&2
  exit 2
fi
if [[ ! -f "${TEMPLATE}" ]]; then
  echo "Error: cask template not found: ${TEMPLATE}" >&2
  exit 1
fi
if [[ ! -f "${CHECKSUMS_FILE}" ]]; then
  echo "Error: checksums file not found: ${CHECKSUMS_FILE}" >&2
  exit 1
fi

DMG_NAME="AgyPet-v${VERSION}-macos.dmg"
DMG_SHA="$(awk -v target="${DMG_NAME}" '
  {
    h = tolower($1)
    if (h !~ /^[0-9a-f]{64}$/) next
    f = $2
    sub(/^\*/, "", f)
    sub(/^\.\//, "", f)
    if (f == target) { print h; exit }
  }
' "${CHECKSUMS_FILE}")"

if [[ ! "${DMG_SHA}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "Error: valid 64-hex SHA256 for ${DMG_NAME} not found in ${CHECKSUMS_FILE}" >&2
  exit 1
fi

OUT_FILE="${OUT_FILE:-${TEMPLATE}}"
python3 - "${TEMPLATE}" "${OUT_FILE}" "${VERSION}" "${DMG_SHA}" <<'PY'
import re, sys
tpl_path, out_path, ver, sha = sys.argv[1:5]
with open(tpl_path, "r", encoding="utf-8") as f:
    src = f.read()
out, n1 = re.subn(r'version\s+"[^"]+"', f'version "{ver}"', src, count=1)
out, n2 = re.subn(r'sha256\s+(?::no_check|"[^"]+")', f'sha256 "{sha}"', out, count=1)
if n1 != 1 or n2 != 1:
    sys.stderr.write(f"Error: failed to stamp version/sha256 (n1={n1}, n2={n2})\n")
    sys.exit(1)
with open(out_path, "w", encoding="utf-8") as f:
    f.write(out)
PY

echo "Stamped ${OUT_FILE}: version=${VERSION} sha256=${DMG_SHA}"
