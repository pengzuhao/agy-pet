#!/usr/bin/env bash
# Portable plugin hook runner for Claude Code, Cursor, Codex, and Generic agents.
# Usage: scripts/plugin-hook.sh <agent> <event>
set -euo pipefail

AGENT="${1:-generic}"
EVENT="${2:-Stop}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

find_bin() {
  for cand in \
    "${REPO_ROOT}/daemon/bin/agy-petd" \
    "${HOME}/.agy-pet/daemon/bin/agy-petd" \
    "$(command -v agy-petd 2>/dev/null || true)"; do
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
