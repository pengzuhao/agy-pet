#!/usr/bin/env bash
# AGY Pet One-Click Installer for macOS
#
# Default behavior: downloads the latest prebuilt standalone AgyPet.app.zip
# (which bundles agy-petd + default flagship pack gemini-chan) from GitHub Releases first,
# and falls back cleanly to a source build if no Release is published yet or
# when --from-source is passed.
#
# Remote one-liner:
#   curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --lite
#
# Local repo install:
#   ./install.sh [options]

set -euo pipefail

RELEASE_REPO="${AGY_PET_RELEASE_REPO:-pengzuhao/agy-pet}"
RELEASE_VERSION="${AGY_PET_VERSION:-latest}"
REPO_URL="${AGY_PET_REPO_URL:-https://github.com/${RELEASE_REPO}.git}"
DEFAULT_INSTALL_DIR="${AGY_PET_HOME:-$HOME/.agy-pet}"
BIN_DIR="${AGY_PET_BIN_DIR:-$HOME/.local/bin}"

INSTALL_EDITION="full" # full | lite (no-chat minimal edition)
VOICE_MODE="auto"      # auto | mlx | lite | none | skip
WITH_STT="auto"        # auto | yes | no
INSTALL_HOOKS=1
START_AFTER=1
FROM_SOURCE=0
INSTALL_DIR=""

usage() {
  cat <<'EOF'
AGY Pet 一键安装脚本 (macOS)

用法:
  # 默认安装（优先下载预编译独立版 AgyPet.app，无 Release 时自动回退源码编译）
  curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash

  # 极简非聊天版（免装 Python/uv/语音模型，仅保留展示、互动、任务播报与多 Agent 联动）
  curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- --lite

  # 强制从源码编译安装
  ./install.sh --from-source [选项]

选项:
  --edition <type>     安装版本:
                         full  全量版（默认）：含 voice-engine 与本地语音模型，默认以「超级模式」启动
                         lite  非聊天版：不下载 voice-engine / 模型 / 声音素材（免装 uv/Python），默认以「极简模式」启动
  --lite, --no-chat    等同于 --edition lite
  --from-source        跳过预编译 GitHub Release，强制从源码编译构建
  --version <tag>      指定要下载的 GitHub Release 版本（默认 latest，如 v0.2.1）
  --dir <path>         指定源码安装目录（默认 ~/.agy-pet；仓库内运行默认当前仓库）
  --voice <mode>       全量版语音模型模式 (auto|mlx|lite|none|skip)
  --with-stt           下载本地 Qwen3-ASR-0.6B-8bit (~700MB) 高精度中英语音识别（Apple Silicon 全量版默认开启）
  --no-stt             跳过本地 Qwen3-ASR 模型下载
  --no-hooks           不自动写入 ~/.gemini/config/hooks.json
  --no-start           安装完成后不自动启动桌宠
  -h, --help           显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --edition)
      shift
      [[ $# -gt 0 ]] || { echo "[agy-pet] 错误: --edition 需要参数 (full|lite)" >&2; exit 2; }
      INSTALL_EDITION="$1"
      ;;
    --lite|--no-chat)
      INSTALL_EDITION="lite"
      ;;
    --from-source)
      FROM_SOURCE=1
      ;;
    --version)
      shift
      [[ $# -gt 0 ]] || { echo "[agy-pet] 错误: --version 需要版本标签 (如 v0.2.1)" >&2; exit 2; }
      RELEASE_VERSION="$1"
      ;;
    --dir)
      shift
      [[ $# -gt 0 ]] || { echo "[agy-pet] 错误: --dir 需要指定路径" >&2; exit 2; }
      INSTALL_DIR="$1"
      ;;
    --voice)
      shift
      [[ $# -gt 0 ]] || { echo "[agy-pet] 错误: --voice 需要参数 (auto|mlx|lite|none|skip)" >&2; exit 2; }
      VOICE_MODE="$1"
      ;;
    --with-stt)
      WITH_STT="yes"
      ;;
    --no-stt)
      WITH_STT="no"
      ;;
    --no-hooks)
      INSTALL_HOOKS=0
      ;;
    --no-start)
      START_AFTER=0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[agy-pet] 未知参数: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

