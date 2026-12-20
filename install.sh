#!/usr/bin/env bash
# AGY-Pet One-Click Installer for macOS
#
# Remote one-liner:
#   curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash
#
# Local repo install:
#   ./install.sh [options]

set -euo pipefail

REPO_URL="${AGY_PET_REPO_URL:-https://github.com/pengzuhao/agy-pet.git}"
DEFAULT_INSTALL_DIR="${AGY_PET_HOME:-$HOME/.agy-pet}"
BIN_DIR="${AGY_PET_BIN_DIR:-$HOME/.local/bin}"

VOICE_MODE="auto" # auto | mlx | lite | none | skip
WITH_STT="auto"   # auto | yes | no
INSTALL_HOOKS=1
START_AFTER=1
INSTALL_DIR=""

usage() {
  cat <<'EOF'
AGY-Pet 一键安装脚本 (macOS)

用法:
  curl -fsSL https://raw.githubusercontent.com/pengzuhao/agy-pet/main/install.sh | bash
  ./install.sh [选项]

选项:
  --dir <path>         指定安装目录（远程安装默认 ~/.agy-pet；仓库内运行默认当前仓库）
  --voice <mode>       本地语音模型模式:
                         auto  Apple Silicon 安装 MLX Qwen3-TTS (声纹锁定) + Kokoro，Intel 安装 Kokoro（默认）
                         mlx   强制安装 Apple Silicon MLX Qwen3-TTS (~1.7GB) + Kokoro
                         lite  轻量模式：仅下载 Kokoro v1.1-zh int8 (~147MB)
                         none  零模型下载，仅使用 macOS 系统 say 兜底
                         skip  跳过 voice-engine 环境初始化（已配置过时用于快速重装/更新）
  --with-stt           同时下载本地 Qwen3-ASR-0.6B-8bit (~700MB) 高精度中英语音识别（Apple Silicon 默认开启）
  --no-stt             跳过本地 Qwen3-ASR 模型下载（仅使用 macOS SFSpeechRecognizer）
  --no-hooks           不自动写入 ~/.gemini/config/hooks.json
  --no-start           安装完成后不自动启动桌宠
  -h, --help           显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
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

# 1. OS & Architecture Check
if [[ "$(uname -s)" != "Darwin" ]]; then
  fail "AGY-Pet 仅支持 macOS 13+（当前系统: $(uname -s)）。"
fi

ARCH="$(uname -m)"
info "检测到 macOS (${ARCH})"

# 2. Check / Install Prerequisites
if ! xcode-select -p >/dev/null 2>&1; then
  fail "未检测到 Xcode Command Line Tools（需要 Swift 编译器）。请先运行:\n  xcode-select --install\n安装完成后重新运行本脚本。"
fi

if ! command -v git >/dev/null 2>&1; then
  fail "未检测到 git，请先安装 Xcode Command Line Tools 或 Homebrew git。"
fi

BREW_BIN=""
if command -v brew >/dev/null 2>&1; then
  BREW_BIN="$(command -v brew)"
elif [[ -x "/opt/homebrew/bin/brew" ]]; then
  BREW_BIN="/opt/homebrew/bin/brew"
elif [[ -x "/usr/local/bin/brew" ]]; then
  BREW_BIN="/usr/local/bin/brew"
fi

if ! command -v go >/dev/null 2>&1; then
  if [[ -n "${BREW_BIN}" ]]; then
    info "未检测到 Go，正在通过 Homebrew 自动安装 go..."
    "${BREW_BIN}" install go
  else
    fail "未检测到 Go (需要 Go 1.24+)。请先安装: https://go.dev/dl/ 或 brew install go"
  fi
fi

UV_BIN="$(command -v uv || true)"
if [[ -z "${UV_BIN}" && -x "${HOME}/.local/bin/uv" ]]; then
  UV_BIN="${HOME}/.local/bin/uv"
fi
if [[ "${VOICE_MODE}" != "skip" && -z "${UV_BIN}" ]]; then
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

# 3. Resolve Target Repository Directory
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
  info "正在克隆 AGY-Pet 仓库到 ${REPO_ROOT}（含 6 角色 97 条透明动作视频，首次约 150MB）..."
  mkdir -p "$(dirname "${REPO_ROOT}")"
  git clone --depth 1 "${REPO_URL}" "${REPO_ROOT}"
fi

# 4. Initialize Local Voice Engine
case "${VOICE_MODE}" in
  auto)
    if [[ "${ARCH}" == "arm64" ]]; then
      RESOLVED_VOICE="mlx"
    else
      RESOLVED_VOICE="lite"
    fi
    ;;
  mlx|lite|none|skip)
    RESOLVED_VOICE="${VOICE_MODE}"
    ;;
  *)
    fail "无效的 --voice 参数: ${VOICE_MODE}（支持 auto|mlx|lite|none|skip）"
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

# 5. Build Go Daemon & Native macOS App
info "编译 Go 守护进程 (daemon/bin/agy-petd)..."
(cd "${REPO_ROOT}/daemon" && go build -o bin/agy-petd ./cmd/agy-petd)

info "编译并打包原生 macOS 客户端 (app/dist/AgyPet.app)..."
(cd "${REPO_ROOT}/app" && ./bundle.sh)

# 6. Install Convenience CLI (`agy-pet`)
mkdir -p "${BIN_DIR}"
CLI_PATH="${BIN_DIR}/agy-pet"
ESCAPED_REPO_ROOT="$(printf '%q' "${REPO_ROOT}")"
{
  printf '#!/usr/bin/env bash\nset -euo pipefail\nREPO_ROOT=%s\n' "${ESCAPED_REPO_ROOT}"
  cat <<'EOF'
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
  update)
    "${REPO_ROOT}/scripts/stop.sh" || true
    git -C "${REPO_ROOT}" pull --ff-only
    exec "${REPO_ROOT}/install.sh" --voice skip "$@"
    ;;
  uninstall) exec "${REPO_ROOT}/scripts/uninstall.sh" "$@" ;;
  *)
    echo "Usage: agy-pet {start|stop|restart|status|hooks|update|uninstall}" >&2
    exit 2
    ;;
esac
EOF
} >"${CLI_PATH}"
chmod +x "${CLI_PATH}"
info "已安装快捷命令: ${CLI_PATH}"

# 7. Install Antigravity Hooks (Safe Merge + Backup)
if [[ "${INSTALL_HOOKS}" -eq 1 ]]; then
  info "安全挂载 Antigravity Hooks (~/.gemini/config/hooks.json)..."
  "${REPO_ROOT}/scripts/install-hooks.sh"
fi

# 8. Launch AGY-Pet
if [[ "${START_AFTER}" -eq 1 ]]; then
  info "启动 AGY-Pet 桌面伴侣..."
  "${REPO_ROOT}/scripts/stop.sh" >/dev/null 2>&1 || true
  "${REPO_ROOT}/scripts/start.sh"
fi

echo ""
info "🎉 AGY-Pet 安装完成！"
echo "  安装目录 : ${REPO_ROOT}"
echo "  快捷命令 : ${CLI_PATH} {start|stop|restart|status|update|uninstall}"
if [[ ":${PATH}:" != *":${BIN_DIR}:"* ]]; then
  echo "  提示     : 如需全局直接使用 agy-pet 命令，请把 ${BIN_DIR} 加入 PATH:"
  echo "             export PATH=\"${BIN_DIR}:\$PATH\""
fi
echo "  侧边栏直连: 如需语音直发 Antigravity 侧边栏会话，请在 Antigravity 对话内执行一次 agy-pet start"
