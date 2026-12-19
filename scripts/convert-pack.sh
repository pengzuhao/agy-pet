#!/usr/bin/env bash
set -euo pipefail

# convert-pack.sh
# Convert community desktop pet animation packs (e.g. Windows VP9-Alpha .webm,
# APNG, WebP, GIF, or static PNG) into a macOS-ready agy-pet pack:
#   - hevc : macOS hardware-decoded HEVC-Alpha (.mov, hvc1, VideoToolbox)
#   - apng : transparent Animated PNG (.apng)
#   - webp : transparent Animated WebP (.webp, via ffmpeg libwebp_anim or img2webp)
# Automatically generates preview.png and DESIGN.md-compliant pack.json.

FFMPEG_BIN="/opt/homebrew/bin/ffmpeg"
FFPROBE_BIN="/opt/homebrew/bin/ffprobe"
if [[ ! -x "$FFMPEG_BIN" ]]; then
  FFMPEG_BIN="$(command -v ffmpeg || true)"
fi
if [[ ! -x "$FFPROBE_BIN" ]]; then
  FFPROBE_BIN="$(command -v ffprobe || true)"
fi

PYTHON_BIN="/opt/homebrew/bin/python3.12"
if [[ ! -x "$PYTHON_BIN" ]]; then
  PYTHON_BIN="$(command -v python3 || true)"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

INPUT_DIR=""
PACK_ID=""
PACK_NAME=""
PACK_AUTHOR="community"
FORMAT="hevc"
SIZE="512"
FPS="30"
ALPHA_QUALITY="0.85"
OUT_ROOT="${REPO_ROOT}/packs"

usage() {
  cat <<'EOF'
Usage: convert-pack.sh --input <src_dir> --id <pack_id> [options]

Required:
  --input <dir>         Directory containing source animations (.webm/.apng/.webp/.gif/.png)
  --id <pack_id>        Target pack ID (lowercase alphanumeric, hyphen, underscore)

Options:
  --name <name>         Display name in pack.json (default: <pack_id>)
  --author <author>     Author field in pack.json (default: community)
  --format <fmt>        Output format: hevc | apng | webp (default: hevc)
  --size <px>           Square output canvas dimension in px (default: 512)
  --fps <n>             Target frame rate for animated outputs (default: 30)
  --alpha-quality <f>   HEVC alpha quality 0.0-1.0 (default: 0.85)
  --out <packs_dir>     Output packs parent directory (default: <repo>/packs)
  -h, --help            Show this help message

State mapping:
  Looks for files named after the 9 canonical DESIGN.md states:
    idle, thinking, working, speaking, approval, happy, jealous, error, sleeping
  (plus common aliases like stand/think/work/talk/ask/cheer/angry/cry/sleep).
  Missing states gracefully fall back to the converted idle asset.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --input) INPUT_DIR="${2:-}"; shift 2 ;;
    --id) PACK_ID="${2:-}"; shift 2 ;;
    --name) PACK_NAME="${2:-}"; shift 2 ;;
    --author) PACK_AUTHOR="${2:-}"; shift 2 ;;
    --format) FORMAT="${2:-}"; shift 2 ;;
    --size) SIZE="${2:-}"; shift 2 ;;
    --fps) FPS="${2:-}"; shift 2 ;;
    --alpha-quality) ALPHA_QUALITY="${2:-}"; shift 2 ;;
    --out) OUT_ROOT="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$INPUT_DIR" || -z "$PACK_ID" ]]; then
  echo "Error: --input and --id are required." >&2
  usage >&2
  exit 2
fi

if [[ ! -d "$INPUT_DIR" ]]; then
  echo "Error: input directory does not exist: $INPUT_DIR" >&2
  exit 1
fi

if [[ ! "$PACK_ID" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
  echo "Error: invalid --id '$PACK_ID' (use lowercase letters, digits, '-' or '_')." >&2
  exit 1
fi

case "$FORMAT" in
  hevc|apng|webp) ;;
  *) echo "Error: unsupported --format '$FORMAT' (expected: hevc, apng, webp)." >&2; exit 1 ;;
esac

if [[ -z "$FFMPEG_BIN" || ! -x "$FFMPEG_BIN" ]]; then
  echo "Error: ffmpeg not found. Install via: brew install ffmpeg" >&2
  exit 1
fi

if [[ -z "$PYTHON_BIN" || ! -x "$PYTHON_BIN" ]]; then
  echo "Error: python3 not found." >&2
  exit 1
fi

if [[ -z "$PACK_NAME" ]]; then
  PACK_NAME="$PACK_ID"
fi

PACK_DIR="${OUT_ROOT}/${PACK_ID}"
ASSETS_DIR="${PACK_DIR}/sprites"
mkdir -p "$ASSETS_DIR"