info() { printf '\033[1;35m[agy-pet]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[agy-pet]\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31m[agy-pet]\033[0m %s\n' "$*" >&2; exit 1; }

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

# 1. OS & Architecture Check
if [[ "$(uname -s)" != "Darwin" ]]; then
  fail "AGY Pet 仅支持 macOS 13+（当前系统: $(uname -s)）。"
fi

ARCH="$(uname -m)"
if [[ "${INSTALL_EDITION}" != "full" && "${INSTALL_EDITION}" != "lite" ]]; then
  fail "无效的 --edition 参数: ${INSTALL_EDITION}（仅支持 full | lite）"
fi

case "${VOICE_MODE}" in
  auto|mlx|lite|none|skip) ;;
  *) fail "无效的 --voice 参数: ${VOICE_MODE}（支持 auto|mlx|lite|none|skip）" ;;
esac

if [[ "${INSTALL_EDITION}" == "lite" ]]; then
  VOICE_MODE="skip"
  WITH_STT="no"
  info "检测到 macOS (${ARCH}) · 安装版本: 非聊天极简版 (lite，不含 voice-engine/模型/声音素材)"
else
  info "检测到 macOS (${ARCH}) · 安装版本: 全量版 (full，含 voice-engine 及本地模型)"
fi

TARGET_RUNTIME_MODE="super"
if [[ "${INSTALL_EDITION}" == "lite" ]]; then
  TARGET_RUNTIME_MODE="minimal"
fi

BREW_BIN=""
if command -v brew >/dev/null 2>&1; then
  BREW_BIN="$(command -v brew)"
elif [[ -x "/opt/homebrew/bin/brew" ]]; then
  BREW_BIN="/opt/homebrew/bin/brew"
elif [[ -x "/usr/local/bin/brew" ]]; then
  BREW_BIN="/usr/local/bin/brew"
fi

resolve_voice_settings() {
  case "${VOICE_MODE}" in
    auto)
      if [[ "${ARCH}" == "arm64" ]]; then
        RESOLVED_VOICE="mlx"
      else
        RESOLVED_VOICE="lite"
      fi
      ;;
    *)
      RESOLVED_VOICE="${VOICE_MODE}"
      ;;
  esac

  if [[ "${WITH_STT}" == "auto" ]]; then
    if [[ "${ARCH}" == "arm64" && "${RESOLVED_VOICE}" == "mlx" ]]; then
      RESOLVED_STT="yes"
    else
      RESOLVED_STT="no"
    fi
  else
    RESOLVED_STT="${WITH_STT}"
  fi
}

ensure_uv() {
  UV_BIN="$(command -v uv || true)"
  if [[ -z "${UV_BIN}" && -x "${HOME}/.local/bin/uv" ]]; then
    UV_BIN="${HOME}/.local/bin/uv"
  fi
  if [[ -z "${UV_BIN}" ]]; then
    if [[ -n "${BREW_BIN}" ]]; then
      info "未检测到 uv，正在通过 Homebrew 自动安装 uv..."
      "${BREW_BIN}" install uv
      UV_BIN="$(command -v uv || true)"
    else
      info "未检测到 uv，正在通过官方脚本安装 uv..."
      curl -LsSf https://astral.sh/uv/install.sh | sh
      UV_BIN="${HOME}/.local/bin/uv"
    fi
  fi
}

