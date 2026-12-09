#!/usr/bin/env bash
#
# titlebar-verify.sh — GUI check that the title bar shows only the active console's title (issue #108),
# in every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1, seeded data with a repo
# selected, so the old `/ owner/repo` breadcrumb would show) and reads the labels in the title-bar band
# from the accessibility tree:
#   1. exactly one label sits in the title bar, next to the sidebar toggle;
#   2. no `/` separator and no `owner/repo` scope label;
#   3. after ⌘T opens a new tab, the title bar still has exactly one label.
# Screenshots land in .build/titlebar-verify-<theme>.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunTitlebarVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes are sent only while this script's
# process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/titlebar-verify.sh         # all four themes
#   THEMES="nord" bash scripts/titlebar-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as activity-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunTitlebarVerify"
DOMAIN="BosunTitlebarVerify"
THEMES="${THEMES:-operator carbon nord light}"
TITLEBAR_HEIGHT=34   # BosunView sets the title bar to z(34); the default zoom is 1

[ -x "$SRC_BIN" ] || { echo "✗ missing binary: $SRC_BIN — run: swift build --disable-sandbox" >&2; exit 1; }

CAF=""; APP_PID=""
stop_app() {
  if [ -n "$APP_PID" ]; then kill "$APP_PID" 2>/dev/null || true; wait "$APP_PID" 2>/dev/null || true; fi
  APP_PID=""
}
cleanup() {
  stop_app
  [ -n "$CAF" ] && kill "$CAF" 2>/dev/null || true
  rm -f "$BIN"
  defaults delete "$DOMAIN" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

pause() { python3 -c "import time; time.sleep($1)"; }
fail() {
  echo "✗ [$THEME] $*" >&2
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/titlebar-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/titlebar-verify-$THEME-fail.png" >&2
  exit 1
}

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

# titlebar_labels — the values of the window-level labels whose centre lies in the title-bar band.
titlebar_labels() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set top to item 2 of (get position of window 1)
    set out to ""
    repeat with t in (get properties of every static text of window 1)
      try
        set p to position of t
        set z to size of t
        if ((item 2 of p) + ((item 2 of z) div 2)) < (top + $TITLEBAR_HEIGHT) then
          set out to out & (value of t) & linefeed
        end if
      end try
    end repeat
    return out
  end tell
end tell
OSA
}

# check <step> — exactly one non-empty label in the title bar, with no breadcrumb.
check() {
  local labels count
  labels="$(titlebar_labels | grep -v '^$' || true)"
  count="$(printf '%s\n' "$labels" | grep -c . || true)"
  [ "$count" = 1 ] || fail "$1: expected one title-bar label, found $count: $(printf '%s' "$labels" | tr '\n' ';')"
  # The console title is often a path, so only a lone "/" label marks the old breadcrumb separator.
  printf '%s\n' "$labels" | grep -qx '/' && fail "$1: the title bar still shows a breadcrumb: $labels"
  echo "✓ [$THEME] $1: title bar shows only '$labels'"
}

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  PREFS='{"themeKey":"%s"}'
  defaults write "$DOMAIN" bosun.preferences -data "$(printf "$PREFS" "$THEME" | xxd -p | tr -d '\n')"

  BOSUN_UI_TEST=1 "$BIN" >/dev/null 2>&1 &
  APP_PID=$!

  main_up=0
  for _ in $(seq 1 40); do
    ps -p "$APP_PID" >/dev/null 2>&1 || { echo "✗ app exited early (no Metal display?)" >&2; exit 1; }
    W=$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get item 1 of (get size of window 1)' 2>/dev/null || echo 0)
    [ "${W:-0}" -ge 1000 ] 2>/dev/null && { main_up=1; break; }
    pause 0.5
  done
  [ "$main_up" = 1 ] || fail "main window never appeared"
  if pgrep -x SecurityAgent >/dev/null; then fail "SecurityAgent (Keychain dialog) is up"; fi
  echo "── $THEME (pid $APP_PID)"
  pause 2.0
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"

  check "launch (repo selected)"
  key 'keystroke "t" using {command down}'; pause 1.5
  check "new tab"
  screencapture -x -o -R"$WX,$WY,$WW,$((TITLEBAR_HEIGHT + 40))" "$REPO/.build/titlebar-verify-$THEME.png"
done

echo "PASS: title bar shows only the console title in: $THEMES"
