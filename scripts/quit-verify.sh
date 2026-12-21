#!/usr/bin/env bash
#
# quit-verify.sh — end-to-end GUI test that quitting always works, in every theme.
#
# When enough dispatch workers block for good, the pool stops starting new ones. macOS then drops a
# Quit Apple event (the Dock's or Activity Monitor's "Quit") before the app sees it, and AppKit hangs on
# ⌘Q while saving window state: the app could only be force-killed. Bosun now watches the pool from its
# own thread (a stall shows a notice under the titlebar and saves a `sample` report) and ends the process
# itself if a quit it approved hasn't finished a moment later.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) and checks:
#   1. a normal ⌘Q exits within 3 s and leaves no stall report;
#   2. a normal Quit Apple event exits within 3 s;
#   3. with 120 dispatch workers parked (BOSUN_UI_TEST_PARK_WORKERS), a `dispatch` stall report appears
#      and the notice shows (classic layout for operator/nord, Mission Control for carbon/light);
#   4. the Quit Apple event is still dropped there (macOS, not Bosun; reported, not failed);
#   5. after a window move (window state left to save, which needs a pool worker), ⌘Q exits within
#      10 s through the watchdog and leaves a `quit` report that shows the parked workers.
# Screenshots of the notice land in .build/quit-verify-<theme>.png.
#
# Isolation: a copy of the binary inside a scratch `BosunQuitVerify.app` (bundle id
# dev.anvas.bosun.quitverify), so it gets its own UserDefaults domain and saved window state (both
# deleted afterwards) and its own process name; reports go to a scratch folder. Your real preferences,
# ~/Library/Logs and any running Bosun are never touched; keystrokes are sent only while this script's
# process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox     # once, so .build/debug/Bosun exists
#   bash scripts/quit-verify.sh       # all four themes
#   THEMES="nord" bash scripts/quit-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as the other verify scripts.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
THEMES="${THEMES:-operator carbon nord light}"
MAIN_WINDOW='(first window whose subrole is "AXStandardWindow")'
. "$REPO/scripts/lib/tools.sh"
QUITAPP="$(build_tool quitapp)" || exit 1
WORK="$(mktemp -d -t quitverify)"
REPORTS="$WORK/reports"
# The binary runs inside a minimal .app with its own bundle id: AppKit keeps saved window state only for
# a bundled app, and saving that state on quit is the step that needs a pool worker. The bundle id is
# also the UserDefaults domain, so the run never touches your Bosun's preferences.
BUNDLE_ID="dev.anvas.bosun.quitverify"
DOMAIN="$BUNDLE_ID"
APP="$WORK/BosunQuitVerify.app"
BIN="$APP/Contents/MacOS/BosunQuitVerify"
SAVED_STATE="$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks"
# The binary finds Sparkle through @executable_path/../Frameworks once it sits inside a bundle.
ln -s "$(dirname "$SRC_BIN")/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>BosunQuitVerify</string>
  <key>CFBundleName</key><string>BosunQuitVerify</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST

[ -x "$SRC_BIN" ] || { echo "✗ missing binary: $SRC_BIN — run: swift build --disable-sandbox" >&2; exit 1; }

CAF=""; APP_PID=""
stop_app() {
  if [ -n "$APP_PID" ]; then kill -9 "$APP_PID" 2>/dev/null || true; wait "$APP_PID" 2>/dev/null || true; fi
  APP_PID=""
}
cleanup() {
  stop_app
  [ -n "$CAF" ] && kill "$CAF" 2>/dev/null || true
  rm -rf "$WORK" "$SAVED_STATE" "$HOME/Library/Caches/$BUNDLE_ID" "$HOME/Library/HTTPStorages/$BUNDLE_ID"
  defaults delete "$DOMAIN" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

pause() { python3 -c "import time; time.sleep($1)"; }
fail() { echo "✗ [$THEME] $*" >&2; exit 1; }
alive() { kill -0 "$APP_PID" 2>/dev/null && [ "$(ps -o stat= -p "$APP_PID" 2>/dev/null | cut -c1)" != Z ]; }

front() {
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $APP_PID) to true" >/dev/null 2>&1 || true
  pause 0.4
}

# key <applescript> — send a keystroke ONLY while this script's app is frontmost.
key() {
  front
  local frontmost
  frontmost="$(osascript -e 'tell application "System Events" to unix id of first process whose frontmost is true' 2>/dev/null || echo 0)"
  [ "$frontmost" = "$APP_PID" ] || fail "another app is frontmost (pid $frontmost); refusing to type"
  osascript -e "tell application \"System Events\" to $1" >/dev/null 2>&1 || true
}

