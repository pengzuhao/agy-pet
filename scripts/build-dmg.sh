#!/usr/bin/env bash
# Build a drag-to-Applications macOS .dmg installer for AgyPet.app using native hdiutil.
# Output: dist/AgyPet-v${VERSION}-macos.dmg (no third-party Homebrew tools required).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_BUNDLE="${REPO_ROOT}/app/dist/AgyPet.app"
OUT_DIR="${REPO_ROOT}/dist"
DEFAULT_VERSION="0.2.1"
if [[ -f "${REPO_ROOT}/VERSION" ]]; then
  DEFAULT_VERSION="$(tr -d '[:space:]' < "${REPO_ROOT}/VERSION")"
fi
VERSION="${VERSION:-${APP_VERSION:-${DEFAULT_VERSION}}}"
VOLUME_NAME=""

usage() {
  cat <<'EOF'
Usage: scripts/build-dmg.sh [options]

Options:
  --version <ver>   Release version (e.g. 0.2.1 or v0.2.1; default: VERSION file or $VERSION)
  --app <path>      Path to AgyPet.app bundle (default: app/dist/AgyPet.app)
  --out-dir <dir>   Output directory (default: dist)
  --volname <name>  Mounted DMG volume name (default: "AGY-Pet v<version>")
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --version requires a value" >&2; exit 2; }
      VERSION="$1"
      ;;
    --app)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --app requires a path" >&2; exit 2; }
      APP_BUNDLE="$1"
      ;;
    --out-dir)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --out-dir requires a directory" >&2; exit 2; }
      OUT_DIR="$1"
      ;;
    --volname)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --volname requires a name" >&2; exit 2; }
      VOLUME_NAME="$1"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: scripts/build-dmg.sh requires macOS (hdiutil)." >&2
  exit 1
fi

VERSION="${VERSION#v}"
VOLUME_NAME="${VOLUME_NAME:-AGY Pet v${VERSION}}"

if [[ ! -d "${APP_BUNDLE}" && -d "/Applications/AgyPet.app" ]]; then
  APP_BUNDLE="/Applications/AgyPet.app"
fi
if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "Error: AgyPet.app not found at ${APP_BUNDLE}. Run ./app/bundle.sh first." >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"
OUT_DIR_ABS="$(cd "${OUT_DIR}" && pwd)"
DMG_NAME="AgyPet-v${VERSION}-macos.dmg"
DMG_PATH="${OUT_DIR_ABS}/${DMG_NAME}"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agy-pet-dmg.XXXXXX")"
cleanup() {
  rm -rf "${STAGE_DIR}"
}
trap cleanup EXIT

echo "==> Staging ${APP_BUNDLE} into DMG layout..."
ditto "${APP_BUNDLE}" "${STAGE_DIR}/AgyPet.app"
ln -s /Applications "${STAGE_DIR}/Applications"

rm -f "${DMG_PATH}"

echo "==> Creating compressed DMG: ${DMG_PATH}..."
hdiutil create \
  -volname "${VOLUME_NAME}" \
  -srcfolder "${STAGE_DIR}" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "${DMG_PATH}"

echo "==> Verifying DMG checksum..."
hdiutil verify "${DMG_PATH}" >/dev/null
echo "==> Done! DMG created at: ${DMG_PATH} ($(du -h "${DMG_PATH}" | awk '{print $1}'))"
