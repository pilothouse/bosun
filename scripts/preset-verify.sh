#!/usr/bin/env bash
#
# preset-verify.sh — end-to-end GUI test for the dense Mission Control grid presets (issue #107), in
# every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) into Mission Control (Grid,
# 3×3, tracker off), opens five more local tabs (6 tiles), and checks:
#   1. ⌃⌘= steps 3×3 → 4×3 → 5×3 → 4×4 → 4×5 and stops there; ⌃⌘− steps back. Each step is read
#      from the status line ("· 4×3") AND from the tiles on screen: the first row holds `columns` tiles,
#      and the row pitch scales with 1/rows (4×3 : 4×4 : 4×5 = 1/3 : 1/4 : 1/5);
#   2. the dense "▾" button opens a menu of the four dense presets, and picking one applies it;
#   3. at the minimum window width (1100pt, sidebar shown) with the pager showing, the bar's left
#      group (views, presets, filters) never overlaps its right group (pager, options).
# Screenshots land in .build/preset-verify-<theme>-{4x5,menu,narrow}.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunPresetVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes and clicks are sent only while this
# script's process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/preset-verify.sh           # all four themes
#   THEMES="nord" bash scripts/preset-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as activity-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunPresetVerify"
DOMAIN="BosunPresetVerify"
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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/preset-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/preset-verify-$THEME-fail.png" >&2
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


# shape — "columns rowPitch" read from the tiles on screen: how many tile headers share the first row,
# and the vertical distance from the first row to the second (0 when there is one row).
shape() {
  texts | python3 -c '
import sys
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
ys = []
for i, r in enumerate(rows[:-1]):
    if r[0] == "×":
        t = rows[i + 1]
        ys.append(int(t[2]) + int(t[4]) // 2)
ys.sort()
first = [y for y in ys if abs(y - ys[0]) <= 3]
rest = [y for y in ys if y - ys[0] > 3]
print(len(first), (rest[0] - ys[0]) if rest else 0)'
}

layout() { status | sed -E 's/.* · //'; }

# step <key code> <expected layout> — press ⌃⌘<key> and check the status line names the layout.
step() {
  key "key code $1 using {control down, command down}"; pause 1.2
  [ "$(layout)" = "$2" ] || fail "expected layout $2 after the step, status reads '$(status)'"
}

# expect_columns <n> — the first row on screen holds n tiles.
expect_columns() {
  local columns
  read -r columns _ <<<"$(shape)"
  [ "$columns" = "$1" ] || fail "$(layout): expected $1 tiles in the first row, found $columns"
}

pitch() { local p; read -r _ p <<<"$(shape)"; echo "$p"; }

# ratio_near <a> <b> <expected> — a/b within 10% of expected.
ratio_near() { python3 -c "import sys; r=$1/$2; sys.exit(0 if abs(r-$3)/$3 < 0.10 else 1)"; }

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  # The tolerant Preferences decoder fills every other field with its default.
  PREFS='{"themeKey":"%s","workspaceLayout":"missionControl","missionMode":"grid","missionLayout":"3x3","missionTracker":"off"}'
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

  # Six tiles: the seeded tab plus five new local tabs (⌘T is ghostty's new-tab keybind).
  for _ in 1 2 3 4 5; do key 'keystroke "t" using {command down}'; pause 1.2; done
  pause 1.0
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  [ "$(layout)" = "3×3" ] || fail "should start at 3×3, status reads '$(status)'"

  # 1. Step up through the dense presets (= is key code 24, − is 27).
  step 24 "4×3"; expect_columns 4; P43="$(pitch)"
  step 24 "5×3"; expect_columns 5
  step 24 "4×4"; expect_columns 4; P44="$(pitch)"
  step 24 "4×5"; expect_columns 4; P45="$(pitch)"
  ratio_near "$P43" "$P44" 1.3333 || fail "row pitch 4×3 ($P43) vs 4×4 ($P44) should be 4:3"
  ratio_near "$P44" "$P45" 1.25 || fail "row pitch 4×4 ($P44) vs 4×5 ($P45) should be 5:4"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/preset-verify-$THEME-4x5.png"
  step 24 "4×5"
  step 27 "4×4"
  echo "✓ [$THEME] ⌃⌘= / ⌃⌘− step through 4×3, 5×3, 4×4, 4×5 (row pitch $P43 : $P44 : $P45) and stop at 4×5"

  # 2. The dense menu: its button sits 35pt left of the "All" filter pill (2pt gap + 14pt spacer + half
  #    of the 38pt button). Down ×2 + Return picks its second item, 5×3.
  ALL="$(texts | awk -F'|' '$1 ~ /^All [0-9]+$/{print $2, $3+$5/2}')"
  [ -n "$ALL" ] || fail "the All filter pill is not on screen"
  read -r ALLX ALLY <<<"$ALL"
  click 1 "$((ALLX - 35))" "${ALLY%.*}"
  screencapture -x -o -R"$WX,$WY,$WW,300" "$REPO/.build/preset-verify-$THEME-menu.png"
  key 'key code 125'; key 'key code 125'; key 'key code 36'; pause 1.2
  [ "$(layout)" = "5×3" ] || fail "picking 5×3 from the dense menu should apply it, status reads '$(status)'"
  expect_columns 5
  echo "✓ [$THEME] dense ▾ menu applies 5×3"

  # 3. Minimum window width with the pager showing (1×1 → six pages): left and right groups don't touch.
  osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to set size of window 1 to {1100, 720}' >/dev/null 2>&1 || true
  pause 1.0
  for _ in 1 2 3 4 5 6 7 8 9; do key 'key code 27 using {control down, command down}'; pause 0.3; done
  pause 1.0
  [ "$(layout)" = "1" ] || fail "should be at 1×1 for the pager check, status reads '$(status)'"
  OVERLAP="$(texts | python3 -c '
import sys
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
bar = [r for r in rows if r[0] in ("Grid", "Focus", "‹", "›", "options ▾") or r[0].startswith(("All ", "Working ", "Needs you "))]
if not any(r[0] == "‹" for r in bar):
    print("no pager"); sys.exit()
left = max(int(r[1]) + int(r[3]) for r in bar if r[0] in ("Grid", "Focus") or r[0].startswith(("All ", "Working ", "Needs you ")))
right = min(int(r[1]) for r in bar if r[0] in ("‹", "›", "options ▾"))
print("ok" if left < right else "overlap %d >= %d" % (left, right))')"
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  screencapture -x -o -R"$WX,$WY,$WW,120" "$REPO/.build/preset-verify-$THEME-narrow.png"
  [ "$OVERLAP" = "ok" ] || fail "bar at 1100pt with the pager: $OVERLAP"
  echo "✓ [$THEME] bar fits at the minimum window width with the pager showing"
done

echo "PASS: dense grid presets (step, shape, menu, narrow bar) in: $THEMES"
