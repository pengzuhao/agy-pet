#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DAEMON_BIN="${REPO_ROOT}/daemon/bin/agy-petd"
APP_BUNDLE="${REPO_ROOT}/app/dist/AgyPet.app"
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

if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "[agy-pet] Building macOS AgyPet.app..."
  (cd "${REPO_ROOT}/app" && ./bundle.sh)
fi

if ! curl -fsS --max-time 1 "http://127.0.0.1:17388/api/health" >/dev/null 2>&1; then
  echo "[agy-pet] Starting agy-petd on 127.0.0.1:17388..."
  DAEMON_ARGS=(--repo-root "${REPO_ROOT}")
  if [[ -n "${RUNTIME_MODE}" ]]; then
    DAEMON_ARGS+=(--mode "${RUNTIME_MODE}")
  fi
  nohup "${DAEMON_BIN}" "${DAEMON_ARGS[@]}" >"${LOG_DIR}/daemon.log" 2>&1 &
  echo $! >"${LOG_DIR}/daemon.pid"
  for _ in $(seq 1 30); do
    if curl -fsS --max-time 1 "http://127.0.0.1:17388/api/health" >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
else
  echo "[agy-pet] agy-petd already running on 127.0.0.1:17388"
  if [[ "${RUNTIME_MODE}" == "minimal" || "${RUNTIME_MODE}" == "super" ]]; then
    curl -fsS --max-time 2 -X POST -H 'Content-Type: application/json' -d "{\"runtimeMode\":\"${RUNTIME_MODE}\"}" "http://127.0.0.1:17388/api/config" >/dev/null 2>&1 || true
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
      CSRF_SAFE="${ANTIGRAVITY_CSRF_TOKEN//\\/\\\\}"
      CSRF_SAFE="${CSRF_SAFE//\"/\\\"}"
      CSRF_SAFE="${CSRF_SAFE//$'\r'/}"
      CSRF_SAFE="${CSRF_SAFE//$'\n'/}"
      curl "${SYNC_ARGS[@]}" -K <(printf 'header = "X-AGY-CSRF-Token: %s"\n' "${CSRF_SAFE}") "http://127.0.0.1:17388/api/ls/connect" >/dev/null 2>&1 || true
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
echo "[agy-pet] Done! Look for Gemini-chan on your desktop and the tray icon in the menu bar."
