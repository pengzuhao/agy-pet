#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/usr/local/go/bin:/opt/homebrew/bin:${PATH}"
if [[ -z "${AGY_PET_ASSETS_DIR:-}" && -d "${REPO_ROOT}/../agy-pet-studio" ]]; then
  export AGY_PET_ASSETS_DIR="$(cd "${REPO_ROOT}/../agy-pet-studio" && pwd)"
elif [[ -z "${AGY_PET_ASSETS_DIR:-}" && -d "${REPO_ROOT}/../../agy-pet-studio" ]]; then
  export AGY_PET_ASSETS_DIR="$(cd "${REPO_ROOT}/../../agy-pet-studio" && pwd)"
fi
DAEMON_BIN="${REPO_ROOT}/daemon/bin/agy-petd"
INSTALLED_APP="/Applications/AgyPet.app"
DIST_APP="${REPO_ROOT}/app/dist/AgyPet.app"
LOG_DIR="${REPO_ROOT}/.runtime"
mkdir -p "${LOG_DIR}"

RUNTIME_MODE="${AGY_PET_MODE:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      shift
      RUNTIME_MODE="${1:-}"
      ;;
    --minimal)
      RUNTIME_MODE="minimal"
      ;;
    --super)
      RUNTIME_MODE="super"
      ;;
  esac
  shift || true
done

if [[ ! -x "${DAEMON_BIN}" ]]; then
  echo "[agy-pet] Building Go daemon..."
  (cd "${REPO_ROOT}/daemon" && go build -o bin/agy-petd ./cmd/agy-petd)
fi

if [[ -d "${INSTALLED_APP}" ]]; then
  APP_BUNDLE="${INSTALLED_APP}"
elif [[ -d "${DIST_APP}" ]]; then
  APP_BUNDLE="${DIST_APP}"
else
  echo "[agy-pet] Building macOS AgyPet.app..."
  (cd "${REPO_ROOT}/app" && ./bundle.sh)
  if [[ -d "${INSTALLED_APP}" ]]; then
    APP_BUNDLE="${INSTALLED_APP}"
  else
    APP_BUNDLE="${DIST_APP}"
  fi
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

if ! curl -fsS --max-time 1 "http://127.0.0.1:17388/api/health" >/dev/null 2>&1; then
  echo "[agy-pet] Starting agy-petd on 127.0.0.1:17388..."
  DAEMON_ARGS=(--repo-root "${REPO_ROOT}")
  if [[ -n "${RUNTIME_MODE}" ]]; then
    DAEMON_ARGS+=(--mode "${RUNTIME_MODE}")
  fi
  nohup "${DAEMON_BIN}" "${DAEMON_ARGS[@]}" >"${LOG_DIR}/daemon.log" 2>&1 &
  echo $! >"${LOG_DIR}/daemon.pid"
  DAEMON_READY=0
  for _ in $(seq 1 30); do
    if curl -fsS --max-time 1 "http://127.0.0.1:17388/api/health" >/dev/null 2>&1; then
      DAEMON_READY=1
      break
    fi
    sleep 0.2
  done
  if [[ "${DAEMON_READY}" -ne 1 ]]; then
    echo "[agy-pet] ERROR: agy-petd failed to become healthy within 6s. Recent ${LOG_DIR}/daemon.log:" >&2
    tail -n 30 "${LOG_DIR}/daemon.log" >&2 || true
    exit 1
  fi
