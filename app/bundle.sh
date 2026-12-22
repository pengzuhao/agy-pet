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
APP_VERSION="${APP_VERSION:-0.2.0}"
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

# Embed agy-petd into Contents/Helpers/agy-petd if already built in sibling daemon/bin/
DAEMON_BIN="$REPO_ROOT/daemon/bin/agy-petd"
if [[ -x "$DAEMON_BIN" ]]; then
  mkdir -p "$CONTENTS_DIR/Helpers"
  cp "$DAEMON_BIN" "$CONTENTS_DIR/Helpers/agy-petd"
  chmod +x "$CONTENTS_DIR/Helpers/agy-petd"
  echo "==> Embedded agy-petd into Contents/Helpers/agy-petd"
fi

# Embed built-in default pack (dafeiyu) and pack catalog into Contents/Resources/packs/
# so AgyPet.app works 100% standalone when dragged to /Applications with zero repo clone.
PACKS_SRC_DIR="$REPO_ROOT/packs"
PACKS_DST_DIR="$RESOURCES_DIR/packs"
mkdir -p "$PACKS_DST_DIR"

if [[ -d "$PACKS_SRC_DIR/dafeiyu" ]]; then
  if command -v rsync >/dev/null 2>&1; then
    rsync -a \
      --exclude='.DS_Store' \
      --exclude='._*' \
      --exclude='video_raw/' \
      --exclude='_originals/' \
      "$PACKS_SRC_DIR/dafeiyu/" "$PACKS_DST_DIR/dafeiyu/"
  else
    cp -R "$PACKS_SRC_DIR/dafeiyu" "$PACKS_DST_DIR/dafeiyu"
    find "$PACKS_DST_DIR/dafeiyu" -name '.DS_Store' -delete
  fi
  echo "==> Embedded built-in pack 'dafeiyu' into Contents/Resources/packs/dafeiyu"
else
  echo "Warning: built-in pack not found at $PACKS_SRC_DIR/dafeiyu" >&2
fi

if [[ -f "$PACKS_SRC_DIR/catalog.json" ]]; then
  cp "$PACKS_SRC_DIR/catalog.json" "$PACKS_DST_DIR/catalog.json"
  echo "==> Embedded packs/catalog.json into Contents/Resources/packs/catalog.json"
fi

# Embed lightweight voice-engine source into Contents/Resources/voice-engine/
# Strictly excludes .venv, models, __pycache__, cues, refs, .pytest_cache so standalone
# /Applications/AgyPet.app can bootstrap the managed uv Python runtime with zero repo clone.
VOICE_SRC_DIR="$REPO_ROOT/voice-engine"
VOICE_DST_DIR="$RESOURCES_DIR/voice-engine"
if [[ -d "$VOICE_SRC_DIR" ]]; then
  rm -rf "$VOICE_DST_DIR"
  mkdir -p "$VOICE_DST_DIR"
  shopt -s nullglob
  for py_file in "$VOICE_SRC_DIR"/*.py; do
    cp "$py_file" "$VOICE_DST_DIR/"
  done
  shopt -u nullglob
  for meta_file in pyproject.toml uv.lock README.md voices.json; do
    if [[ -f "$VOICE_SRC_DIR/$meta_file" ]]; then
      cp "$VOICE_SRC_DIR/$meta_file" "$VOICE_DST_DIR/$meta_file"
    fi
  done
  echo "==> Embedded lightweight voice-engine source into Contents/Resources/voice-engine"
fi

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>AGY-Pet</string>
  <key>CFBundleExecutable</key>
  <string>${EXECUTABLE_NAME}</string>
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
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>AGY-Pet 需要访问麦克风以支持按住快捷键与桌面伴侣语音对话和派发任务。</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>AGY-Pet 使用 macOS 离线语音识别将你的中文语音实时转换为对话与指令。</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
EOF

echo "==> Applying stable ad-hoc code signature (${BUNDLE_ID})..."
codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"

echo "==> Done! App bundle created at: $APP_BUNDLE (v${APP_VERSION})"
