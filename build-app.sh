#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/SkydiveUsage.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"

ARCH="$(uname -m)"
if [[ "$ARCH" != "arm64" && "$ARCH" != "x86_64" ]]; then
  ARCH="arm64"
fi

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Error: swiftc not found. Install Xcode Command Line Tools with: xcode-select --install" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$MACOS"

swiftc \
  -O \
  -parse-as-library \
  -target "${ARCH}-apple-macosx14.0" \
  -framework SwiftUI \
  -framework AppKit \
  -framework ApplicationServices \
  "$DIR/SkydiveUsageApp.swift" \
  "$DIR/SessionHistory.swift" "$DIR/SessionMonitor.swift" \
  -o "$MACOS/SkydiveUsage"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>SkydiveUsage</string>
  <key>CFBundleIdentifier</key>
  <string>dev.saphid.SkydiveUsage</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Skydive Usage</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "Built: $APP"
