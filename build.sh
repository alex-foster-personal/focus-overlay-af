#!/bin/bash
# Builds build/Focus Overlay.app and signs it ad hoc. Installs nothing.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

APP="build/Focus Overlay.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -target "$(uname -m)-apple-macos14.0" -swift-version 5 -O -whole-module-optimization \
  -parse-as-library -module-cache-path build/module-cache \
  -framework AppKit -framework CoreServices \
  Sources/*.swift -o "$APP/Contents/MacOS/FocusOverlay"

cp packaging/Info.plist "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
codesign --force --sign - "$APP"
echo "built $APP"
