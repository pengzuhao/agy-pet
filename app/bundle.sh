#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
DIST_DIR="$SCRIPT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building ${EXECUTABLE_NAME} (release)..."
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

# Optionally embed agy-petd if already built in sibling daemon/bin/
DAEMON_BIN="$SCRIPT_DIR/../daemon/bin/agy-petd"
if [[ -x "$DAEMON_BIN" ]]; then
  mkdir -p "$CONTENTS_DIR/Helpers"
  cp "$DAEMON_BIN" "$CONTENTS_DIR/Helpers/agy-petd"
  chmod +x "$CONTENTS_DIR/Helpers/agy-petd"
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
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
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
  <key>NSAppleEventsUsageDescription</key>
  <string>AGY-Pet 在你确认后使用自动化权限控制退出应用或操作微信、飞书等应用发送消息。</string>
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

echo "==> Done! App bundle created at: $APP_BUNDLE"