# Detect best decoder flags for VP9/VP8 WebM so alpha channel (yuva420p) is preserved.
# ffmpeg's default native vp9 decoder drops alpha; libvpx-vp9 preserves it.
detect_input_decoder_args() {
  local src="$1"
  local ext="${src##*.}"
  ext="$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')"
  if [[ "$ext" == "webm" ]]; then
    local codec=""
    if [[ -n "$FFPROBE_BIN" && -x "$FFPROBE_BIN" ]]; then
      codec="$("$FFPROBE_BIN" -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$src" 2>/dev/null || true)"
    fi
    case "$codec" in
      vp8) echo "-c:v libvpx" ;;
      *)   echo "-c:v libvpx-vp9" ;;
    esac
  else
    echo ""
  fi
}

# Resolve candidate source file for a given state using canonical name + common aliases.
find_source_for_state() {
  local state="$1"
  local aliases=""
  case "$state" in
    idle)     aliases="idle stand default wait normal" ;;
    thinking) aliases="thinking think ponder loading" ;;
    working)  aliases="working work code coding typing busy" ;;
    speaking) aliases="speaking speak talk talking chat voice" ;;
    approval) aliases="approval approve confirm ask alert permission" ;;
    happy)    aliases="happy cheer love joy win celebrate" ;;
    jealous)  aliases="jealous angry mad pout hiss tsundere" ;;
    error)    aliases="error sad cry fail hurt oops" ;;
    sleeping) aliases="sleeping sleep nap zzz rest" ;;
  esac

  local name ext candidate
  for name in $aliases; do
    for ext in webm mov apng webp gif png; do
      for candidate in \
        "${INPUT_DIR}/${name}.${ext}" \
        "${INPUT_DIR}/sprites/${name}.${ext}" \
        "${INPUT_DIR}/${name}.$(printf '%s' "$ext" | tr '[:lower:]' '[:upper:]')"; do
        if [[ -f "$candidate" ]]; then
          printf '%s\n' "$candidate"
          return 0
        fi
      done
    done
  done
  return 1
}

# Build aspect-preserving RGBA square pad filter.
build_vf() {
  printf 'fps=%s,scale=%s:%s:force_original_aspect_ratio=decrease:flags=lanczos,format=rgba,pad=%s:%s:(ow-iw)/2:(oh-ih)/2:color=0x00000000' \
    "$FPS" "$SIZE" "$SIZE" "$SIZE" "$SIZE"
}

ffmpeg_has_encoder() {
  local enc="$1"
  "$FFMPEG_BIN" -hide_banner -encoders 2>/dev/null | grep -qE "[[:space:]]${enc}[[:space:]]"
}

convert_one() {
  local src="$1"
  local dst="$2"
  local fmt="$3"
  local dec_args vf
  dec_args="$(detect_input_decoder_args "$src")"
  vf="$(build_vf)"

  local -a in_flags=()
  if [[ -n "$dec_args" ]]; then
    # shellcheck disable=SC2206
    in_flags=($dec_args)
  fi

  case "$fmt" in
    hevc)
      # macOS native hardware-decoded HEVC with Alpha (.mov, hvc1 tag for WebKit/AVFoundation)
      "$FFMPEG_BIN" -y -hide_banner -loglevel error \
        "${in_flags[@]}" -i "$src" \
        -vf "$vf" \
        -an \
        -c:v hevc_videotoolbox \
        -allow_sw 1 \
        -b:v 2500k \
        -alpha_quality "$ALPHA_QUALITY" \
        -pix_fmt bgra \
        -tag:v hvc1 \
        -movflags +faststart \
        "$dst"
      ;;
    apng)
      "$FFMPEG_BIN" -y -hide_banner -loglevel error \
        "${in_flags[@]}" -i "$src" \
        -vf "$vf" \
        -an \
        -f apng \
        -plays 0 \
        "$dst"
      ;;
    webp)
      if ffmpeg_has_encoder "libwebp_anim"; then
        "$FFMPEG_BIN" -y -hide_banner -loglevel error \
          "${in_flags[@]}" -i "$src" \
          -vf "$vf" \
          -an \
          -c:v libwebp_anim \
          -lossless 0 \
          -quality 85 \
          -loop 0 \
          -pix_fmt yuva420p \
          "$dst"
      else
        local img2webp_bin="/opt/homebrew/bin/img2webp"
        if [[ ! -x "$img2webp_bin" ]]; then
          img2webp_bin="$(command -v img2webp || true)"
        fi
        if [[ -z "$img2webp_bin" || ! -x "$img2webp_bin" ]]; then
          echo "Error: neither ffmpeg libwebp_anim nor img2webp is installed (try: brew install webp or --format hevc|apng)." >&2
          exit 1
        fi
        local tmpdir frame_ms
        tmpdir="$(mktemp -d)"
        trap 'rm -rf "$tmpdir"' RETURN
        frame_ms="$(( 1000 / FPS ))"
        "$FFMPEG_BIN" -y -hide_banner -loglevel error \
          "${in_flags[@]}" -i "$src" \
          -vf "$vf" \
          -an \
          "${tmpdir}/frame_%05d.png"
        local -a frames=()
        while IFS= read -r f; do
          frames+=("$f")
        done < <(find "$tmpdir" -maxdepth 1 -name 'frame_*.png' | sort)
        if [[ "${#frames[@]}" -eq 0 ]]; then
          echo "Error: no frames extracted from $src" >&2
          exit 1
        fi
        "$img2webp_bin" -loop 0 -d "$frame_ms" -lossy -q 85 "${frames[@]}" -o "$dst" >/dev/null
      fi
      ;;
  esac
}

