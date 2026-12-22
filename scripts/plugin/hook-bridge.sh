#!/usr/bin/env bash
# DeskPaw Companion lifecycle hook bridge for Antigravity hooks.json.
# Reads hook JSON from stdin, forwards it to the local companion daemon on
# 127.0.0.1:17388, and always fails open so the IDE is never blocked.

set -u

EVENT="${1:-}"
if [ -z "$EVENT" ]; then
  printf '{}\n'
  exit 0
fi

DAEMON_URL="${DESK_PAW_DAEMON_URL:-${AGY_PET_DAEMON_URL:-http://127.0.0.1:17388}}"

if [ "$EVENT" = "PreToolUse" ]; then
  MAX_TIME="${DESK_PAW_APPROVAL_TIMEOUT:-${AGY_PET_APPROVAL_TIMEOUT:-35}}"
  CONNECT_TIME="0.25"
else
  MAX_TIME="${DESK_PAW_HOOK_TIMEOUT:-${AGY_PET_HOOK_TIMEOUT:-0.5}}"
  CONNECT_TIME="0.2"
fi

CURL_ARGS=(
  -sS
  --fail
  --connect-timeout "$CONNECT_TIME"
  --max-time "$MAX_TIME"
  -X POST
  -H "Content-Type: application/json"
)

if [ -n "${ANTIGRAVITY_LS_ADDRESS:-}" ]; then
  CURL_ARGS+=(-H "X-AGY-LS-Address: ${ANTIGRAVITY_LS_ADDRESS}")
fi
if [ -n "${ANTIGRAVITY_PROJECT_ID:-}" ]; then
  CURL_ARGS+=(-H "X-AGY-Project-Id: ${ANTIGRAVITY_PROJECT_ID}")
fi

if [ -n "${ANTIGRAVITY_CSRF_TOKEN:-}" ]; then
  CSRF_SAFE="${ANTIGRAVITY_CSRF_TOKEN//\\/\\\\}"
  CSRF_SAFE="${CSRF_SAFE//\"/\\\"}"
  CSRF_SAFE="${CSRF_SAFE//$'\r'/}"
  CSRF_SAFE="${CSRF_SAFE//$'\n'/}"
  RESP="$(curl "${CURL_ARGS[@]}" -K <(printf 'header = "X-AGY-CSRF-Token: %s"\n' "${CSRF_SAFE}") --data-binary @- "${DAEMON_URL%/}/api/hooks/${EVENT}" 2>/dev/null || true)"
else
  RESP="$(curl "${CURL_ARGS[@]}" --data-binary @- "${DAEMON_URL%/}/api/hooks/${EVENT}" 2>/dev/null || true)"
fi

FALLBACK='{}'
if [ "$EVENT" = "PreToolUse" ]; then
  FALLBACK='{"decision":"allow"}'
fi

# Verify the response starts with a JSON object before forwarding.
TRIMMED="${RESP#"${RESP%%[![:space:]]*}"}"
if [ -n "$TRIMMED" ] && [[ "$TRIMMED" == \{* ]]; then
  printf '%s\n' "$RESP"
else
  printf '%s\n' "$FALLBACK"
fi
exit 0
