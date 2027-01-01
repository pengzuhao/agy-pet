#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "$SCRIPT_DIR"

# Prefer full Xcode toolchain when installed (avoids CLT PackageDescription ABI drift)
if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/agy-pet-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/agy-pet-swift-cache}"
export TMPDIR="/tmp"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

APP_NAME="AgyPet"
BUNDLE_ID="com.agypet.app"
EXECUTABLE_NAME="AgyPetApp"
DEFAULT_VERSION="0.2.1"
if [[ -f "$REPO_ROOT/VERSION" ]]; then
  DEFAULT_VERSION="$(tr -d '[:space:]' < "$REPO_ROOT/VERSION")"
fi
APP_VERSION="${APP_VERSION:-$DEFAULT_VERSION}"
APP_VERSION="${APP_VERSION#v}"
APP_BUILD="${APP_BUILD:-1}"
DIST_DIR="$SCRIPT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building ${EXECUTABLE_NAME} v${APP_VERSION} (release)..."
swift build -c release --disable-sandbox

BIN_DIR="$(swift build -c release --disable-sandbox --show-bin-path)"
BIN_PATH="$BIN_DIR/$EXECUTABLE_NAME"

if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$EXECUTABLE_NAME"
chmod +x "$MACOS_DIR/$EXECUTABLE_NAME"

# Copy SwiftPM resource bundle if generated (required by Bundle.module) and force-sync latest web assets
SWIFTPM_BUNDLE="$BIN_DIR/${EXECUTABLE_NAME}_${EXECUTABLE_NAME}.bundle"
if [[ -d "$SWIFTPM_BUNDLE" ]]; then
  cp -R "$SWIFTPM_BUNDLE" "$RESOURCES_DIR/"
  if [[ -d "$SCRIPT_DIR/Sources/${EXECUTABLE_NAME}/Resources/web" && -d "$RESOURCES_DIR/${EXECUTABLE_NAME}_${EXECUTABLE_NAME}.bundle/Contents/Resources" ]]; then
    rm -rf "$RESOURCES_DIR/${EXECUTABLE_NAME}_${EXECUTABLE_NAME}.bundle/Contents/Resources/web"
    cp -R "$SCRIPT_DIR/Sources/${EXECUTABLE_NAME}/Resources/web" "$RESOURCES_DIR/${EXECUTABLE_NAME}_${EXECUTABLE_NAME}.bundle/Contents/Resources/web"
  fi
fi

# Also copy web resources directly into Contents/Resources/web as a resilient fallback
if [[ -d "$SCRIPT_DIR/Sources/${EXECUTABLE_NAME}/Resources/web" ]]; then
  cp -R "$SCRIPT_DIR/Sources/${EXECUTABLE_NAME}/Resources/web" "$RESOURCES_DIR/"
fi

# Embed agy-petd into Contents/Helpers/agy-petd (required for standalone AgyPet.app)
DAEMON_BIN="$REPO_ROOT/daemon/bin/agy-petd"
if [[ ! -x "$DAEMON_BIN" ]]; then
  echo "Error: executable agy-petd not found at $DAEMON_BIN" >&2
  echo "Build the daemon first: (cd \"$REPO_ROOT/daemon\" && go build -o bin/agy-petd ./cmd/agy-petd)" >&2
  exit 1
fi
mkdir -p "$CONTENTS_DIR/Helpers"
cp "$DAEMON_BIN" "$CONTENTS_DIR/Helpers/agy-petd"
chmod +x "$CONTENTS_DIR/Helpers/agy-petd"
echo "==> Embedded agy-petd into Contents/Helpers/agy-petd"

# Resolve optional external studio assets repo (AGY_PET_ASSETS_DIR or sibling ../agy-pet-studio / ../../agy-pet-studio)
ASSETS_DIR="${AGY_PET_ASSETS_DIR:-}"
if [[ -z "$ASSETS_DIR" && -d "$REPO_ROOT/../agy-pet-studio" ]]; then
  ASSETS_DIR="$(cd "$REPO_ROOT/../agy-pet-studio" && pwd)"
elif [[ -z "$ASSETS_DIR" && -d "$REPO_ROOT/../../agy-pet-studio" ]]; then
  ASSETS_DIR="$(cd "$REPO_ROOT/../../agy-pet-studio" && pwd)"