install_standalone_cli() {
  local app_path="$1"
  local daemon_bin="$2"
  mkdir -p "${BIN_DIR}"
  local cli_path="${BIN_DIR}/agy-pet"
  local esc_app esc_bin
  esc_app="$(printf '%q' "${app_path}")"
  esc_bin="$(printf '%q' "${daemon_bin}")"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\nAPP_BUNDLE=%s\nDAEMON_BIN=%s\n' "${esc_app}" "${esc_bin}"
    cat <<'EOF'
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

CMD="${1:-start}"
shift || true
case "${CMD}" in
  start)
    open "${APP_BUNDLE}"
    ;;
  stop)
    curl -fsS --max-time 2 -X POST "http://127.0.0.1:17389/shutdown" >/dev/null 2>&1 || true
    osascript -e 'tell application "AgyPet" to quit' >/dev/null 2>&1 || true
    pkill -x "AgyPetApp" 2>/dev/null || true
    pkill -x "agy-petd" 2>/dev/null || true
    ;;
  restart)
    "$0" stop || true
    sleep 0.5
    exec "$0" start "$@"
    ;;
  status)
    curl -fsS --max-time 2 "http://127.0.0.1:17388/api/health" 2>/dev/null || echo '{"ok":false,"running":false}'
    echo ""
    ;;
  hooks)
    exec "${DAEMON_BIN}" install-agent --agent agy "$@"
    ;;
  mode)
    MODE_ARG="${1:-}"
    if [[ "${MODE_ARG}" != "minimal" && "${MODE_ARG}" != "super" && "${MODE_ARG}" != "eco" ]]; then
      echo "Usage: agy-pet mode {super|minimal|eco}" >&2
      exit 2
    fi
    AUTH_TOKEN="$(read_auth_token || true)"
    if [[ -n "${AUTH_TOKEN}" ]]; then
      AUTH_SAFE="$(escape_curl_cfg "${AUTH_TOKEN}")"
      if ! printf 'header = "Authorization: Bearer %s"\n' "${AUTH_SAFE}" | curl -fsS -X POST "http://127.0.0.1:17388/api/config" -H 'Content-Type: application/json' -K - -d "{\"runtimeMode\":\"${MODE_ARG}\"}"; then
        echo "[agy-pet] WARNING: 切换运行模式 (${MODE_ARG}) 失败，请检查 agy-petd 状态与 auth.token" >&2
        exit 1
      fi
    else
      if ! curl -fsS -X POST "http://127.0.0.1:17388/api/config" -H 'Content-Type: application/json' -d "{\"runtimeMode\":\"${MODE_ARG}\"}"; then
        echo "[agy-pet] WARNING: 未读取到 auth.token，切换运行模式 (${MODE_ARG}) 失败" >&2
        exit 1
      fi
    fi
    echo ""
    ;;
  update)
    exec bash -c 'curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash -s -- "$@"' -- "$@"
    ;;
  uninstall)
    "$0" stop || true
    rm -rf "${APP_BUNDLE}" "${HOME}/.local/bin/agy-pet"
    echo "[agy-pet] Removed ${APP_BUNDLE} and ~/.local/bin/agy-pet"
    ;;
  *)
    echo "Usage: agy-pet {start|stop|restart|status|mode|hooks|update|uninstall}" >&2
    exit 2
    ;;
esac
EOF
  } >"${cli_path}"
  chmod +x "${cli_path}"
  info "已安装快捷命令: ${cli_path}"
}

compute_file_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print tolower($1)}'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print tolower($1)}'
    return 0
  fi
  if command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "${file}" | awk '{print tolower($NF)}'
    return 0
  fi
  return 1
}

