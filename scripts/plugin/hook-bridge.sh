#!/usr/bin/env bash
# Thin wrapper delegating to the single source-of-truth scripts/hook-bridge.sh (D-08).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "${SCRIPT_DIR}/../hook-bridge.sh" "$@"
