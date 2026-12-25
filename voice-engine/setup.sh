#!/usr/bin/env bash
set -euo pipefail

# AGY-Pet Voice Engine setup script
# Creates an isolated Python 3.12 virtual environment via `uv`, installs
# dependencies, and optionally downloads the local Kokoro v1.1 multilingual
# Chinese/English neural TTS model (~147MB int8 or ~330MB fp32).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${SCRIPT_DIR}/.venv"
MODELS_DIR="${SCRIPT_DIR}/models"

UV_BIN="${UV_BIN:-$(command -v uv || true)}"
if [[ -z "${UV_BIN}" && -x "${HOME}/.local/bin/uv" ]]; then
  UV_BIN="${HOME}/.local/bin/uv"
fi

PYTHON_BIN="${PYTHON_BIN:-}"
if [[ -z "${PYTHON_BIN}" ]]; then
  if [[ -x "/opt/homebrew/bin/python3.12" ]]; then
    PYTHON_BIN="/opt/homebrew/bin/python3.12"
  elif command -v python3.12 >/dev/null 2>&1; then
    PYTHON_BIN="$(command -v python3.12)"
  else
    PYTHON_BIN="3.12"
  fi
fi

DOWNLOAD_MODEL=1
MODEL_VARIANT="int8" # int8 (~147MB) or fp32 (~330MB)
INSTALL_MLX=0
INSTALL_STT=0

usage() {
  cat <<'EOF'
Usage: ./setup.sh [options]

Options:
  --no-model           Skip downloading the Kokoro v1.1 neural TTS model (uses macOS `say` fallback)
  --fp32               Download full fp32 Kokoro v1.1 model (~330MB) instead of int8 (~147MB)
  --with-mlx           Also install `mlx-audio` and download Qwen3-TTS-12Hz-1.7B-Base-6bit (~1.7GB, voice-locked ICL, recommended for Apple Silicon)
  --with-stt           Also download mlx-community/Qwen3-ASR-0.6B-8bit (~700MB) for local high-accuracy ZH+EN speech recognition
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-model)
      DOWNLOAD_MODEL=0
      shift
      ;;
    --fp32)
      MODEL_VARIANT="fp32"
      shift
      ;;
    --with-mlx)
      INSTALL_MLX=1
      shift
      ;;
    --with-stt)
      INSTALL_STT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[voice-engine] Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "${UV_BIN}" ]]; then
  echo "[voice-engine] Error: uv not found. Install uv first: https://docs.astral.sh/uv/" >&2
  exit 1
fi

echo "[voice-engine] Creating Python 3.12 virtualenv at ${VENV_DIR}..."
"${UV_BIN}" venv --python "${PYTHON_BIN}" "${VENV_DIR}"

echo "[voice-engine] Installing core dependencies from pyproject.toml..."
"${UV_BIN}" pip install --python "${VENV_DIR}/bin/python" -r "${SCRIPT_DIR}/pyproject.toml"

if [[ "${INSTALL_MLX}" -eq 1 || "${INSTALL_STT}" -eq 1 ]]; then
  echo "[voice-engine] Installing MLX-Audio dependencies..."
  "${UV_BIN}" pip install --python "${VENV_DIR}/bin/python" mlx-audio
fi

if [[ "${INSTALL_MLX}" -eq 1 && "${DOWNLOAD_MODEL}" -eq 1 ]]; then
  QWEN_BASE_DIR="${MODELS_DIR}/qwen3-tts-base"
  if [[ -d "${QWEN_BASE_DIR}" && -f "${QWEN_BASE_DIR}/config.json" ]]; then
    echo "[voice-engine] Qwen3-TTS Base MLX model already present at ${QWEN_BASE_DIR}"
  else
    echo "[voice-engine] Downloading mlx-community/Qwen3-TTS-12Hz-1.7B-Base-6bit (~1.7GB, voice-locked ICL)..."
    "${VENV_DIR}/bin/python" -c "import sys; from huggingface_hub import snapshot_download; snapshot_download('mlx-community/Qwen3-TTS-12Hz-1.7B-Base-6bit', local_dir=sys.argv[1])" "${QWEN_BASE_DIR}"
  fi
