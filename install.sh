#!/usr/bin/env bash
set -euo pipefail

REPO_URL="${SKYDIVE_USAGE_REPO:-https://github.com/saphid/skydive-usage.git}"
APP_DEST="/Applications/SkydiveUsage.app"
CLI_DIR="${HOME}/.local/bin"
CLI_DEST="${CLI_DIR}/skydive-usage"
LAUNCH_AGENT="${HOME}/Library/LaunchAgents/dev.saphid.SkydiveUsage.plist"

INSTALL_LOGIN=0
NO_LAUNCH=0

for arg in "$@"; do
  case "$arg" in
    --login) INSTALL_LOGIN=1 ;;
    --no-launch) NO_LAUNCH=1 ;;
    -h|--help)
      cat <<'HELP'
Usage: install.sh [--login] [--no-launch]

Builds and installs SkydiveUsage.app to /Applications and the skydive-usage CLI
to ~/.local/bin/skydive-usage.

Options:
  --login      Install a LaunchAgent so Skydive Usage starts automatically at login
  --no-launch  Install without launching SkydiveUsage.app immediately
HELP
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: Skydive Usage is a macOS app." >&2
  exit 1
fi

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Xcode Command Line Tools are required to compile the native Swift app." >&2
  echo "Run: xcode-select --install" >&2
  exit 1
fi

TMP_DIR=""
cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

# Support running either from a local clone or piped via curl
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

if [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/SkydiveUsageApp.swift" ]]; then
  SRC_DIR="$SCRIPT_DIR"
else
  TMP_DIR="$(mktemp -d)"
  echo "Downloading skydive-usage..."
  git clone --depth 1 --quiet "$REPO_URL" "$TMP_DIR/repo"
  SRC_DIR="$TMP_DIR/repo"
fi

echo "Building SkydiveUsage.app..."
bash "$SRC_DIR/build-app.sh"

pkill -x SkydiveUsage 2>/dev/null || true

echo "Installing to $APP_DEST..."
rm -rf "$APP_DEST"
cp -R "$SRC_DIR/SkydiveUsage.app" "$APP_DEST"

echo "Installing CLI tools to $CLI_DIR..."
mkdir -p "$CLI_DIR"
cp "$SRC_DIR/skydive-usage" "$CLI_DEST"
chmod +x "$CLI_DEST"
if [[ -f "$SRC_DIR/skydive-calibrate" ]]; then
  cp "$SRC_DIR/skydive-calibrate" "${CLI_DIR}/skydive-calibrate"
  chmod +x "${CLI_DIR}/skydive-calibrate"
fi
if [[ -f "$SRC_DIR/SkydiveMeter.swift" ]]; then
  cp "$SRC_DIR/SkydiveMeter.swift" "${CLI_DIR}/SkydiveMeter.swift"
fi

if [[ "$INSTALL_LOGIN" -eq 1 ]]; then
  mkdir -p "${HOME}/Library/LaunchAgents"
  cat > "$LAUNCH_AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>dev.saphid.SkydiveUsage</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/SkydiveUsage.app/Contents/MacOS/SkydiveUsage</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
</dict>
</plist>
PLIST
  launchctl bootout "gui/$(id -u)/dev.saphid.SkydiveUsage" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$LAUNCH_AGENT" 2>/dev/null || true
  echo "Enabled start-at-login LaunchAgent: $LAUNCH_AGENT"
fi

if [[ "$NO_LAUNCH" -eq 0 ]]; then
  open -g "$APP_DEST"
fi

echo ""
echo "Installed Skydive Usage!"
echo "  App: $APP_DEST"
echo "  CLI: $CLI_DEST"
if [[ ":$PATH:" != *":$CLI_DIR:"* ]]; then
  echo "  Tip: add ~/.local/bin to your PATH to run 'skydive-usage' directly."
fi
