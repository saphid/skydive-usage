#!/usr/bin/env bash
set -euo pipefail

APP_DEST="/Applications/SkydiveUsage.app"
CLI_DEST="${HOME}/.local/bin/skydive-usage"
LAUNCH_AGENT="${HOME}/Library/LaunchAgents/dev.saphid.SkydiveUsage.plist"

launchctl bootout "gui/$(id -u)/dev.saphid.SkydiveUsage" 2>/dev/null || true
rm -f "$LAUNCH_AGENT"
pkill -x SkydiveUsage 2>/dev/null || true
rm -rf "$APP_DEST"
rm -f "$CLI_DEST" "${HOME}/.local/bin/skydive-calibrate" "${HOME}/.local/bin/SkydiveMeter.swift"

echo "Uninstalled Skydive Usage."
