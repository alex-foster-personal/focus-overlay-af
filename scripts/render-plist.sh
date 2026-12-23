#!/bin/bash
# Prints the login agent plist. Writes and loads nothing.
#   scripts/render-plist.sh <absolute path of FocusOverlay> <absolute path of log file>
set -euo pipefail
[[ $# -eq 2 ]] || { echo "usage: $0 <binary> <log>" >&2; exit 2; }

escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>io.github.alex-foster-personal.focus-overlay-af</string>
  <key>AssociatedBundleIdentifiers</key>
  <array><string>io.github.alex-foster-personal.focus-overlay-af</string></array>
  <key>ProgramArguments</key>
  <array>
    <string>$(escape "$1")</string>
    <string>--run</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$(escape "$2")</string>
</dict>
</plist>
PLIST
