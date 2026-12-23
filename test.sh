#!/bin/bash
# Builds and runs the offline tests. Installs and loads nothing, and never contacts Things 3.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

fail() { echo "[FAIL] $*" >&2; exit 1; }

for script in build.sh install.sh uninstall.sh test.sh scripts/render-plist.sh; do bash -n "$script"; done
echo "[PASS] shell scripts parse"

./build.sh
BIN="build/Focus Overlay.app/Contents/MacOS/FocusOverlay"

# A short temporary directory, because a Unix socket path is limited to about 100 bytes.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fo.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
export FOCUS_OVERLAY_STATE_DIR="$WORK/state"

"$BIN" --self-test

[[ "$("$BIN" --enabled)" == on ]] || fail "a fresh install should be on"
"$BIN" --off >/dev/null
[[ "$("$BIN" --enabled)" == off ]] || fail "--off did not persist"
"$BIN" --run | grep -q "switched off" || fail "--run should exit at once while off"
"$BIN" --move 100 200 >/dev/null
grep -q '"x":100' "$FOCUS_OVERLAY_STATE_DIR/config.json" || fail "--move did not persist"
"$BIN" --reset-position >/dev/null
! grep -q '"x"' "$FOCUS_OVERLAY_STATE_DIR/config.json" || fail "--reset-position left a position"
[[ "$("$BIN" --enabled)" == off ]] || fail "moving must not change the switch"
echo "[PASS] settings commands"

"$BIN" --render-demo "$WORK/demo"
for name in line-before line-after panel-before panel-hover panel-after; do
  [[ -s "$WORK/demo/$name.png" ]] || fail "--render-demo wrote no $name.png"
done
echo "[PASS] drawings with made-up tasks"

if "$BIN" --state >/dev/null 2>"$WORK/err"; then fail "--state should fail with nothing running"; fi
grep -q "is the overlay running" "$WORK/err" || fail "--state error is not explicit"
if "$BIN" --nonsense >/dev/null 2>"$WORK/err"; then fail "an unknown command should fail"; fi
grep -q "usage:" "$WORK/err" || fail "unknown command should print usage"
echo 'not json' > "$FOCUS_OVERLAY_STATE_DIR/config.json"
if "$BIN" --enabled >/dev/null 2>&1; then fail "a broken settings file should be an error"; fi
echo "[PASS] command errors"

BIN_PATH="/opt/example/A & B <1>/FocusOverlay"
LOG_PATH="/opt/example/C & D <2>/stderr.log"
scripts/render-plist.sh "$BIN_PATH" "$LOG_PATH" > "$WORK/agent.plist"
plutil -lint "$WORK/agent.plist" >/dev/null
[[ "$(plutil -extract ProgramArguments.0 raw "$WORK/agent.plist")" == "$BIN_PATH" ]] \
  || fail "the plist does not escape the binary path"
[[ "$(plutil -extract StandardErrorPath raw "$WORK/agent.plist")" == "$LOG_PATH" ]] \
  || fail "the plist does not escape the log path"
echo "[PASS] login agent plist"
echo "[PASS] all tests"
