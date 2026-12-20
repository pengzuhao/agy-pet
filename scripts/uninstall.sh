#!/usr/bin/env bash
# AGY-Pet Uninstaller (safely stops processes, removes only agy-pet hooks & CLI wrapper)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="${AGY_PET_BIN_DIR:-$HOME/.local/bin}"
PURGE_CONFIG=0

usage() {
  cat <<'EOF'
Usage: ./scripts/uninstall.sh [OPTIONS]

Options:
  --purge     同时删除用户配置目录 ~/.config/agy-pet（默认保留个人配置与聊天记忆）
  -h, --help  显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge)
      PURGE_CONFIG=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[agy-pet] Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

echo "[agy-pet] Stopping running services..."
"${REPO_ROOT}/scripts/stop.sh" || true

if [[ -f "${HOME}/.gemini/config/hooks.json" ]]; then
  echo "[agy-pet] Removing agy-pet entry from ~/.gemini/config/hooks.json..."
  "${REPO_ROOT}/scripts/install-hooks.sh" --uninstall || true
fi

if [[ -f "${BIN_DIR}/agy-pet" ]]; then
  rm -f "${BIN_DIR}/agy-pet"
  echo "[agy-pet] Removed CLI wrapper: ${BIN_DIR}/agy-pet"
fi

if [[ "${PURGE_CONFIG}" -eq 1 && -d "${HOME}/.config/agy-pet" ]]; then
  rm -rf "${HOME}/.config/agy-pet"
  echo "[agy-pet] Purged config directory: ${HOME}/.config/agy-pet"
fi

echo "[agy-pet] Uninstall complete. Repository files remain at: ${REPO_ROOT}"
echo "[agy-pet] If installed into ~/.agy-pet, you may manually remove that folder if no longer needed."