lookup_release_sha256() {
  local checksums_file="$1"
  local asset="$2"
  awk -v target="${asset}" '
    {
      h = tolower($1)
      if (h !~ /^[0-9a-f]{64}$/) next
      if (NF == 1) { print h; exit }
      f = $2
      sub(/^\*/, "", f)
      sub(/^\.\//, "", f)
      if (f == target) { print h; exit }
    }
  ' "${checksums_file}"
}

verify_release_asset_sha256() {
  local asset="$1"
  local file_path="$2"
  local checksums_file="$3"
  local base_url="$4"

  local expected_sha=""
  if [[ -n "${checksums_file}" && -s "${checksums_file}" ]]; then
    expected_sha="$(lookup_release_sha256 "${checksums_file}" "${asset}" || true)"
  fi
  if [[ -z "${expected_sha}" ]]; then
    local per_asset_sha="${file_path}.sha256"
    if curl -fsSL --proto '=https' --connect-timeout 10 --max-time 30 -o "${per_asset_sha}" "${base_url}/${asset}.sha256" 2>/dev/null && [[ -s "${per_asset_sha}" ]]; then
      expected_sha="$(lookup_release_sha256 "${per_asset_sha}" "${asset}" || true)"
    fi
    rm -f "${per_asset_sha}" 2>/dev/null || true
  fi
  if [[ ! "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
    warn "拒绝安装 ${asset}：未能获取有效的 SHA256SUMS.txt 校验值 (fail closed)"
    return 1
  fi
  local actual_sha=""
  if ! actual_sha="$(compute_file_sha256 "${file_path}")" || [[ ! "${actual_sha}" =~ ^[0-9a-f]{64}$ ]]; then
    warn "拒绝安装 ${asset}：未找到 sha256sum/shasum/openssl 校验工具 (fail closed)"
    return 1
  fi
  if [[ "${actual_sha}" != "${expected_sha}" ]]; then
    warn "拒绝安装 ${asset}：SHA-256 校验不匹配 (expected=${expected_sha}, got=${actual_sha})"
    return 1
  fi
  info "SHA-256 校验通过: ${asset} (${actual_sha:0:12}…)"
  return 0
}

try_prebuilt_install() {
  if ! command -v curl >/dev/null 2>&1 || ! command -v ditto >/dev/null 2>&1; then
    return 1
  fi

  local primary_base_url
  if [[ "${RELEASE_VERSION}" == "latest" ]]; then
    primary_base_url="https://github.com/${RELEASE_REPO}/releases/latest/download"
  else
    primary_base_url="https://github.com/${RELEASE_REPO}/releases/download/${RELEASE_VERSION}"
  fi

  local base_urls=("${primary_base_url}")
  if [[ -n "${AGY_PET_RELEASE_MIRROR:-}" ]]; then
    local raw_mirrors="${AGY_PET_RELEASE_MIRROR//,/ }"
    local m_url
    for m_url in ${raw_mirrors}; do
      m_url="${m_url%/}"
      if [[ "${m_url}" == https://* ]]; then
        base_urls+=("${m_url}")
      else
        warn "忽略非 HTTPS 镜像地址: ${m_url}"
      fi
    done
  fi

  local tmp_dir
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/agy-pet-release.XXXXXX")"
  local app_zip="${tmp_dir}/AgyPet.app.zip"
  local checksums_file="${tmp_dir}/SHA256SUMS.txt"
  local chosen_base_url=""

  local base_url
  for base_url in "${base_urls[@]}"; do
    rm -f "${app_zip}" "${checksums_file}"
    local app_url="${base_url}/AgyPet.app.zip"
    info "尝试下载预编译独立版 AgyPet.app (${app_url})..."
    if ! curl -fsSL --proto '=https' --connect-timeout 10 --max-time 180 -o "${app_zip}" "${app_url}" 2>/dev/null; then
      continue
    fi
    if [[ ! -s "${app_zip}" ]]; then
      continue
    fi
    # Mandatory SHA-256 verification (fail closed — never install unverified archives)
    curl -fsSL --proto '=https' --connect-timeout 10 --max-time 30 -o "${checksums_file}" "${base_url}/SHA256SUMS.txt" 2>/dev/null || rm -f "${checksums_file}"
    if verify_release_asset_sha256 "AgyPet.app.zip" "${app_zip}" "${checksums_file}" "${base_url}"; then
      chosen_base_url="${base_url}"
      break
    fi
  done

  if [[ -z "${chosen_base_url}" || ! -s "${app_zip}" ]]; then
    rm -rf "${tmp_dir}"
    return 1
  fi

  local unpack_dir="${tmp_dir}/unpacked"
  mkdir -p "${unpack_dir}"
  if ! ditto -xk "${app_zip}" "${unpack_dir}" 2>/dev/null || [[ ! -d "${unpack_dir}/AgyPet.app" ]]; then
    rm -rf "${tmp_dir}"
    return 1
  fi

  local target_apps_dir="/Applications"
  if [[ ! -w "${target_apps_dir}" ]]; then
    target_apps_dir="${HOME}/Applications"
    mkdir -p "${target_apps_dir}"
  fi

  local installed_app="${target_apps_dir}/AgyPet.app"
  osascript -e 'tell application "AgyPet" to quit' >/dev/null 2>&1 || true
  rm -rf "${installed_app}"
  ditto "${unpack_dir}/AgyPet.app" "${installed_app}"
  xattr -dr com.apple.quarantine "${installed_app}" 2>/dev/null || true

  # Ensure agy-petd binary is available (prefer embedded helper; fall back to verified release binary)
  local daemon_bin="${installed_app}/Contents/Helpers/agy-petd"
  if [[ ! -x "${daemon_bin}" ]]; then
    local arch_tag="arm64"
    [[ "${ARCH}" == "x86_64" ]] && arch_tag="amd64"
    mkdir -p "${installed_app}/Contents/Helpers"
    local d_asset d_tmp
    for d_asset in "agy-petd-darwin-${arch_tag}" "agy-petd-darwin-universal"; do
      d_tmp="${tmp_dir}/${d_asset}"
      if curl -fsSL --proto '=https' --connect-timeout 10 --max-time 120 -o "${d_tmp}" "${chosen_base_url}/${d_asset}" 2>/dev/null && [[ -s "${d_tmp}" ]]; then
        if verify_release_asset_sha256 "${d_asset}" "${d_tmp}" "${checksums_file}" "${chosen_base_url}"; then
          mv -f "${d_tmp}" "${daemon_bin}"
          chmod 0755 "${daemon_bin}"
          break
        fi
        rm -f "${d_tmp}"
      fi
    done
  fi

  rm -rf "${tmp_dir}"

  if [[ ! -x "${daemon_bin}" ]]; then
    warn "预编译包缺少可执行 agy-petd，回退到源码编译安装..."
    return 1
  fi

  info "已安装独立应用: ${installed_app}"

  # Optional: initialize voice-engine for full edition if user didn't pass --lite / --voice skip
  resolve_voice_settings
  if [[ "${INSTALL_EDITION}" == "full" && "${RESOLVED_VOICE}" != "skip" ]]; then
    local voice_repo="${INSTALL_DIR:-${DEFAULT_INSTALL_DIR}}"
    if [[ ! -x "${voice_repo}/voice-engine/setup.sh" ]]; then
      if command -v git >/dev/null 2>&1; then
        info "正在同步 voice-engine 模块到 ${voice_repo}（用于全量本地离线语音）..."
        mkdir -p "$(dirname "${voice_repo}")"
        if [[ -d "${voice_repo}/.git" ]]; then
          git -C "${voice_repo}" pull --ff-only >/dev/null 2>&1 || true
        else
          git clone --depth 1 --filter=blob:none --no-checkout "${REPO_URL}" "${voice_repo}" >/dev/null 2>&1 || true
          if [[ -d "${voice_repo}/.git" ]]; then
            git -C "${voice_repo}" sparse-checkout init --no-cone
            git -C "${voice_repo}" sparse-checkout set '/voice-engine/'
            git -C "${voice_repo}" checkout >/dev/null 2>&1 || true
          fi
        fi
      fi
    fi
    if [[ -x "${voice_repo}/voice-engine/setup.sh" ]]; then
      ensure_uv
      local setup_args=()
      case "${RESOLVED_VOICE}" in
        mlx)  setup_args+=(--with-mlx) ;;
        lite) ;;
        none) setup_args+=(--no-model) ;;
      esac
      if [[ "${RESOLVED_STT}" == "yes" ]]; then
        setup_args+=(--with-stt)
      fi
      info "初始化本地离线语音引擎 (mode=${RESOLVED_VOICE}, stt=${RESOLVED_STT})..."
      UV_BIN="${UV_BIN}" "${voice_repo}/voice-engine/setup.sh" "${setup_args[@]}"
    else
      warn "未找到 voice-engine/setup.sh，已跳过离线语音模型下载（可随时运行 --from-source 或手动配置）。"
    fi
  fi

  install_standalone_cli "${installed_app}" "${daemon_bin}"

  if [[ "${INSTALL_HOOKS}" -eq 1 ]]; then
    info "安全挂载 Antigravity Hooks..."
    "${daemon_bin}" install-agent --agent agy >/dev/null 2>&1 || warn "自动挂载 Hooks 跳过，可在设置中心 → AI Agent 接入一键配置"
  fi

  if [[ "${START_AFTER}" -eq 1 ]]; then
    info "启动 AGY Pet 桌面伴侣（独立版，运行模式: ${TARGET_RUNTIME_MODE}）..."
    open "${installed_app}"
    if [[ "${TARGET_RUNTIME_MODE}" == "minimal" ]]; then
      local mode_switched=0
      for _ in $(seq 1 20); do
        if curl -fsS --max-time 1 "http://127.0.0.1:17388/api/health" >/dev/null 2>&1; then
          local auth_token=""
          auth_token="$(read_auth_token || true)"
          if [[ -n "${auth_token}" ]]; then
            local auth_safe
            auth_safe="$(escape_curl_cfg "${auth_token}")"
            if printf 'header = "Authorization: Bearer %s"\n' "${auth_safe}" | curl -fsS --max-time 2 -X POST -H 'Content-Type: application/json' \
              -K - -d '{"runtimeMode":"minimal"}' "http://127.0.0.1:17388/api/config" >/dev/null 2>&1; then
              mode_switched=1
            else
              warn "自动切换至极简模式失败（API 返回错误，可能认证未就绪），可稍后运行 agy-pet mode minimal 重试"
            fi
          else
            if curl -fsS --max-time 2 -X POST -H 'Content-Type: application/json' \
              -d '{"runtimeMode":"minimal"}' "http://127.0.0.1:17388/api/config" >/dev/null 2>&1; then
              mode_switched=1
            else
              warn "未读取到 auth.token 且自动切换至极简模式失败，可稍后运行 agy-pet mode minimal 重试"
            fi
          fi
          break
        fi
        sleep 0.25
      done
      if [[ "${mode_switched}" -eq 0 ]] && ! curl -fsS --max-time 1 "http://127.0.0.1:17388/api/health" >/dev/null 2>&1; then
        warn "等待 agy-petd 就绪超时，未能自动切换至极简模式，可稍后运行 agy-pet mode minimal"
      fi
    fi
  fi

  echo ""
  info "🎉 AGY Pet 预编译独立版安装完成！"
  echo "  安装版本 : ${INSTALL_EDITION}（运行模式: ${TARGET_RUNTIME_MODE}）"
  echo "  应用位置 : ${installed_app}"
  echo "  快捷命令 : ${BIN_DIR}/agy-pet {start|stop|restart|status|mode|hooks|update|uninstall}"
  if [[ ":${PATH}:" != *":${BIN_DIR}:"* ]]; then
    echo "  提示     : 如需全局直接使用 agy-pet 命令，请把 ${BIN_DIR} 加入 PATH:"
    echo "             export PATH=\"${BIN_DIR}:\$PATH\""
  fi
  return 0
}

# 2. Try Prebuilt GitHub Release First (unless --from-source is specified)
if [[ "${FROM_SOURCE}" -eq 0 ]]; then
  if try_prebuilt_install; then
    exit 0
  fi
  warn "未找到可用预编译 Release（或下载失败），自动回退到源码编译安装..."
else
  info "已指定 --from-source，跳过预编译下载，直接从源码编译安装..."
fi

# 3. Source Build Prerequisites
if ! xcode-select -p >/dev/null 2>&1; then
  fail "未检测到 Xcode Command Line Tools（需要 Swift 编译器）。请先运行:\n  xcode-select --install\n安装完成后重新运行本脚本。"
fi

if ! command -v git >/dev/null 2>&1; then
  fail "未检测到 git，请先安装 Xcode Command Line Tools 或 Homebrew git。"
fi

if ! command -v go >/dev/null 2>&1; then
  if [[ -n "${BREW_BIN}" ]]; then
    info "未检测到 Go，正在通过 Homebrew 自动安装 go..."
    "${BREW_BIN}" install go
  else
    fail "未检测到 Go (需要 Go 1.24+)。请先安装: https://go.dev/dl/ 或 brew install go"
  fi
fi

resolve_voice_settings
if [[ "${INSTALL_EDITION}" == "full" && "${RESOLVED_VOICE}" != "skip" ]]; then
  ensure_uv
fi

# 4. Resolve Target Repository Directory
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

if [[ -n "${INSTALL_DIR}" ]]; then
  REPO_ROOT="${INSTALL_DIR}"
elif [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/daemon/go.mod" && -f "${SCRIPT_DIR}/app/Package.swift" ]]; then
  REPO_ROOT="${SCRIPT_DIR}"
else
  REPO_ROOT="${DEFAULT_INSTALL_DIR}"
fi

if [[ -d "${REPO_ROOT}/.git" && -f "${REPO_ROOT}/daemon/go.mod" ]]; then
  if [[ "${REPO_ROOT}" == "${SCRIPT_DIR}" ]]; then
    info "使用本地仓库目录: ${REPO_ROOT}"
  else
    info "检测到已安装的仓库: ${REPO_ROOT}，尝试快进更新..."
    if [[ -z "$(git -C "${REPO_ROOT}" status --porcelain)" ]]; then
      git -C "${REPO_ROOT}" pull --ff-only || warn "远端更新跳过，继续使用本地当前版本"
    else
      warn "本地工作区存在未提交改动，跳过 git pull，直接从当前代码构建"
    fi
  fi
else
  mkdir -p "$(dirname "${REPO_ROOT}")"
  if [[ "${INSTALL_EDITION}" == "lite" ]]; then
    info "正在以非聊天极简模式稀疏克隆 AGY Pet 到 ${REPO_ROOT}（跳过 voice-engine、模型与声音素材）..."
    git clone --depth 1 --filter=blob:none --no-checkout "${REPO_URL}" "${REPO_ROOT}"
    git -C "${REPO_ROOT}" sparse-checkout init --no-cone
    git -C "${REPO_ROOT}" sparse-checkout set '/*' '!/voice-engine/'
    git -C "${REPO_ROOT}" checkout
  else
    info "正在克隆 AGY Pet 全量仓库到 ${REPO_ROOT}..."
    git clone --depth 1 "${REPO_URL}" "${REPO_ROOT}"
  fi
fi

# 5. Initialize Local Voice Engine (if enabled)
if [[ "${RESOLVED_VOICE}" != "skip" ]]; then
  SETUP_ARGS=()
  case "${RESOLVED_VOICE}" in
    mlx)  SETUP_ARGS+=(--with-mlx) ;;
    lite) ;;
    none) SETUP_ARGS+=(--no-model) ;;
  esac
  if [[ "${RESOLVED_STT}" == "yes" ]]; then
    SETUP_ARGS+=(--with-stt)
  fi
  info "初始化本地离线语音引擎 (mode=${RESOLVED_VOICE}, stt=${RESOLVED_STT})..."
  UV_BIN="${UV_BIN}" "${REPO_ROOT}/voice-engine/setup.sh" "${SETUP_ARGS[@]}"
