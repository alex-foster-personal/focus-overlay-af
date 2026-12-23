#!/bin/bash
# Builds the app, copies it to ~/Applications and loads a login agent for the current user.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

LABEL="io.github.alex-foster-personal.focus-overlay-af"
DOMAIN="gui/$(id -u)"
APP="$HOME/Applications/Focus Overlay.app"
STATE="$HOME/Library/Application Support/focus-overlay-af"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

[[ "$(uname -s)" == Darwin ]] || { echo "error: macOS only" >&2; exit 1; }
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ]] || { echo "error: macOS 14 or later is required" >&2; exit 1; }
command -v swiftc >/dev/null || { echo "error: swiftc not found. Run: xcode-select --install" >&2; exit 1; }
[[ -d "$HOME/Library/Group Containers/JLMPQHK86H.com.culturedcode.ThingsMac" ]] || {
  echo "error: no Things 3 data found. Install Things 3, open it once, then run this again." >&2; exit 1; }

./build.sh

if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "$DOMAIN/$LABEL"
  for _ in {1..50}; do launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || break; sleep 0.1; done
fi

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$STATE"
chmod 700 "$STATE"
rm -rf "$APP"
ditto "build/Focus Overlay.app" "$APP"
scripts/render-plist.sh "$APP/Contents/MacOS/FocusOverlay" "$STATE/stderr.log" > "$PLIST"
plutil -lint "$PLIST" >/dev/null
launchctl enable "$DOMAIN/$LABEL"
launchctl bootstrap "$DOMAIN" "$PLIST"

echo "installed $APP"
echo "Allow the macOS prompts for Focus Overlay (data from other apps, and control of Things 3)."
echo "Log: $STATE/stderr.log"
