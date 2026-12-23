#!/bin/bash
# Removes the login agent and the app. --purge also removes settings and logs.
set -euo pipefail

LABEL="io.github.alex-foster-personal.focus-overlay-af"
DOMAIN="gui/$(id -u)"
APP="$HOME/Applications/Focus Overlay.app"
STATE="$HOME/Library/Application Support/focus-overlay-af"

[[ $# -eq 0 || ( $# -eq 1 && "$1" == --purge ) ]] || { echo "usage: $0 [--purge]" >&2; exit 2; }

if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "$DOMAIN/$LABEL"
fi
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$APP"
if [[ "${1:-}" == --purge ]]; then
  rm -rf "$STATE"
  echo "removed the app, login agent, settings and logs"
else
  echo "removed the app and login agent; settings and logs remain in $STATE"
fi
