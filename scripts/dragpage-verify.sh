#!/usr/bin/env bash
#
# dragpage-verify.sh — end-to-end GUI test for moving a Mission Control tile to another page (issue
# #111), in every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) into Mission Control (Grid, 2×2,
# tracker off) with six local tabs, each `cd`-ed into its own folder t1…t6 so its title tells it apart:
# pages [t1 t2 t3 t4 | t5 t6 _ _]. It drives real mouse drags and checks the order from the tiles' titles
# and the status line:
#   1. dragging a tile shows page chips; dropping t1 on chip 2 moves it to the end of page 2 and shows
#      that page: [t2 t3 t4 t5 | t6 t1];
#   2. holding a dragged tile over chip 1 flips to page 1 mid-drag; dropping there moves it to the end
#      of page 1: [t2 t3 t4 t1 | t5 t6];
#   3. dropping t5 on an empty slot of page 2 moves it to the end: [... | t6 t5];
#   4. right-click t6's header → Move to page ▸ Page 1 moves it without dragging: [t2 t3 t4 t6 | t1 t5].
# Screenshots land in .build/dragpage-verify-<theme>-{chips,menu}.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunDragPageVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes and mouse events are sent only while
# this script's process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/dragpage-verify.sh         # all four themes
#   THEMES="nord" bash scripts/dragpage-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as activity-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunDragPageVerify"
DOMAIN="BosunDragPageVerify"
THEMES="${THEMES:-operator carbon nord light}"
CLICKER="$REPO/.build/clicks"
MOUSE="$REPO/.build/mousedrag"
WORK="$(mktemp -d -t dragpageverify)"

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
  rm -rf "$WORK"
  defaults delete "$DOMAIN" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

pause() { python3 -c "import time; time.sleep($1)"; }
fail() {
  echo "✗ [$THEME] $*" >&2
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/dragpage-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/dragpage-verify-$THEME-fail.png" >&2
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


# ── mouse helper (compiled once, cached in .build/) ───────────────────────────────────────────────
# `mousedrag drag <x1> <y1> <x2> <y2> <hold>`: press at (x1,y1), move in small steps to (x2,y2), wait
# `hold` seconds there (still pressed, so spring-loaded flips can fire), release.
# `mousedrag right <x> <y>`: a right click (opens a contextual menu).
if [ ! -x "$MOUSE" ] || [ "${BASH_SOURCE[0]}" -nt "$MOUSE" ]; then
  SRC="$(mktemp -t mousedrag).swift"
  cat > "$SRC" <<'SWIFT'
import CoreGraphics
import Foundation

let argv = CommandLine.arguments
func post(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)?
        .post(tap: .cghidEventTap)
}
func number(_ index: Int) -> Double { Double(argv[index]) ?? 0 }
if argv.count >= 7, argv[1] == "drag" {
    let from = CGPoint(x: number(2), y: number(3)), to = CGPoint(x: number(4), y: number(5))
    post(.mouseMoved, from); usleep(200_000)
    post(.leftMouseDown, from); usleep(150_000)
    let steps = 30
    for step in 1...steps {
        let t = Double(step) / Double(steps)
        post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
        usleep(20_000)
    }
    // Keep nudging while holding, so the app sees the cursor dwell over the target.
    let holdSteps = Int(number(6) * 10)
    for step in 0..<max(1, holdSteps) {
        post(.leftMouseDragged, CGPoint(x: to.x + Double(step % 2), y: to.y)); usleep(100_000)
    }
    post(.leftMouseUp, to)
} else if argv.count >= 4, argv[1] == "right" {
    let at = CGPoint(x: number(2), y: number(3))
    post(.mouseMoved, at); usleep(200_000)
    post(.rightMouseDown, at, .right); usleep(80_000)
    post(.rightMouseUp, at, .right)
} else {
    FileHandle.standardError.write(Data("usage: mousedrag drag x1 y1 x2 y2 hold | right x y\n".utf8))
    exit(2)
}
SWIFT
  swiftc -O "$SRC" -o "$MOUSE" 2>/dev/null || { echo "✗ could not compile the mouse helper" >&2; exit 1; }
  rm -f "$SRC"
fi

guard_front() {
  front
  local frontmost
  frontmost="$(osascript -e 'tell application "System Events" to unix id of first process whose frontmost is true' 2>/dev/null || echo 0)"
  [ "$frontmost" = "$APP_PID" ] || fail "another app is frontmost (pid $frontmost); refusing to use the mouse"
}

