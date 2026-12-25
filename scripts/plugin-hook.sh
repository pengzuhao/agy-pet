#!/usr/bin/env bash
# Portable plugin hook runner for Claude Code, Cursor, Codex, and Generic agents.
# Usage: scripts/plugin-hook.sh <agent> <event>
set -euo pipefail

AGENT="${1:-generic}"
EVENT="${2:-Stop}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${PLUGIN_DATA:-${HOME}/.local/share/desk-paw}"

find_bin() {
  local candidates=(
    "${DESK_PAW_DAEMON_BIN:-}"
    "${AGY_PETD_BIN:-}"
    "${REPO_ROOT}/daemon/bin/agy-petd"
    "${REPO_ROOT}/daemon/bin/agy-petd.exe"
    "${HOME}/.agy-pet/daemon/bin/agy-petd"
    "${HOME}/.agy-pet/daemon/bin/agy-petd.exe"
    "${HOME}/.local/bin/agy-petd"
    "${HOME}/.local/bin/agy-petd.exe"
    "/Applications/AgyPet.app/Contents/Helpers/agy-petd"
    "${DATA_DIR}/bin/agy-petd"
    "${DATA_DIR}/bin/agy-petd.exe"
    "$(command -v agy-petd 2>/dev/null || true)"
    "$(command -v agy-petd.exe 2>/dev/null || true)"
  )
  local cand
  for cand in "${candidates[@]}"; do
    if [[ -n "${cand}" && -x "${cand}" ]]; then
      printf '%s\n' "${cand}"
      return 0
    fi
  done
  return 1
}

BIN="$(find_bin || true)"
if [[ -z "${BIN}" ]]; then
  # Never block the host AI agent if agy-petd has not been built yet.
  printf '{}\n'
  exit 0
fi

exec "${BIN}" hook --agent "${AGENT}" --event "${EVENT}"