fi

if [[ "${INSTALL_STT}" -eq 1 ]]; then
  STT_DIR="${MODELS_DIR}/qwen3-asr-0.6b-8bit"
  if [[ -d "${STT_DIR}" && -f "${STT_DIR}/config.json" ]]; then
    echo "[voice-engine] Qwen3-ASR-0.6B-8bit model already present at ${STT_DIR}"
  else
    echo "[voice-engine] Downloading mlx-community/Qwen3-ASR-0.6B-8bit (~700MB)..."
    "${VENV_DIR}/bin/python" -c "import sys; from huggingface_hub import snapshot_download; snapshot_download('mlx-community/Qwen3-ASR-0.6B-8bit', local_dir=sys.argv[1])" "${STT_DIR}"
  fi
fi

if [[ "${DOWNLOAD_MODEL}" -eq 1 ]]; then
  mkdir -p "${MODELS_DIR}"
  if [[ "${MODEL_VARIANT}" == "fp32" ]]; then
    MODEL_NAME="kokoro-multi-lang-v1_1"
  else
    MODEL_NAME="kokoro-int8-multi-lang-v1_1"
  fi
  TARGET_DIR="${MODELS_DIR}/${MODEL_NAME}"
  ARCHIVE_PATH="${MODELS_DIR}/${MODEL_NAME}.tar.bz2"
  MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/${MODEL_NAME}.tar.bz2"

  if [[ -d "${TARGET_DIR}" && ( -f "${TARGET_DIR}/model.onnx" || -f "${TARGET_DIR}/model.int8.onnx" ) ]]; then
    echo "[voice-engine] Neural model already present at ${TARGET_DIR}"
  else
    echo "[voice-engine] Downloading ${MODEL_NAME} from ${MODEL_URL}..."
    curl -fL --retry 3 -o "${ARCHIVE_PATH}" "${MODEL_URL}"
    echo "[voice-engine] Extracting ${MODEL_NAME}..."
    tar -xjf "${ARCHIVE_PATH}" -C "${MODELS_DIR}"
    rm -f "${ARCHIVE_PATH}"
    echo "[voice-engine] Neural model ready at ${TARGET_DIR}"
  fi
else
  echo "[voice-engine] Skipping neural model download (macOS 'say' moe fallback remains available)."
fi

# Optional CPU Neural VAD (TEN-VAD, ~324KB) + Speaker Verification (CAM++, ~27MB) models.
# Non-fatal if offline; voice-engine degrades gracefully when absent.
if [[ "${DOWNLOAD_MODEL}" -eq 1 || "${INSTALL_STT}" -eq 1 ]]; then
  mkdir -p "${MODELS_DIR}"

  download_optional_onnx() {
    local name="$1"
    local url="$2"
    local dest="${MODELS_DIR}/${name}"
    local tmp_dest="${dest}.tmp"
    if [[ -s "${dest}" ]]; then
      echo "[voice-engine] Optional model already present at ${dest}"
      return 0
    fi
    echo "[voice-engine] Downloading ${name}..."
    if curl -fL --retry 3 --connect-timeout 10 -o "${tmp_dest}" "${url}"; then
      mv -f "${tmp_dest}" "${dest}"
      echo "[voice-engine] Ready: ${dest}"
    else
      rm -f "${tmp_dest}"
      echo "[voice-engine] Warning: failed to download ${name} (offline or unreachable); continuing without it." >&2
    fi
  }

  download_optional_onnx \
    "ten-vad.onnx" \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/ten-vad.onnx"
  download_optional_onnx \
    "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx" \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
fi

echo "[voice-engine] Setup complete! Run smoke test with:"
echo "  ${VENV_DIR}/bin/python ${SCRIPT_DIR}/test_smoke.py"