extract_preview() {
  local src="$1"
  local dst="$2"
  local dec_args vf
  dec_args="$(detect_input_decoder_args "$src")"
  vf="$(printf 'scale=%s:%s:force_original_aspect_ratio=decrease:flags=lanczos,format=rgba,pad=%s:%s:(ow-iw)/2:(oh-ih)/2:color=0x00000000' "$SIZE" "$SIZE" "$SIZE" "$SIZE")"

  local -a in_flags=()
  if [[ -n "$dec_args" ]]; then
    # shellcheck disable=SC2206
    in_flags=($dec_args)
  fi

  "$FFMPEG_BIN" -y -hide_banner -loglevel error \
    "${in_flags[@]}" -i "$src" \
    -vf "$vf" \
    -frames:v 1 \
    "$dst"
}

EXT=""
ASSET_TYPE=""
case "$FORMAT" in
  hevc) EXT="mov";  ASSET_TYPE="video" ;;
  apng) EXT="apng"; ASSET_TYPE="image" ;;
  webp) EXT="webp"; ASSET_TYPE="image" ;;
esac

STATES=(idle thinking working speaking approval happy jealous error sleeping)
IDLE_SRC=""
IDLE_REL=""

if ! IDLE_SRC="$(find_source_for_state "idle")"; then
  # Fall back to first supported media file in INPUT_DIR if no explicit idle file exists
  IDLE_SRC="$(find "$INPUT_DIR" -maxdepth 2 -type f \( -iname '*.webm' -o -iname '*.mov' -o -iname '*.apng' -o -iname '*.webp' -o -iname '*.gif' -o -iname '*.png' \) | sort | head -n 1 || true)"
  if [[ -z "$IDLE_SRC" ]]; then
    echo "Error: no supported media files found in $INPUT_DIR" >&2
    exit 1
  fi
  echo "Warning: no explicit 'idle' asset found; using $(basename "$IDLE_SRC") as idle." >&2
fi

IDLE_REL="sprites/idle.${EXT}"
echo "Converting [idle] $(basename "$IDLE_SRC") -> ${IDLE_REL} (${FORMAT})"
convert_one "$IDLE_SRC" "${PACK_DIR}/${IDLE_REL}" "$FORMAT"
extract_preview "$IDLE_SRC" "${PACK_DIR}/preview.png"

STATE_MAP_TMP="$(mktemp)"
trap 'rm -f "$STATE_MAP_TMP"' EXIT
printf 'idle\t%s\n' "$IDLE_REL" >> "$STATE_MAP_TMP"

for state in "${STATES[@]}"; do
  if [[ "$state" == "idle" ]]; then
    continue
  fi
  if src_file="$(find_source_for_state "$state")"; then
    rel="sprites/${state}.${EXT}"
    echo "Converting [${state}] $(basename "$src_file") -> ${rel} (${FORMAT})"
    convert_one "$src_file" "${PACK_DIR}/${rel}" "$FORMAT"
    printf '%s\t%s\n' "$state" "$rel" >> "$STATE_MAP_TMP"
  else
    echo "Notice: [${state}] not found; falling back to ${IDLE_REL}"
    printf '%s\t%s\n' "$state" "$IDLE_REL" >> "$STATE_MAP_TMP"
  fi
done

# Generate DESIGN.md Section 6 compliant pack.json
"$PYTHON_BIN" - "$PACK_DIR/pack.json" "$PACK_ID" "$PACK_NAME" "$PACK_AUTHOR" "$ASSET_TYPE" "$STATE_MAP_TMP" <<'PY'
import json
import sys

out_path, pack_id, pack_name, pack_author, asset_type, map_path = sys.argv[1:7]

motions = {
    "idle": "breathe",
    "thinking": "tilt",
    "working": "bounce",
    "speaking": "talk",
    "approval": "alert",
    "happy": "jump",
    "jealous": "shake",
    "error": "droop",
    "sleeping": "sleep",
}

state_assets = {}
with open(map_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        state, rel = line.split("\t", 1)
        state_assets[state] = rel

pack = {
    "id": pack_id,
    "name": pack_name,
    "author": pack_author,
    "defaultScale": 1.0,
    "baseSize": {"width": 180, "height": 180},
    "anchor": {"bubbleOffsetY": -12},
    "states": {
        state: {
            "asset": state_assets[state],
            "type": asset_type,
            "motion": motions[state],
        }
        for state in motions
    },
}

with open(out_path, "w", encoding="utf-8") as f:
    json.dump(pack, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

echo "Pack generated successfully at: ${PACK_DIR}"
echo "Manifest: ${PACK_DIR}/pack.json"
