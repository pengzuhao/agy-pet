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

if [[ -f "${LOG_DIR}/daemon.pid" ]]; then
  PID="$(cat "${LOG_DIR}/daemon.pid")"
  if [[ -n "${PID}" ]] && kill -0 "${PID}" 2>/dev/null; then
    echo "[agy-pet] Stopping agy-petd (pid=${PID})..."
    kill "${PID}" 2>/dev/null || true
    for _ in $(seq 1 25); do
      if ! kill -0 "${PID}" 2>/dev/null; then
        break
      fi
      sleep 0.2
    done
  fi
  rm -f "${LOG_DIR}/daemon.pid"
fi

echo "[agy-pet] Stopped."