fi

# Embed built-in default pack (gemini-chan) and pack catalog into Contents/Resources/packs/
# so AgyPet.app works 100% standalone when dragged to /Applications with zero repo clone.
DEFAULT_PACK_ID="${AGY_PET_DEFAULT_PACK:-gemini-chan}"
PACKS_SRC_DIR="$REPO_ROOT/packs"
PACKS_DST_DIR="$RESOURCES_DIR/packs"
mkdir -p "$PACKS_DST_DIR"

DEFAULT_PACK_SRC=""
if [[ -d "$PACKS_SRC_DIR/$DEFAULT_PACK_ID" ]]; then
  DEFAULT_PACK_SRC="$PACKS_SRC_DIR/$DEFAULT_PACK_ID"
elif [[ -n "$ASSETS_DIR" && -d "$ASSETS_DIR/packs/$DEFAULT_PACK_ID" ]]; then
  DEFAULT_PACK_SRC="$ASSETS_DIR/packs/$DEFAULT_PACK_ID"
fi

if [[ -n "$DEFAULT_PACK_SRC" ]]; then
  if command -v rsync >/dev/null 2>&1; then
    rsync -a \
      --exclude='.DS_Store' \
      --exclude='._*' \
      --exclude='video_raw/' \
      --exclude='_originals/' \
      "$DEFAULT_PACK_SRC/" "$PACKS_DST_DIR/$DEFAULT_PACK_ID/"
  else
    cp -R "$DEFAULT_PACK_SRC" "$PACKS_DST_DIR/$DEFAULT_PACK_ID"
    find "$PACKS_DST_DIR/$DEFAULT_PACK_ID" -name '.DS_Store' -delete
  fi
  echo "==> Embedded built-in pack '$DEFAULT_PACK_ID' into Contents/Resources/packs/$DEFAULT_PACK_ID"
else
  echo "Warning: built-in pack '$DEFAULT_PACK_ID' not found in $PACKS_SRC_DIR (or AGY_PET_ASSETS_DIR)" >&2
fi

if [[ -f "$PACKS_SRC_DIR/catalog.json" ]]; then
  cp "$PACKS_SRC_DIR/catalog.json" "$PACKS_DST_DIR/catalog.json"
  echo "==> Embedded packs/catalog.json into Contents/Resources/packs/catalog.json"
elif [[ -n "$ASSETS_DIR" && -f "$ASSETS_DIR/packs/catalog.json" ]]; then
  cp "$ASSETS_DIR/packs/catalog.json" "$PACKS_DST_DIR/catalog.json"
  echo "==> Embedded studio packs/catalog.json into Contents/Resources/packs/catalog.json"
fi