# shown — the tiles on screen, top-left → bottom-right, as their folder (t1…t6): "t2 t3 t4 t5".
# shown_at — the same with each header's title centre: "t2|x|y" per line.
shown_at() {
  texts | python3 -c '
import sys
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
out = []
for i, r in enumerate(rows[:-1]):
    if r[0] == "×":
        t = rows[i + 1]
        name = t[0].rstrip("/").rsplit("/", 1)[-1]
        out.append((int(t[2]) + int(t[4]) // 2, int(t[1]) + 30, name))
for y, x, name in sorted(out):
    print("%s|%d|%d" % (name, x, y))'
}
shown() { shown_at | cut -d'|' -f1 | tr '\n' ' ' | sed 's/ $//'; }
header_of() { shown_at | awk -F'|' -v n="$1" '$1==n{print $2, $3}'; }
page_text() { status | sed -nE 's/.*page ([0-9]+\/[0-9]+).*/\1/p'; }

# chip_x <page> <pages> — the screen x of a page chip mid-drag: chips sit right before the "›" arrow,
# 22pt wide with 2pt gaps (MissionBarView), so they can be aimed at before the drag reveals them.
chip_x() {
  local next; next="$(texts | awk -F'|' '$1=="›"{print $2; exit}')"
  [ -n "$next" ] || fail "the pager is not on screen"
  echo $(( next - 2 - ($2 - $1) * 24 + 11 ))
}
chip_y() { texts | awk -F'|' '$1=="›"{print int($3 + $5 / 2); exit}'; }

expect() {   # expect <description> <command…> — poll ~4 s for the command to succeed
  local what="$1"; shift
  for _ in $(seq 1 8); do "$@" && return 0; pause 0.5; done
  fail "$what — tiles on screen: '$(shown)', status: '$(status)'"
}
shows() { [ "$(shown)" = "$1" ]; }

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  for n in 1 2 3 4 5 6; do mkdir -p "$WORK/t$n"; done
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

  # Six tiles t1…t6: each shell cds into its own folder, so its title (the path) names it.
  key "keystroke \"cd $WORK/t1\""; key 'key code 36'; pause 0.6
  for n in 2 3 4 5 6; do
    key 'keystroke "t" using {command down}'; pause 1.3
    key "keystroke \"cd $WORK/t$n\""; key 'key code 36'; pause 0.6
  done
  key 'key code 126 using {control down, command down}'; pause 1.0   # ⌃⌘↑: page 1
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  expect "page 1 should show t1…t4" shows "t1 t2 t3 t4"

  # 1. drop t1 on chip 2.
  read -r HX HY <<<"$(header_of t1)"
  CX="$(chip_x 1 2)"; CY="$(chip_y)"
  guard_front
  "$MOUSE" drag "$HX" "$HY" "$CX" "$CY" 0.2
  pause 1.2
  expect "t1 should land at the end of page 2" shows "t6 t1"
  [ "$(page_text)" = "2/2" ] || fail "the grid should follow the tile to page 2, status: '$(status)'"
  echo "✓ [$THEME] drop on chip 2: page 2 now shows '$(shown)'"

  # 2. hold over chip 1 → the page flips mid-drag; drop on the chip → end of page 1.
  read -r HX HY <<<"$(header_of t1)"
  CX="$(chip_x 0 2)"; CY="$(chip_y)"
  guard_front
  # The cursor reaches the chip ~1 s in and the flip fires 0.4 s later; the release comes at ~2.5 s.
  # Look at 1.9 s: still dragging, already flipped.
  "$MOUSE" drag "$HX" "$HY" "$CX" "$CY" 1.5 &
  DRAG=$!
  pause 1.9
  screencapture -x -o -R"$WX,$WY,$WW,120" "$REPO/.build/dragpage-verify-$THEME-chips.png"
  [ "$(page_text)" = "1/2" ] || fail "holding over chip 1 should flip to page 1 mid-drag, status: '$(status)'"
  wait "$DRAG" || true
  pause 1.2
  expect "t1 should land at the end of page 1" shows "t2 t3 t4 t1"
  echo "✓ [$THEME] hold on chip 1 flips mid-drag; drop: page 1 now shows '$(shown)'"

  # 3. drop t5 on an empty slot of page 2.
  key 'key code 125 using {control down, command down}'; pause 1.0   # ⌃⌘↓: page 2
  expect "page 2 should show t5 t6" shows "t5 t6"
  read -r HX HY <<<"$(header_of t5)"
  read -r T6X T6Y <<<"$(header_of t6)"
  guard_front
  "$MOUSE" drag "$HX" "$HY" "$T6X" "$((T6Y + (T6Y - WY) ))" 0.3   # the slot under t6 (row 2)
  pause 1.2
  expect "t5 should move to the end (the empty slot)" shows "t6 t5"
  echo "✓ [$THEME] drop on an empty slot: page 2 now shows '$(shown)'"

  # 4. right-click t6 → Move to page ▸ Page 1.
  read -r HX HY <<<"$(header_of t6)"
  guard_front
  "$MOUSE" right "$HX" "$HY"
  pause 0.8
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/dragpage-verify-$THEME-menu.png"
  key 'key code 125'; key 'key code 124'; pause 0.4   # ↓ "Move to page", → opens Page 1 / Page 2
  key 'key code 36'; pause 1.2
  expect "t6 should move to page 1 through the menu" shows "t2 t3 t4 t6"
  echo "✓ [$THEME] header menu Move to page ▸ Page 1: page 1 now shows '$(shown)'"
done

echo "PASS: drag a tile to another page (chip drop, chip flip, empty slot, header menu) in: $THEMES"
