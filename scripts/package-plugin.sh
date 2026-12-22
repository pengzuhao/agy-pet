#!/usr/bin/env bash
# Build dist/desk-paw-plugin.zip from the repository's single source of truth:
#   - root plugin.json, hooks.json, mcp_config.json
#   - root rules/, skills/, assets/logo.svg
#   - scripts/plugin/mcp-server.sh & scripts/plugin/hook-bridge.sh
#
# Validates all JSON manifests (python3 -m json.tool) and shell scripts (bash -n)
# before producing the zip archive.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${DIST_DIR:-${REPO_ROOT}/dist}"
ARCHIVE_NAME="desk-paw-plugin.zip"

usage() {
  cat <<'EOF'
Usage: scripts/package-plugin.sh [output-dir]
       scripts/package-plugin.sh --out-dir <dir> [--name <filename.zip>]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --out-dir requires a path" >&2; exit 2; }
      OUT_DIR="$1"
      ;;
    --name)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --name requires a filename" >&2; exit 2; }
      ARCHIVE_NAME="$1"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      OUT_DIR="$1"
      ;;
  esac
  shift
done

REQUIRED_FILES=(
  "${REPO_ROOT}/plugin.json"
  "${REPO_ROOT}/hooks.json"
  "${REPO_ROOT}/mcp_config.json"
  "${REPO_ROOT}/scripts/plugin/mcp-server.sh"
  "${REPO_ROOT}/scripts/plugin/hook-bridge.sh"
)

for req in "${REQUIRED_FILES[@]}"; do
  if [[ ! -f "${req}" ]]; then
    echo "Error: required plugin file missing: ${req}" >&2
    exit 1
  fi
done

echo "==> Validating plugin JSON manifests..."
python3 -m json.tool "${REPO_ROOT}/plugin.json" >/dev/null
python3 -m json.tool "${REPO_ROOT}/hooks.json" >/dev/null
python3 -m json.tool "${REPO_ROOT}/mcp_config.json" >/dev/null

echo "==> Validating plugin shell scripts..."
bash -n "${REPO_ROOT}/scripts/plugin/mcp-server.sh"
bash -n "${REPO_ROOT}/scripts/plugin/hook-bridge.sh"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/desk-paw-plugin.XXXXXX")"
cleanup() {
  rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

mkdir -p "${STAGE_DIR}/scripts"
cp "${REPO_ROOT}/plugin.json" "${STAGE_DIR}/plugin.json"
cp "${REPO_ROOT}/hooks.json" "${STAGE_DIR}/hooks.json"
cp "${REPO_ROOT}/mcp_config.json" "${STAGE_DIR}/mcp_config.json"

cp "${REPO_ROOT}/scripts/plugin/mcp-server.sh" "${STAGE_DIR}/scripts/mcp-server.sh"
cp "${REPO_ROOT}/scripts/plugin/hook-bridge.sh" "${STAGE_DIR}/scripts/hook-bridge.sh"
chmod 0755 "${STAGE_DIR}/scripts/mcp-server.sh" "${STAGE_DIR}/scripts/hook-bridge.sh"

if [[ -d "${REPO_ROOT}/rules" ]]; then
  cp -R "${REPO_ROOT}/rules" "${STAGE_DIR}/rules"
fi

if [[ -d "${REPO_ROOT}/skills" ]]; then
  cp -R "${REPO_ROOT}/skills" "${STAGE_DIR}/skills"
fi

if [[ -f "${REPO_ROOT}/assets/logo.svg" ]]; then
  mkdir -p "${STAGE_DIR}/assets"
  cp "${REPO_ROOT}/assets/logo.svg" "${STAGE_DIR}/assets/logo.svg"
fi

if [[ -f "${REPO_ROOT}/LICENSE" ]]; then
  cp "${REPO_ROOT}/LICENSE" "${STAGE_DIR}/LICENSE"
fi

# Verify logo referenced by plugin.json exists in staged bundle
python3 - "${STAGE_DIR}" <<'PY'
import json, os, sys
stage = sys.argv[1]
with open(os.path.join(stage, "plugin.json"), "r", encoding="utf-8") as f:
    manifest = json.load(f)
logo = manifest.get("logo")
if logo and not os.path.isfile(os.path.join(stage, logo)):
    sys.stderr.write(f"Error: logo '{logo}' referenced in plugin.json missing in staged plugin\n")
    sys.exit(1)
PY

mkdir -p "${OUT_DIR}"
OUT_DIR_ABS="$(cd "${OUT_DIR}" && pwd)"
ZIP_PATH="${OUT_DIR_ABS}/${ARCHIVE_NAME}"
rm -f "${ZIP_PATH}"

(
  cd "${STAGE_DIR}"
  zip -rq "${ZIP_PATH}" . -x "*.DS_Store" "__MACOSX/*"
)

unzip -tq "${ZIP_PATH}"
echo "==> Packaged plugin archive: ${ZIP_PATH} ($(du -h "${ZIP_PATH}" | awk '{print $1}'))"
