#!/usr/bin/env bash
#
# focus-verify.sh — end-to-end GUI test for "double-click a tile header to switch views" (issue #106),
# in every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) straight into Mission Control
# (Grid view, 2×2, tracker off), opens two more local tabs (3 tiles), and checks through the
# accessibility tree (the status line names the view: "Sessions 1–3 of 3 · …" in Grid, "Focus ·
# session N of 3" in Focus):
#   1. a single click on a tile header keeps Grid view;
#   2. a double-click on the second tile's header opens Focus with that tile as the hero (session 2);
#   3. a double-click on the hero's header goes back to Grid.
# Screenshots land in .build/focus-verify-<theme>-{grid,focus}.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunFocusVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes are sent only while this script's
# process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/focus-verify.sh            # all four themes
#   THEMES="nord" bash scripts/focus-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as activity-verify.sh.
#
# Exit 0 = every check passed in every theme. Non-zero = a hard failure (the message says which).

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunFocusVerify"
DOMAIN="BosunFocusVerify"
THEMES="${THEMES:-operator carbon nord light}"
CLICKER="$REPO/.build/clicks"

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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/focus-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/focus-verify-$THEME-fail.png" >&2
  exit 1
}

# ── click helper (compiled once, cached in .build/) ───────────────────────────────────────────────
# `clicks <n> <x> <y>`: n quick left clicks at a screen point (top-left origin, matching AX
# `position`). Each press carries its click count in `mouseEventClickState`, which is what AppKit
# turns into `NSEvent.clickCount` — a plain repeated click would arrive as two single clicks.
if [ ! -x "$CLICKER" ]; then
  SRC="$(mktemp -t clicks).swift"
  cat > "$SRC" <<'SWIFT'
import CoreGraphics
import Foundation

let argv = CommandLine.arguments
guard argv.count >= 4, let count = Int(argv[1]), let posX = Double(argv[2]), let posY = Double(argv[3]) else {
    FileHandle.standardError.write(Data("usage: clicks <n> <x> <y>\n".utf8))
    exit(2)
}
let point = CGPoint(x: posX, y: posY)
func post(_ type: CGEventType, clickState: Int64) {
    let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
    event?.setIntegerValueField(.mouseEventClickState, value: clickState)
    event?.post(tap: .cghidEventTap)
}
CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
    .post(tap: .cghidEventTap)
usleep(200_000)
for click in 1...max(1, count) {
    post(.leftMouseDown, clickState: Int64(click))
    usleep(40_000)
    post(.leftMouseUp, clickState: Int64(click))
    usleep(60_000)
}
SWIFT
  swiftc -O "$SRC" -o "$CLICKER" 2>/dev/null || { echo "✗ could not compile the click helper" >&2; exit 1; }
  rm -f "$SRC"
fi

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

# click <n> <x> <y> — n clicks, only while this script's app is frontmost.
click() {
  front
  local frontmost
  frontmost="$(osascript -e 'tell application "System Events" to unix id of first process whose frontmost is true' 2>/dev/null || echo 0)"
  [ "$frontmost" = "$APP_PID" ] || fail "another app is frontmost (pid $frontmost); refusing to click"
  "$CLICKER" "$1" "$2" "$3"
  pause 1.0
}

# texts — every window-level label as "value|x|y|w|h", one per line, in view order.
texts() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set out to ""
    repeat with t in (static texts of window 1)
      try
        set p to position of t
        set z to size of t
        set out to out & (value of t) & "|" & (item 1 of p) & "|" & (item 2 of p) & "|" & (item 1 of z) & "|" & (item 2 of z) & linefeed
      end try
    end repeat
    return out
  end tell
end tell
OSA
}

# status — the status line's position text ("Sessions 1–3 of 3 · …" or "Focus · session N of M").
status() { texts | cut -d'|' -f1 | grep -E '^(Sessions? |Focus · session )' | head -1; }

# headers — "x y" of each tile header's title (centre), sorted top-left → bottom-right. A tile header
# lays out its close "×" before its title, so the label right after each "×" is that tile's title.
headers() {
  texts | python3 -c '
import sys
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
out = []
for i, r in enumerate(rows[:-1]):
    if r[0] == "×":
        t = rows[i + 1]
        out.append((int(t[2]) + int(t[4]) // 2, int(t[1]) + 24))
for y, x in sorted(out):
    print(x, y)'
}

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  # The tolerant Preferences decoder fills every other field with its default.
  PREFS='{"themeKey":"%s","workspaceLayout":"missionControl","missionMode":"grid","missionLayout":"2x2","missionTracker":"off"}'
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
  pause 1.5

  # Three tiles: the seeded tab plus two new local tabs (⌘T is ghostty's new-tab keybind).
  key 'keystroke "t" using {command down}'; pause 1.5
  key 'keystroke "t" using {command down}'; pause 2.0
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  HEADERS="$(headers)"
  [ "$(echo "$HEADERS" | grep -c .)" -ge 3 ] || fail "expected 3 tiles, found: $(echo "$HEADERS" | tr '\n' ';')"
  read -r AX AY <<<"$(echo "$HEADERS" | sed -n 1p)"
  read -r BX BY <<<"$(echo "$HEADERS" | sed -n 2p)"
  case "$(status)" in Sessions*) ;; *) fail "should start in Grid, status reads '$(status)'" ;; esac

  # 1. A single click focuses a tile and stays in Grid.
  click 1 "$AX" "$AY"
  case "$(status)" in Sessions*) ;; *) fail "a single header click left Grid: '$(status)'" ;; esac
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/focus-verify-$THEME-grid.png"
  echo "✓ [$THEME] single click keeps Grid ('$(status)')"

  # 2. A double-click on the second tile opens Focus with it as the hero.
  click 2 "$BX" "$BY"
  [ "$(status)" = "Focus · session 2 of 3" ] || fail "double-click should open Focus on session 2, status reads '$(status)'"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/focus-verify-$THEME-focus.png"
  echo "✓ [$THEME] double-click opens Focus on that tile ('$(status)')"

  # 3. A double-click on the hero's header goes back to Grid.
  HERO="$(headers | sed -n 1p)"
  [ -n "$HERO" ] || fail "hero header not found in Focus"
  # shellcheck disable=SC2086
  click 2 $HERO
  case "$(status)" in Sessions*) ;; *) fail "double-click on the hero should return to Grid, status reads '$(status)'" ;; esac
  echo "✓ [$THEME] double-click on the hero returns to Grid ('$(status)')"
done

echo "PASS: header double-click switches Grid ↔ Focus in: $THEMES"
