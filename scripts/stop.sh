#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="${REPO_ROOT}/.runtime"

echo "[agy-pet] Stopping voice-engine (if running)..."
curl -fsS --max-time 2 -X POST "http://127.0.0.1:17389/shutdown" >/dev/null 2>&1 || true

echo "[agy-pet] Stopping AgyPetApp..."
osascript -e 'tell application "AgyPet" to quit' >/dev/null 2>&1 || true
for _ in $(seq 1 15); do
  if ! pgrep -x "AgyPetApp" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done
for APP_PID in $(pgrep -x "AgyPetApp" 2>/dev/null || true); do
  kill "${APP_PID}" 2>/dev/null || true
done
for _ in $(seq 1 15); do
  if ! pgrep -x "AgyPetApp" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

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
  if [[ -n "${AGY_PET_AUTH_TOKEN_PATH:-}" ]]; then
    candidates+=("${AGY_PET_AUTH_TOKEN_PATH}")
  fi
  if [[ -n "${AGY_PET_DATA_DIR:-}" ]]; then
    candidates+=("${AGY_PET_DATA_DIR%/}/auth.token")
  fi
  if [[ -n "${HOME:-}" ]]; then
    candidates+=("${HOME}/.config/agy-pet/auth.token")
  fi
  local token_path raw
  for token_path in "${candidates[@]}"; do
    if [[ -f "${token_path}" && -r "${token_path}" ]]; then
      raw="$(tr -d '\r\n' < "${token_path}" 2>/dev/null || true)"
      raw="${raw#"${raw%%[![:space:]]*}"}"
      raw="${raw%"${raw##*[![:space:]]}"}"
      if [[ -n "${raw}" ]]; then
        printf '%s' "${raw}"
        return 0
      fi
    fi
  done
  return 1
}

if pgrep -x "agy-petd" >/dev/null 2>&1 || curl -fsS --max-time 1 "http://127.0.0.1:17388/api/health" >/dev/null 2>&1; then
  echo "[agy-pet] Requesting graceful agy-petd shutdown via /api/shutdown..."
  AUTH_TOKEN="$(read_auth_token || true)"
  if [[ -n "${AUTH_TOKEN}" ]]; then
    AUTH_SAFE="$(escape_curl_cfg "${AUTH_TOKEN}")"
    printf 'header = "Authorization: Bearer %s"\n' "${AUTH_SAFE}" | curl -fsS --max-time 2 -X POST -K - "http://127.0.0.1:17388/api/shutdown" >/dev/null 2>&1 || true
  else
    curl -fsS --max-time 2 -X POST "http://127.0.0.1:17388/api/shutdown" >/dev/null 2>&1 || true
  fi
  for _ in $(seq 1 15); do
    if ! pgrep -x "agy-petd" >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
fi

if [[ -f "${LOG_DIR}/daemon.pid" ]]; then
  PID="$(tr -d '[:space:]' < "${LOG_DIR}/daemon.pid")"
  if [[ "${PID}" =~ ^[0-9]+$ ]] && kill -0 "${PID}" 2>/dev/null; then
    COMM="$(ps -p "${PID}" -o comm= 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
    if [[ -n "${COMM}" && "$(basename "${COMM}")" == "agy-petd" ]]; then
      echo "[agy-pet] Stopping agy-petd (pid=${PID})..."
      kill "${PID}" 2>/dev/null || true
      for _ in $(seq 1 25); do
        if ! kill -0 "${PID}" 2>/dev/null; then
          break
        fi
        sleep 0.2
      done
    else
      echo "[agy-pet] Skipping pid=${PID} (process is '${COMM:-unknown}', not agy-petd)"
    fi
  fi
  rm -f "${LOG_DIR}/daemon.pid"
fi

if pgrep -x "agy-petd" >/dev/null 2>&1; then
  echo "[agy-pet] Stopping remaining agy-petd process(es)..."
  for DAEMON_PID in $(pgrep -x "agy-petd" 2>/dev/null || true); do
    kill "${DAEMON_PID}" 2>/dev/null || true
  done
  for _ in $(seq 1 15); do
    if ! pgrep -x "agy-petd" >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
fi

echo "[agy-pet] Stopped."
