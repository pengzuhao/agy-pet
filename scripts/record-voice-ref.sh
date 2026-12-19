#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT_DIR/.runtime/doubao_ref.wav"
DEVICE=""

usage() {
  cat <<'EOF'
用法:
  ./scripts/record-voice-ref.sh [输出路径]              # 用系统默认麦克风录音，按 Ctrl+C 停止
  ./scripts/record-voice-ref.sh -d <设备名> [输出路径]   # 指定输入设备（如 "BlackHole 2ch" / "Background Music"）
  ./scripts/record-voice-ref.sh --list                  # 列出可用音频输入设备

默认输出: .runtime/doubao_ref.wav (48kHz / mono / 16-bit WAV)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --list)
      ffmpeg -hide_banner -f avfoundation -list_devices true -i "" 2>&1 | sed -n '/AVFoundation audio devices:/,$p' | grep '\[[0-9]\+\]' || true
      exit 0
      ;;
    -d|--device)
      DEVICE="${2:-}"
      shift 2
      ;;
    *)
      OUT="$1"
      shift
      ;;
  esac
done

mkdir -p "$(dirname "$OUT")"

echo "输出文件: $OUT"
if [[ -n "$DEVICE" ]]; then
  echo "输入设备: $DEVICE"
else
  echo "输入设备: 系统默认麦克风"
fi
echo "开始录音 —— 现在让豆包说话，说完按 Ctrl+C 停止..."
echo ""

# 仅在父 shell 捕获 INT（子进程 rec 仍保持默认 SIGINT 行为，按 Ctrl+C 会正常落盘 WAV 头并退出）
trap ':' INT

if [[ -n "$DEVICE" ]]; then
  AUDIODEV="$DEVICE" rec -c 1 -r 48000 -b 16 "$OUT" || true
else
  rec -c 1 -r 48000 -b 16 "$OUT" || true
fi

trap - INT
echo ""

if [[ ! -s "$OUT" ]]; then
  echo "未录到有效音频：$OUT" >&2
  exit 1
fi

echo "录音已保存: $OUT"
soxi "$OUT" 2>/dev/null || ls -lh "$OUT"
echo ""
echo "试听命令: afplay \"$OUT\""
