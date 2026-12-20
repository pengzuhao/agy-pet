#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DAEMON_BIN="${REPO_ROOT}/daemon/bin/agy-petd"

if [[ ! -x "${DAEMON_BIN}" ]]; then
  mkdir -p "${REPO_ROOT}/daemon/bin"
  echo "[agy-pet-mcp] Building agy-petd..." >&2
  (cd "${REPO_ROOT}/daemon" && go build -o bin/agy-petd ./cmd/agy-petd) >&2
fi

exec "${DAEMON_BIN}" --mcp --repo-root "${REPO_ROOT}" "$@"
