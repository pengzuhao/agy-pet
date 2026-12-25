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

escape_curl_cfg() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\r'/}"
  s="${s//$'\n'/}"
  printf '%s' "$s"
}

read_auth_token() {
  local candidates=()
  if [ -n "${AGY_PET_AUTH_TOKEN_PATH:-}" ]; then
    candidates+=("${AGY_PET_AUTH_TOKEN_PATH}")
  fi
  if [ -n "${AGY_PET_DATA_DIR:-}" ]; then
    candidates+=("${AGY_PET_DATA_DIR%/}/auth.token")
  fi
  if [ -n "${HOME:-}" ]; then
    candidates+=("${HOME}/.config/agy-pet/auth.token")
  fi
  if [ -n "${APPDATA:-}" ]; then
    local appdata_unix="${APPDATA}"
    if command -v cygpath >/dev/null 2>&1; then
      appdata_unix="$(cygpath -u "${APPDATA}" 2>/dev/null || printf '%s' "${APPDATA}")"
    fi
    candidates+=("${appdata_unix%/}/agy-pet/auth.token")
  fi

  local token_path raw
  for token_path in "${candidates[@]}"; do
    if [ -f "$token_path" ] && [ -r "$token_path" ]; then
      raw="$(tr -d '\r\n' < "$token_path" 2>/dev/null || true)"
      raw="${raw#"${raw%%[![:space:]]*}"}"
      raw="${raw%"${raw##*[![:space:]]}"}"
      if [ -n "$raw" ]; then
        printf '%s' "$raw"
        return 0
      fi
    fi
  done
  return 1
}

CURL_CFG=""
if [ -n "${ANTIGRAVITY_CSRF_TOKEN:-}" ]; then
  CSRF_SAFE="$(escape_curl_cfg "${ANTIGRAVITY_CSRF_TOKEN}")"
  CURL_CFG+="header = \"X-AGY-CSRF-Token: ${CSRF_SAFE}\""$'\n'
fi

AUTH_TOKEN="$(read_auth_token || true)"
if [ -n "${AUTH_TOKEN}" ]; then
  AUTH_SAFE="$(escape_curl_cfg "${AUTH_TOKEN}")"
  CURL_CFG+="header = \"Authorization: Bearer ${AUTH_SAFE}\""$'\n'
fi

if [ -n "${CURL_CFG}" ]; then
  RESP="$(curl "${CURL_ARGS[@]}" -K <(printf '%s' "${CURL_CFG}") --data-binary @- "${DAEMON_URL%/}/api/hooks/${EVENT}" 2>/dev/null || true)"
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