# Embed lightweight voice-engine source + public refs/ and cues/ into Contents/Resources/voice-engine/
# Strictly excludes .venv, models, __pycache__, .pytest_cache, voices.local.json, and any non-public voices
# (allowlisted strictly by public voice-engine/voices.json) so standalone /Applications/AgyPet.app works
# out-of-the-box with zero repo clone and zero private asset leakage.
VOICE_SRC_DIR="$REPO_ROOT/voice-engine"
VOICE_DST_DIR="$RESOURCES_DIR/voice-engine"
if [[ -d "$VOICE_SRC_DIR" ]]; then
  rm -rf "$VOICE_DST_DIR"
  mkdir -p "$VOICE_DST_DIR"
  shopt -s nullglob
  for py_file in "$VOICE_SRC_DIR"/*.py; do
    py_base="$(basename "$py_file")"
    case "$py_base" in
      test_*.py|build_*.py) continue ;;
    esac
    cp "$py_file" "$VOICE_DST_DIR/"
  done
  shopt -u nullglob
  for meta_file in pyproject.toml uv.lock README.md voices.json; do
    if [[ -f "$VOICE_SRC_DIR/$meta_file" ]]; then
      cp "$VOICE_SRC_DIR/$meta_file" "$VOICE_DST_DIR/$meta_file"
    fi
  done

  # Build strict allowlist of public voice IDs from voice-engine/voices.json (never reads voices.local.json)
  PUBLIC_VOICE_IDS=()
  if [[ -f "$VOICE_SRC_DIR/voices.json" ]] && command -v python3 >/dev/null 2>&1; then
    while IFS= read -r vid; do
      [[ -n "$vid" ]] && PUBLIC_VOICE_IDS+=("$vid")
    done < <(python3 - "$VOICE_SRC_DIR/voices.json" <<'PY_VOICES'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
seen = set()
for v in data.get("voices", []):
    for cand in [v.get("id", "")] + list(v.get("aliases") or []):
        s = str(cand).strip()
        if s and s not in seen:
            seen.add(s)
            print(s)
PY_VOICES
    )
  fi

  # Copy only allowlisted public voice reference WAVs
  if [[ -d "$VOICE_SRC_DIR/refs" && ${#PUBLIC_VOICE_IDS[@]} -gt 0 ]]; then
    mkdir -p "$VOICE_DST_DIR/refs"
    for vid in "${PUBLIC_VOICE_IDS[@]}"; do
      if [[ -f "$VOICE_SRC_DIR/refs/${vid}.wav" ]]; then
        cp "$VOICE_SRC_DIR/refs/${vid}.wav" "$VOICE_DST_DIR/refs/${vid}.wav"
      fi
    done
  fi

  # Copy shared top-level UI cues (*.wav) and only allowlisted public voice cue subdirectories
  if [[ -d "$VOICE_SRC_DIR/cues" ]]; then
    mkdir -p "$VOICE_DST_DIR/cues"
    shopt -s nullglob
    for cue_wav in "$VOICE_SRC_DIR/cues"/*.wav; do
      cp "$cue_wav" "$VOICE_DST_DIR/cues/"
    done
    for vid in "${PUBLIC_VOICE_IDS[@]}"; do
      if [[ -d "$VOICE_SRC_DIR/cues/$vid" ]]; then
        mkdir -p "$VOICE_DST_DIR/cues/$vid"
        for wav in "$VOICE_SRC_DIR/cues/$vid"/*.wav; do
          cp "$wav" "$VOICE_DST_DIR/cues/$vid/"
        done
      fi
    done
    shopt -u nullglob
  fi

  echo "==> Embedded lightweight voice-engine source + public refs/ & cues/ (${#PUBLIC_VOICE_IDS[@]} voices) into Contents/Resources/voice-engine"
fi

# Generate crisp native macOS AppIcon.icns directly in Swift (stage in /tmp to avoid macOS .app bundle write restrictions)
TMP_ICON_PATH="${TMPDIR%/}/agy-pet-appicon-$$.icns"
swift - "$TMP_ICON_PATH" <<'SWIFT_ICON'
import Foundation
import AppKit
import CoreGraphics

let outPath = CommandLine.arguments[1]
let colorSpace = CGColorSpaceCreateDeviceRGB()

func renderMasterIcon(size: Int) -> CGImage {
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { exit(1) }

    let scale = CGFloat(size) / 1024.0
    ctx.scaleBy(x: scale, y: scale)
    ctx.interpolationQuality = .high

    // macOS Big Sur squircle canvas inset (832x832 rounded square)
    let cardRect = CGRect(x: 96, y: 96, width: 832, height: 832)
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 192, cornerHeight: 192, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -20), blur: 36, color: CGColor(srgbRed: 0.12, green: 0.05, blue: 0.28, alpha: 0.42))
    ctx.addPath(cardPath)
    ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.09, blue: 0.27, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let bgColors = [
        CGColor(srgbRed: 0.212, green: 0.125, blue: 0.400, alpha: 1.0),
        CGColor(srgbRed: 0.118, green: 0.075, blue: 0.235, alpha: 1.0)
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 200, y: 928), end: CGPoint(x: 824, y: 96), options: [])
    }

    let glowColors = [
        CGColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: 0.36),
        CGColor(srgbRed: 0.545, green: 0.361, blue: 0.965, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 340, y: 760), startRadius: 0, endCenter: CGPoint(x: 340, y: 760), endRadius: 540, options: [.drawsBeforeStartLocation])
    }

    ctx.addPath(cardPath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.34))
    ctx.setLineWidth(12)
    ctx.strokePath()
    ctx.restoreGState()

    func drawToe(cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat, deg: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: cx, y: cy)
        ctx.rotate(by: deg * .pi / 180.0)
        let r = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
        let p = CGPath(ellipseIn: r, transform: nil)
        ctx.saveGState()
        ctx.addPath(p)
        ctx.clip()
        let c = [
            CGColor(srgbRed: 0.980, green: 0.541, blue: 0.780, alpha: 1.0),
            CGColor(srgbRed: 0.675, green: 0.549, blue: 0.988, alpha: 1.0)
        ] as CFArray
        if let g = CGGradient(colorsSpace: colorSpace, colors: c, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: ry), end: CGPoint(x: 0, y: -ry), options: [])
        }
        ctx.restoreGState()
        ctx.addPath(p)
        ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.94, blue: 0.99, alpha: 0.48))
        ctx.setLineWidth(8)
        ctx.strokePath()
        ctx.restoreGState()
    }

    drawToe(cx: 304, cy: 590, rx: 62, ry: 82, deg: 22)
    drawToe(cx: 434, cy: 706, rx: 64, ry: 86, deg: 8)
    drawToe(cx: 590, cy: 706, rx: 64, ry: 86, deg: -8)
    drawToe(cx: 720, cy: 590, rx: 62, ry: 82, deg: -22)

    let pad = CGMutablePath()
    pad.move(to: CGPoint(x: 512, y: 572))
    pad.addCurve(to: CGPoint(x: 318, y: 400), control1: CGPoint(x: 402, y: 572), control2: CGPoint(x: 326, y: 496))
    pad.addCurve(to: CGPoint(x: 440, y: 248), control1: CGPoint(x: 308, y: 316), control2: CGPoint(x: 366, y: 248))
    pad.addCurve(to: CGPoint(x: 512, y: 266), control1: CGPoint(x: 472, y: 248), control2: CGPoint(x: 492, y: 266))
    pad.addCurve(to: CGPoint(x: 584, y: 248), control1: CGPoint(x: 532, y: 266), control2: CGPoint(x: 552, y: 248))
    pad.addCurve(to: CGPoint(x: 706, y: 400), control1: CGPoint(x: 658, y: 248), control2: CGPoint(x: 716, y: 316))
    pad.addCurve(to: CGPoint(x: 512, y: 572), control1: CGPoint(x: 698, y: 496), control2: CGPoint(x: 622, y: 572))
    pad.closeSubpath()

    ctx.saveGState()
    ctx.addPath(pad)
    ctx.clip()
    let padColors = [
        CGColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: 1.0),
        CGColor(srgbRed: 0.545, green: 0.361, blue: 0.965, alpha: 1.0)
    ] as CFArray
    if let pg = CGGradient(colorsSpace: colorSpace, colors: padColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(pg, start: CGPoint(x: 340, y: 572), end: CGPoint(x: 684, y: 248), options: [])
    }
    ctx.restoreGState()
    ctx.addPath(pad)
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.94, blue: 0.99, alpha: 0.48))
    ctx.setLineWidth(10)
    ctx.strokePath()

    let star = CGMutablePath()
    let sx: CGFloat = 512, sy: CGFloat = 412, outer: CGFloat = 86, inner: CGFloat = 24
    star.move(to: CGPoint(x: sx, y: sy + outer))
    star.addLine(to: CGPoint(x: sx + inner, y: sy + inner))
    star.addLine(to: CGPoint(x: sx + outer, y: sy))
    star.addLine(to: CGPoint(x: sx + inner, y: sy - inner))
    star.addLine(to: CGPoint(x: sx, y: sy - outer))
    star.addLine(to: CGPoint(x: sx - inner, y: sy - inner))
    star.addLine(to: CGPoint(x: sx - outer, y: sy))
    star.addLine(to: CGPoint(x: sx - inner, y: sy + inner))
    star.closeSubpath()
    ctx.addPath(star)
    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.992, blue: 0.969, alpha: 1.0))
    ctx.fillPath()

    guard let img = ctx.makeImage() else { exit(1) }
    return img
}

func pngData(for img: CGImage) -> Data {
    let rep = NSBitmapImageRep(cgImage: img)
    guard let data = rep.representation(using: .png, properties: [:]) else { exit(1) }
    return data
}

func appendUInt32BE(_ v: UInt32, to data: inout Data) {
    var be = v.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

// Standard PNG-backed Apple .icns entries (macOS 10.7+ / Sonoma / Sequoia)
let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

var pngCache: [Int: Data] = [:]
var body = Data()
for (fourCC, px) in entries {
    let png = pngCache[px] ?? {
        let d = pngData(for: renderMasterIcon(size: px))
        pngCache[px] = d
        return d
    }()
    body.append(contentsOf: fourCC.utf8)
    appendUInt32BE(UInt32(8 + png.count), to: &body)
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)
try icns.write(to: URL(fileURLWithPath: outPath))
SWIFT_ICON
mv -f "$TMP_ICON_PATH" "$RESOURCES_DIR/AppIcon.icns"
echo "==> Generated native AppIcon.icns"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>AGY Pet</string>
  <key>CFBundleExecutable</key>
  <string>${EXECUTABLE_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${APP_BUILD}</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <false/>
  <key>NSAppSleepDisabled</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>AGY Pet 需要访问麦克风以支持按住快捷键与桌面伴侣语音对话和派发任务。</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>AGY Pet 使用 macOS 离线语音识别将你的中文语音实时转换为对话与指令。</string>
  <key>NSCameraUsageDescription</key>
  <string>AGY Pet 仅在你通过语音请求宠物拍照看图时使用摄像头，绝不后台静默开启，也不会保存照片到本地。</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
EOF

LOCAL_CERT_NAME="${AGY_PET_LOCAL_CERT_NAME:-AgyPet Local Signing}"
SIGN_IDENTITY=""
SIGN_MODE=""

if [[ -n "${AGY_PET_SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="${AGY_PET_SIGN_IDENTITY}"
  SIGN_MODE="explicit"
elif [[ -z "${CI:-}" ]]; then
  LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
  SIGN_IDENTITY="$(
    { security find-identity -v -p codesigning "$LOGIN_KEYCHAIN" 2>/dev/null \
      || security find-identity -v -p codesigning 2>/dev/null \
      || true; } \
      | awk -v pat="\"${LOCAL_CERT_NAME}\"" 'index($0, pat) { print $2; exit }'
  )"
  if [[ -n "$SIGN_IDENTITY" ]]; then
    SIGN_MODE="local-cert"
  fi
fi

if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="-"
  SIGN_MODE="ad-hoc"
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "==> Applying ad-hoc code signature (${BUNDLE_ID})..."
  if [[ -z "${CI:-}" ]]; then
    echo "    Tip: run ./scripts/setup-local-signing.sh once to keep macOS TCC permissions across rebuilds."
  fi
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
else
  echo "==> Applying stable code signature (${BUNDLE_ID}, identity=${SIGN_IDENTITY}, mode=${SIGN_MODE})..."
  if [[ "$SIGN_MODE" == "explicit" && "$SIGN_IDENTITY" == *"Developer ID"* ]]; then
    codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
  else
    codesign --force --deep --sign "$SIGN_IDENTITY" --timestamp=none --identifier "$BUNDLE_ID" "$APP_BUNDLE"
  fi
fi

echo "==> Verifying code signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

INSTALLED_APP="/Applications/${APP_NAME}.app"
if [[ -z "${CI:-}" && "${AGY_PET_SKIP_APPLICATIONS_SYNC:-0}" != "1" && -w "/Applications" ]]; then
  echo "==> Syncing ${APP_NAME}.app -> ${INSTALLED_APP}..."
  rm -rf "$INSTALLED_APP"
  ditto "$APP_BUNDLE" "$INSTALLED_APP"
  touch "$INSTALLED_APP"
  if [[ "${AGY_PET_KEEP_DIST_APP:-0}" != "1" ]]; then
    rm -rf "$APP_BUNDLE"
    echo "==> Removed duplicate ${APP_BUNDLE} to keep Spotlight clean (set AGY_PET_KEEP_DIST_APP=1 to retain)."
  fi
  echo "==> Done! Installed at: ${INSTALLED_APP} (v${APP_VERSION})"
else
  echo "==> Done! App bundle created at: $APP_BUNDLE (v${APP_VERSION})"
fi
