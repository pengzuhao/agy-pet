#!/usr/bin/env bash
set -euo pipefail

# One-command tiered verification for AGY-Pet.
# Modes:
#   --fast      Run Go + Python + Swift unit tests in parallel (default)
#   --changed   Auto-detect modified components via git and test only those
#   --only LIST Comma-separated subset: go,py,swift
#   --live      Run tests (unless --skip-tests), rebuild daemon + app bundle,
#               restart runtime, and run 1 positive + 1 negative live HTTP smoke
#   --skip-tests Skip unit tests (valid with --live)
#   --race      Enable -race for Go tests
#   -h, --help  Show usage

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/usr/local/go/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"
if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
export TMPDIR="${TMPDIR:-/tmp}"
export GOCACHE="${GOCACHE:-/tmp/agy-pet-go-cache}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/agy-pet-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/agy-pet-swift-cache}"
mkdir -p "${GOCACHE}" "${CLANG_MODULE_CACHE_PATH}" "${SWIFTPM_MODULECACHE_OVERRIDE}"

MODE="fast"
ONLY_LIST=""
SKIP_TESTS=0
GO_RACE=0

usage() {
  cat <<'EOF'
Usage: ./scripts/verify.sh [options]

Options:
  --fast            Run Go + Python + Swift unit tests in parallel (default)
  --changed         Only test components touched in git status/diff
  --only <list>     Comma-separated subset of: go,py,swift (e.g. --only go,swift)
  --live            Build daemon + AgyPet.app, restart, and run live + / - HTTP smoke
  --skip-tests      Skip unit test phase when running --live
  --race            Pass -race to Go tests
  -h, --help        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fast) MODE="fast" ;;
    --changed) MODE="changed" ;;
    --live) MODE="live" ;;
    --only)
      shift
      ONLY_LIST="${1:-}"
      if [[ -z "${ONLY_LIST}" ]]; then
        echo "[verify] ERROR: --only requires a comma-separated list (go,py,swift)" >&2
        exit 2
      fi
      MODE="only"
      ;;
    --skip-tests) SKIP_TESTS=1 ;;
    --race) GO_RACE=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "[verify] ERROR: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

RUN_GO=0
RUN_PY=0
RUN_SWIFT=0

select_targets() {
  if [[ -n "${ONLY_LIST}" ]]; then
    IFS=',' read -r -a parts <<< "${ONLY_LIST}"
    for p in "${parts[@]}"; do
      case "${p}" in
        go|daemon) RUN_GO=1 ;;
        py|python|voice|voice-engine) RUN_PY=1 ;;
        swift|app|macos) RUN_SWIFT=1 ;;
        *)
          echo "[verify] ERROR: unknown target '${p}' (expected go, py, swift)" >&2
          exit 2
          ;;
      esac
    done
    return
  fi

  if [[ "${MODE}" == "changed" ]]; then
    local changed=""
    if git -C "${REPO_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      changed="$(git -C "${REPO_ROOT}" status --porcelain | awk '{print $NF}')"
    fi
    if [[ -z "${changed}" ]]; then
      echo "[verify] No uncommitted changes detected; falling back to all targets (--fast)."
      RUN_GO=1; RUN_PY=1; RUN_SWIFT=1
      return
    fi
    while IFS= read -r f; do
      [[ -z "${f}" ]] && continue
      case "${f}" in
        daemon/*) RUN_GO=1 ;;
        voice-engine/*) RUN_PY=1 ;;
        app/*) RUN_SWIFT=1 ;;
      esac
    done <<< "${changed}"
    if [[ "${RUN_GO}" -eq 0 && "${RUN_PY}" -eq 0 && "${RUN_SWIFT}" -eq 0 ]]; then
      echo "[verify] Changed files are outside daemon/voice-engine/app; skipping unit tests."
    fi
    return
  fi

  RUN_GO=1; RUN_PY=1; RUN_SWIFT=1
}

resolve_python() {
  local candidates=(
    "${REPO_ROOT}/voice-engine/.venv/bin/python"
    "${HOME}/Library/Application Support/AgyPet/runtime/venv/bin/python"
  )
  local c
  for c in "${candidates[@]}"; do
    if [[ -x "${c}" ]]; then
      printf '%s' "${c}"
      return 0
    fi
  done
  command -v python3 || return 1
}

run_go_tests() {
  local go_bin
  go_bin="$(command -v go || true)"
  if [[ -z "${go_bin}" ]]; then
    echo "[verify:go] ERROR: 'go' not found in PATH=${PATH}"
    return 1
  fi
  local flags=(-count=1)
  if [[ "${GO_RACE}" -eq 1 ]]; then
    flags+=(-race)
  fi
  (cd "${REPO_ROOT}/daemon" && "${go_bin}" test "${flags[@]}" ./...)
}

run_py_tests() {
  local py_bin
  py_bin="$(resolve_python || true)"
  if [[ -z "${py_bin}" ]]; then
    echo "[verify:py] ERROR: python runtime not found"
    return 1
  fi
  (cd "${REPO_ROOT}/voice-engine" && "${py_bin}" -m unittest discover -s . -p 'test_*.py')
}

run_swift_tests() {
  if pgrep -f 'swift-build|swift-test|swiftpm' >/dev/null 2>&1; then
    echo "[verify:swift] Another SwiftPM process is running; waiting briefly..."
    local waited=0
    while pgrep -f 'swift-build|swift-test|swiftpm' >/dev/null 2>&1 && [[ "${waited}" -lt 30 ]]; do
      sleep 1
      waited=$((waited + 1))
    done
  fi
  (cd "${REPO_ROOT}/app" && swift test --disable-sandbox)
}

run_unit_tests_parallel() {
  local log_dir
  log_dir="$(mktemp -d "${TMPDIR%/}/agy-pet-verify.XXXXXX")"
  trap 'rm -rf "${log_dir}"' RETURN

  local pids=()
  local names=()
  local t_start
  t_start="$(date +%s)"

  if [[ "${RUN_GO}" -eq 1 ]]; then
    echo "[verify] Starting Go tests..."
    (run_go_tests >"${log_dir}/go.log" 2>&1) &
    pids+=($!); names+=("go")
  fi
  if [[ "${RUN_PY}" -eq 1 ]]; then
    echo "[verify] Starting Python tests..."
    (run_py_tests >"${log_dir}/py.log" 2>&1) &
    pids+=($!); names+=("py")
  fi
  if [[ "${RUN_SWIFT}" -eq 1 ]]; then
    echo "[verify] Starting Swift tests..."
    (run_swift_tests >"${log_dir}/swift.log" 2>&1) &
    pids+=($!); names+=("swift")
  fi

  if [[ "${#pids[@]}" -eq 0 ]]; then
    return 0
  fi

  local failed=0
  local i
  for i in "${!pids[@]}"; do
    local name="${names[$i]}"
    local pid="${pids[$i]}"
    local summary=""
    if wait "${pid}"; then
      if [[ "${name}" == "swift" ]]; then
        summary="$(grep -E 'Executed [0-9]+ tests' "${log_dir}/${name}.log" | tail -n 1 | sed 's/^[[:space:]]*//')"
      fi
      if [[ -z "${summary}" ]]; then
        summary="$(tail -n 3 "${log_dir}/${name}.log" | tr '\n' ' ' | sed 's/  */ /g')"
      fi
      echo "[verify:${name}] PASS — ${summary}"
    else
      failed=1
      echo "[verify:${name}] FAIL:"
      cat "${log_dir}/${name}.log"
    fi
  done

  local elapsed=$(( $(date +%s) - t_start ))
  echo "[verify] Unit test phase finished in ${elapsed}s."
  return "${failed}"
}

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