# launch <layout classic|missionControl> [parked workers] — start a fresh copy and wait for its window.
launch() {
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  rm -rf "$REPORTS"; mkdir -p "$REPORTS"
  defaults write "$DOMAIN" bosun.preferences \
    -data "$(printf '{"themeKey":"%s","workspaceLayout":"%s"}' "$THEME" "$1" | xxd -p | tr -d '\n')"
  BOSUN_UI_TEST=1 BOSUN_STALL_REPORT_DIR="$REPORTS" BOSUN_UI_TEST_PARK_WORKERS="${2:-0}" "$BIN" >/dev/null 2>&1 &
  APP_PID=$!
  local up=0 W
  for _ in $(seq 1 40); do
    alive || fail "app exited early (no Metal display?)"
    W=$(osascript -e "tell application \"System Events\" to tell (first process whose unix id is $APP_PID) to get item 1 of (get size of $MAIN_WINDOW)" 2>/dev/null || echo 0)
    [ "${W:-0}" -ge 1000 ] 2>/dev/null && { up=1; break; }
    pause 0.5
  done
  [ "$up" = 1 ] || fail "main window never appeared"
  if pgrep -x SecurityAgent >/dev/null; then fail "SecurityAgent (Keychain dialog) is up"; fi
  pause 1.5
}

# exits_within <seconds> — true once the app is gone, false if it still runs after <seconds>.
exits_within() {
  local tenths=$(( $1 * 10 ))
  for _ in $(seq 1 "$tenths"); do alive || { wait "$APP_PID" 2>/dev/null || true; APP_PID=""; return 0; }; pause 0.1; done
  return 1
}

reports() { ls "$REPORTS" 2>/dev/null | grep -E "^Bosun-stall-$1-.*\.txt$" || true; }

# notice — the stall notice's text, if the main window shows it.
notice() {
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $APP_PID) to get value of every static text of $MAIN_WINDOW" 2>/dev/null \
    | tr ',' '\n' | grep -c "background work is stuck" || true
}

caffeinate -dis & CAF=$!

for THEME in $THEMES; do
  echo "── $THEME"
  case "$THEME" in carbon|light) LAYOUT=missionControl ;; *) LAYOUT=classic ;; esac

  # 1. A normal ⌘Q.
  launch classic
  key 'keystroke "q" using {command down}'
  exits_within 3 || fail "⌘Q: still running after 3 s"
  [ -z "$(reports '[a-z]+')" ] || fail "⌘Q: a stall report was written on a normal quit"
  echo "  ✓ ⌘Q exits"

  # 2. A normal Quit Apple event (Dock / Activity Monitor).
  launch classic
  "$QUITAPP" "$APP_PID" >/dev/null
  exits_within 3 || fail "Quit Apple event: still running after 3 s"
  echo "  ✓ Quit Apple event exits"

  # 3. A starved pool is detected, reported and shown.
  launch "$LAYOUT" 120
  found=""
  for _ in $(seq 1 60); do found="$(reports dispatch)"; [ -n "$found" ] && break; pause 0.5; done
  [ -n "$found" ] || fail "starved ($LAYOUT): no dispatch stall report within 30 s"
  for _ in $(seq 1 20); do grep -q "Call graph" "$REPORTS/$found" 2>/dev/null && break; pause 0.5; done
  grep -q "Call graph" "$REPORTS/$found" || fail "starved: the dispatch report has no stacks"
  [ "$(notice)" -ge 1 ] || fail "starved ($LAYOUT): the stall notice isn't shown"
  read -r WX WY WW WH <<<"$(osascript -e "tell application \"System Events\" to tell (first process whose unix id is $APP_PID) to get {position, size} of $MAIN_WINDOW" | tr -d ',')"
  screencapture -x -o -R"$WX,$WY,$WW,$((WH < 200 ? WH : 200))" "$REPO/.build/quit-verify-$THEME.png" || true
  echo "  ✓ starved ($LAYOUT): report + notice"

  # 4. macOS drops the Quit Apple event while the pool is starved (informational).
  "$QUITAPP" "$APP_PID" >/dev/null
  if exits_within 3; then
    echo "  · Quit Apple event exited even while starved (macOS delivered it)"
    continue
  fi
  echo "  · Quit Apple event dropped while starved (expected: the notice tells the user to use ⌘Q)"

  # 5. ⌘Q still quits, through the watchdog, and leaves a quit report showing the parked workers. Moving
  #    the window first leaves window state for AppKit to save on quit — the save that needs a pool
  #    worker and hung forever (with nothing to save, AppKit quits without the pool).
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $APP_PID) to set position of $MAIN_WINDOW to {$((WX + 24)), $WY}" >/dev/null 2>&1 || true
  pause 1.0
  key 'keystroke "q" using {command down}'
  exits_within 10 || fail "starved: ⌘Q still running after 10 s"
  quit_report="$(reports quit)"
  [ -n "$quit_report" ] || fail "starved: no quit stall report"
  grep -q "sleep" "$REPORTS/$quit_report" || fail "starved: the quit report doesn't show the parked workers"
  echo "  ✓ starved: ⌘Q exits via the watchdog, quit report saved"
done

echo "✓ quit-verify: all themes passed"