else
  echo "[agy-pet] agy-petd already running on 127.0.0.1:17388"
  AUTH_TOKEN="$(read_auth_token || true)"
  if [[ "${RUNTIME_MODE}" == "minimal" || "${RUNTIME_MODE}" == "super" || "${RUNTIME_MODE}" == "eco" ]]; then
    if [[ -n "${AUTH_TOKEN}" ]]; then
      AUTH_SAFE="$(escape_curl_cfg "${AUTH_TOKEN}")"
      curl -fsS --max-time 2 -X POST -H 'Content-Type: application/json' \
        -K <(printf 'header = "Authorization: Bearer %s"\n' "${AUTH_SAFE}") \
        -d "{\"runtimeMode\":\"${RUNTIME_MODE}\"}" \
        "http://127.0.0.1:17388/api/config" >/dev/null 2>&1 || true
    else
      curl -fsS --max-time 2 -X POST -H 'Content-Type: application/json' \
        -d "{\"runtimeMode\":\"${RUNTIME_MODE}\"}" \
        "http://127.0.0.1:17388/api/config" >/dev/null 2>&1 || true
    fi
  fi
  if [[ -n "${ANTIGRAVITY_LS_ADDRESS:-}" && -n "${ANTIGRAVITY_CSRF_TOKEN:-}" ]]; then
    echo "[agy-pet] Syncing Antigravity Desktop App LS context to running agy-petd..."
    "${DAEMON_BIN}" connect-ls >/dev/null 2>&1 || {
      SYNC_ARGS=(
        -fsS --max-time 2 -X POST
        -H "X-AGY-LS-Address: ${ANTIGRAVITY_LS_ADDRESS}"
      )
      if [[ -n "${ANTIGRAVITY_PROJECT_ID:-}" ]]; then
        SYNC_ARGS+=(-H "X-AGY-Project-Id: ${ANTIGRAVITY_PROJECT_ID}")
      fi
      CSRF_SAFE="$(escape_curl_cfg "${ANTIGRAVITY_CSRF_TOKEN}")"
      SYNC_CFG="header = \"X-AGY-CSRF-Token: ${CSRF_SAFE}\""$'\n'
      if [[ -n "${AUTH_TOKEN}" ]]; then
        AUTH_SAFE="$(escape_curl_cfg "${AUTH_TOKEN}")"
        SYNC_CFG+="header = \"Authorization: Bearer ${AUTH_SAFE}\""$'\n'
      fi
      curl "${SYNC_ARGS[@]}" -K <(printf '%s' "${SYNC_CFG}") "http://127.0.0.1:17388/api/ls/connect" >/dev/null 2>&1 || true
    }
  fi
fi

if pgrep -x "AgyPetApp" >/dev/null 2>&1; then
  echo "[agy-pet] AgyPet.app already running"
else
  echo "[agy-pet] Launching AgyPet.app..."
  open "${APP_BUNDLE}"
  APP_OK=0
  for _ in $(seq 1 20); do
    if pgrep -x "AgyPetApp" >/dev/null 2>&1; then
      APP_OK=1
      break
    fi
    sleep 0.15
  done
  if [[ "${APP_OK}" -ne 1 ]]; then
    echo "[agy-pet] WARNING: AgyPetApp did not appear in process list; try: open \"${APP_BUNDLE}\"" >&2
  fi
fi
HEALTH="$(curl -fsS --max-time 2 "http://127.0.0.1:17388/api/health" 2>/dev/null || true)"
if [[ "${HEALTH}" == *'"lsConnected":true'* ]]; then
  echo "[agy-pet] LS status: connected (voice dispatch -> Antigravity sidebar)"
else
  echo "[agy-pet] LS status: NOT connected"
  echo "[agy-pet] 说明: Antigravity 出于安全隔离，不会向普通终端或 IDE 底部 Terminal 面板注入侧边栏令牌 (ANTIGRAVITY_LS_ADDRESS / ANTIGRAVITY_CSRF_TOKEN)，仅向「左侧 AI 对话框」中由 Agent 执行的命令注入。"
  echo "[agy-pet] 解决: 请直接切到 Antigravity 左侧 AI 对话输入框发送 /pet-connect（或让 AI 执行 ./scripts/start.sh），1 秒即可热接通侧边栏。"
fi
echo "[agy-pet] Done! Look for your AGY Pet desktop companion (default: Gemini 大小姐 · 星穹 3D / gemini-chan) and the tray icon in the menu bar."