run_live_smoke() {
  if [[ -z "${AGY_PET_ASSETS_DIR:-}" && -d "${REPO_ROOT}/../agy-pet-studio" ]]; then
    export AGY_PET_ASSETS_DIR="$(cd "${REPO_ROOT}/../agy-pet-studio" && pwd)"
  elif [[ -z "${AGY_PET_ASSETS_DIR:-}" && -d "${REPO_ROOT}/../../agy-pet-studio" ]]; then
    export AGY_PET_ASSETS_DIR="$(cd "${REPO_ROOT}/../../agy-pet-studio" && pwd)"
  fi

  echo "[verify:live] Building Go daemon..."
  (cd "${REPO_ROOT}/daemon" && go build -o bin/agy-petd ./cmd/agy-petd)

  echo "[verify:live] Building macOS AgyPet.app bundle..."
  (cd "${REPO_ROOT}/app" && ./bundle.sh)

  echo "[verify:live] Restarting daemon + AgyPet.app..."
  "${REPO_ROOT}/scripts/stop.sh"
  "${REPO_ROOT}/scripts/start.sh"

  echo "[verify:live] Positive check: GET /api/health..."
  local health_code health_body
  health_body="$(curl -sS --max-time 3 -w $'\n%{http_code}' "http://127.0.0.1:17388/api/health")"
  health_code="$(printf '%s\n' "${health_body}" | tail -n 1)"
  health_body="$(printf '%s\n' "${health_body}" | sed '$d')"
  if [[ "${health_code}" != "200" ]]; then
    echo "[verify:live] FAIL positive check: expected HTTP 200, got ${health_code}: ${health_body}" >&2
    return 1
  fi
  echo "[verify:live] PASS positive check (HTTP 200): ${health_body}"

  echo "[verify:live] Negative check (a): unauthenticated POST /api/config -> HTTP 401..."
  local unauth_code
  unauth_code="$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    -d '{}' \
    "http://127.0.0.1:17388/api/config")"
  if [[ "${unauth_code}" != "401" ]]; then
    echo "[verify:live] FAIL negative check (a): expected HTTP 401 for unauthenticated POST /api/config, got HTTP ${unauth_code}" >&2
    return 1
  fi
  echo "[verify:live] PASS negative check (a) (explicit HTTP 401)."

  echo "[verify:live] Negative check (b): authenticated POST /api/config with malformed JSON -> HTTP 400..."
  local auth_token auth_safe bad_json_code
  auth_token="$(read_auth_token || true)"
  if [[ -z "${auth_token}" ]]; then
    echo "[verify:live] FAIL negative check (b): auth.token not found (checked AGY_PET_AUTH_TOKEN_PATH / AGY_PET_DATA_DIR / ~/.config/agy-pet/auth.token)" >&2
    return 1
  fi
  auth_safe="$(escape_curl_cfg "${auth_token}")"
  bad_json_code="$(printf 'header = "Authorization: Bearer %s"\n' "${auth_safe}" | curl -sS --max-time 3 -o /dev/null -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' \
    -K - \
    -d '{invalid-json' \
    "http://127.0.0.1:17388/api/config")"
  if [[ "${bad_json_code}" != "400" ]]; then
    echo "[verify:live] FAIL negative check (b): expected HTTP 400 for malformed JSON payload, got HTTP ${bad_json_code}" >&2
    return 1
  fi
  echo "[verify:live] PASS negative check (b) (explicit HTTP 400)."
}

select_targets

if [[ "${SKIP_TESTS}" -eq 0 ]]; then
  run_unit_tests_parallel
fi

if [[ "${MODE}" == "live" ]]; then
  run_live_smoke
fi

echo "[verify] ALL CHECKS PASSED (mode=${MODE})."
