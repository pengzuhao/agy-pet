#!/usr/bin/env bash
# Safely installs or uninstalls AGY-Pet lifecycle hooks into ~/.gemini/config/hooks.json
# without overwriting existing user hooks. Creates timestamped backups and writes atomically.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_FILE="${AGY_HOOKS_FILE:-$HOME/.gemini/config/hooks.json}"
BRIDGE_PATH="${SCRIPT_DIR}/hook-bridge.sh"
MODE="install"
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: install-hooks.sh [OPTIONS]

Options:
  --target <path>   Override target hooks.json path (default: ~/.gemini/config/hooks.json)
  --bridge <path>   Override path to hook-bridge.sh
  --uninstall       Remove only the "agy-pet" hook entry, preserving all other hooks
  --dry-run         Print resulting JSON to stdout without modifying any files
  -h, --help        Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --target)
      shift
      [ $# -gt 0 ] || { echo "error: --target requires a path" >&2; exit 2; }
      TARGET_FILE="$1"
      ;;
    --bridge)
      shift
      [ $# -gt 0 ] || { echo "error: --bridge requires a path" >&2; exit 2; }
      BRIDGE_PATH="$1"
      ;;
    --uninstall)
      MODE="uninstall"
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

PYTHON_BIN=""
if [ -x "/usr/bin/python3" ]; then
  PYTHON_BIN="/usr/bin/python3"
elif command -v python3 >/dev/null 2>&1; then
  PYTHON_BIN="$(command -v python3)"
else
  echo "error: python3 is required to safely merge JSON" >&2
  exit 1
fi

if [ "$MODE" = "install" ] && [ ! -f "$BRIDGE_PATH" ]; then
  echo "error: hook bridge script not found at $BRIDGE_PATH" >&2
  exit 1
fi

RESULT_JSON="$("$PYTHON_BIN" - "$TARGET_FILE" "$BRIDGE_PATH" "$MODE" <<'PY'
import json
import os
import shlex
import sys

target_path, bridge_path, mode = sys.argv[1], sys.argv[2], sys.argv[3]
bridge_abs = os.path.abspath(bridge_path)

data = {}
if os.path.exists(target_path):
    with open(target_path, "r", encoding="utf-8") as f:
        content = f.read().strip()
        if content:
            parsed = json.loads(content)
            if not isinstance(parsed, dict):
                raise SystemExit(f"error: {target_path} root must be a JSON object")
            data = parsed

if mode == "uninstall":
    data.pop("agy-pet", None)
else:
    def cmd(event):
        return f"{shlex.quote(bridge_abs)} {shlex.quote(event)}"

    data["agy-pet"] = {
        "enabled": True,
        "SessionStart": [
            {"type": "command", "command": cmd("SessionStart"), "timeout": 2}
        ],
        "PreInvocation": [
            {"type": "command", "command": cmd("PreInvocation"), "timeout": 2}
        ],
        "PreToolUse": [
            {
                "matcher": "*",
                "hooks": [
                    {"type": "command", "command": cmd("PreToolUse"), "timeout": 35}
                ],
            }
        ],
        "PostToolUse": [
            {
                "matcher": "*",
                "hooks": [
                    {"type": "command", "command": cmd("PostToolUse"), "timeout": 2}
                ],
            }
        ],
        "PostInvocation": [
            {"type": "command", "command": cmd("PostInvocation"), "timeout": 2}
        ],
        "Stop": [
            {"type": "command", "command": cmd("Stop"), "timeout": 2}
        ],
    }

print(json.dumps(data, ensure_ascii=False, indent=2))
PY
)"

if [ "$DRY_RUN" -eq 1 ]; then
  printf '%s\n' "$RESULT_JSON"
  exit 0
fi

TARGET_DIR="$(dirname "$TARGET_FILE")"
mkdir -p "$TARGET_DIR"

if [ -f "$TARGET_FILE" ]; then
  BACKUP_FILE="${TARGET_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
  cp -p "$TARGET_FILE" "$BACKUP_FILE"
  echo "Backup created: $BACKUP_FILE" >&2
fi

TMP_FILE="${TARGET_FILE}.tmp.$$"
trap 'rm -f "$TMP_FILE"' EXIT
printf '%s\n' "$RESULT_JSON" > "$TMP_FILE"
mv -f "$TMP_FILE" "$TARGET_FILE"
trap - EXIT

if [ "$MODE" = "uninstall" ]; then
  echo "Uninstalled agy-pet hooks from: $TARGET_FILE" >&2
else
  echo "Installed agy-pet hooks into: $TARGET_FILE" >&2
fi