else
  info "跳过 voice-engine 初始化 (--voice skip)"
fi

# 6. Build Go Daemon & Native macOS App
if [[ -z "${AGY_PET_ASSETS_DIR:-}" && -d "${REPO_ROOT}/../agy-pet-studio" ]]; then
  export AGY_PET_ASSETS_DIR="$(cd "${REPO_ROOT}/../agy-pet-studio" && pwd)"
  info "检测到本地资源仓库: ${AGY_PET_ASSETS_DIR}"
fi

info "编译 Go 守护进程 (daemon/bin/agy-petd)..."
(cd "${REPO_ROOT}/daemon" && go build -o bin/agy-petd ./cmd/agy-petd)

info "编译并打包原生 macOS 客户端 (app/dist/AgyPet.app)..."
(cd "${REPO_ROOT}/app" && ./bundle.sh)

# 7. Install Convenience CLI (`agy-pet`)
mkdir -p "${BIN_DIR}"
CLI_PATH="${BIN_DIR}/agy-pet"
ESCAPED_REPO_ROOT="$(printf '%q' "${REPO_ROOT}")"
{
  printf '#!/usr/bin/env bash\nset -euo pipefail\nREPO_ROOT=%s\n' "${ESCAPED_REPO_ROOT}"
  cat <<'EOF'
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

CMD="${1:-start}"
shift || true
case "${CMD}" in
  start)     exec "${REPO_ROOT}/scripts/start.sh" "$@" ;;
  stop)      exec "${REPO_ROOT}/scripts/stop.sh" "$@" ;;
  restart)   "${REPO_ROOT}/scripts/stop.sh"; exec "${REPO_ROOT}/scripts/start.sh" "$@" ;;
  status)
    curl -fsS --max-time 2 "http://127.0.0.1:17388/api/health" 2>/dev/null || echo '{"ok":false,"running":false}'
    echo ""
    ;;
  hooks)     exec "${REPO_ROOT}/scripts/install-hooks.sh" "$@" ;;
  mode)
    MODE_ARG="${1:-}"
    if [[ "${MODE_ARG}" != "minimal" && "${MODE_ARG}" != "super" && "${MODE_ARG}" != "eco" ]]; then
      echo "Usage: agy-pet mode {super|minimal|eco}" >&2
      exit 2
    fi
    AUTH_TOKEN="$(read_auth_token || true)"
    if [[ -n "${AUTH_TOKEN}" ]]; then
      AUTH_SAFE="$(escape_curl_cfg "${AUTH_TOKEN}")"
      if ! printf 'header = "Authorization: Bearer %s"\n' "${AUTH_SAFE}" | curl -fsS -X POST "http://127.0.0.1:17388/api/config" -H 'Content-Type: application/json' -K - -d "{\"runtimeMode\":\"${MODE_ARG}\"}"; then
        echo "[agy-pet] WARNING: 切换运行模式 (${MODE_ARG}) 失败，请检查 agy-petd 状态与 auth.token" >&2
        exit 1
      fi
    else
      if ! curl -fsS -X POST "http://127.0.0.1:17388/api/config" -H 'Content-Type: application/json' -d "{\"runtimeMode\":\"${MODE_ARG}\"}"; then
        echo "[agy-pet] WARNING: 未读取到 auth.token，切换运行模式 (${MODE_ARG}) 失败" >&2
        exit 1
      fi
    fi
    echo ""
    ;;
  update)
    "${REPO_ROOT}/scripts/stop.sh" || true
    git -C "${REPO_ROOT}" pull --ff-only
    exec "${REPO_ROOT}/install.sh" --from-source --voice skip "$@"
    ;;
  uninstall) exec "${REPO_ROOT}/scripts/uninstall.sh" "$@" ;;
  *)
    echo "Usage: agy-pet {start|stop|restart|status|mode|hooks|update|uninstall}" >&2
    exit 2
    ;;
esac
EOF
} >"${CLI_PATH}"
chmod +x "${CLI_PATH}"
info "已安装快捷命令: ${CLI_PATH}"

# 8. Install Antigravity Hooks & /pet-connect Skill (Safe Merge + Backup)
if [[ "${INSTALL_HOOKS}" -eq 1 ]]; then
  info "安全挂载 Antigravity Hooks (~/.gemini/config/hooks.json)..."
  "${REPO_ROOT}/scripts/install-hooks.sh"
  mkdir -p "${HOME}/.gemini/config/skills/pet-connect"
  if [[ -f "${REPO_ROOT}/skills/pet-connect/SKILL.md" ]]; then
    cp "${REPO_ROOT}/skills/pet-connect/SKILL.md" "${HOME}/.gemini/config/skills/pet-connect/SKILL.md"
    info "已安装 Antigravity /pet-connect 侧边栏接通指令 (~/.gemini/config/skills/pet-connect/SKILL.md)"
  fi
fi

# 9. Launch AGY Pet
if [[ "${START_AFTER}" -eq 1 ]]; then
  info "启动 AGY Pet 桌面伴侣（运行模式: ${TARGET_RUNTIME_MODE}）..."
  "${REPO_ROOT}/scripts/stop.sh" >/dev/null 2>&1 || true
  "${REPO_ROOT}/scripts/start.sh" --mode "${TARGET_RUNTIME_MODE}"
fi

echo ""
info "🎉 AGY Pet 源码编译安装完成！"
echo "  安装版本 : ${INSTALL_EDITION}（默认运行模式: ${TARGET_RUNTIME_MODE}）"
echo "  安装目录 : ${REPO_ROOT}"
echo "  快捷命令 : ${CLI_PATH} {start|stop|restart|status|mode|hooks|update|uninstall}"
if [[ ":${PATH}:" != *":${BIN_DIR}:"* ]]; then
  echo "  提示     : 如需全局直接使用 agy-pet 命令，请把 ${BIN_DIR} 加入 PATH:"
  echo "             export PATH=\"${BIN_DIR}:\$PATH\""
fi
echo "  侧边栏直连: Hooks/MCP 默认开箱即用；如需语音直发 Antigravity 侧边栏会话，请在左侧 AI 对话框发送 /pet-connect"
