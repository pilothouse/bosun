#!/usr/bin/env bash
#
# focuslist-verify.sh — end-to-end GUI test for Focus view's session list (issue #110), in every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) into Mission Control's Focus
# view, opens three more local tabs (4 sessions), and checks through the accessibility tree and real
# pixels:
#   1. the list keeps the focused session: "SESSIONS · 4", four cards;
#   2. exactly one card looks selected (its background differs from the rest), and it is the hero
#      named in the status line ("Focus · session N of 4");
#   3. ⌃⌘← moves the selection with the hero;
#   4. a card's × asks first: Escape (Cancel) keeps the session and the hero;
#   5. confirming closes that session and leaves the hero alone;
#   6. closing the hero's own card makes another session the hero, selected in the list.
# Screenshots land in .build/focuslist-verify-<theme>.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunFocusListVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes and clicks are sent only while this
# script's process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/focuslist-verify.sh        # all four themes
#   THEMES="nord" bash scripts/focuslist-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as activity-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunFocusListVerify"
DOMAIN="BosunFocusListVerify"
THEMES="${THEMES:-operator carbon nord light}"
CLICKER="$REPO/.build/clicks"
PIXELAVG="$REPO/.build/pixelavg"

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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/focuslist-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/focuslist-verify-$THEME-fail.png" >&2
  exit 1
}

# ── click helper (compiled once, cached in .build/) ───────────────────────────────────────────────
# `clicks <n> <x> <y>`: n quick left clicks at a screen point (top-left origin, matching AX
# `position`). Each press carries its click count in `mouseEventClickState`, which is what AppKit
# turns into `NSEvent.clickCount` — a plain repeated click would arrive as two single clicks.
if [ ! -x "$CLICKER" ] || [ "${BASH_SOURCE[0]}" -nt "$CLICKER" ]; then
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
// `clicks 0 <x> <y>` only moves the cursor (to park it off a hover effect).
for click in stride(from: 1, through: count, by: 1) {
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


# ── pixel helper (compiled once, cached in .build/; same as color-verify.sh) ─────────────────────
if [ ! -x "$PIXELAVG" ] || [ "${BASH_SOURCE[0]}" -nt "$PIXELAVG" ]; then
  SRC="$(mktemp -t pixelavg).swift"
  cat > "$SRC" <<'SWIFT'
import AppKit

// Average color of a PNG (a `screencapture -R` crop), printed as `rrggbb` in sRGB.
let args = CommandLine.arguments
guard args.count == 2, let image = NSImage(contentsOfFile: args[1]),
      let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else {
    FileHandle.standardError.write(Data("usage: pixelavg <png>\n".utf8))
    exit(2)
}
var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
for y in 0..<rep.pixelsHigh {
    for x in 0..<rep.pixelsWide {
        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        red += c.redComponent; green += c.greenComponent; blue += c.blueComponent; count += 1
    }
}
print(String(format: "%02x%02x%02x", Int((red / count * 255).rounded()),
             Int((green / count * 255).rounded()), Int((blue / count * 255).rounded())))
SWIFT
  swiftc -O "$SRC" -o "$PIXELAVG" 2>/dev/null || { echo "✗ could not compile the pixel helper" >&2; exit 1; }
  rm -f "$SRC"
fi

# sample <x,y,w,h> — the average color of a screen rect (top-left origin, points) as rrggbb.
sample() {
  local png; png="$(mktemp -t focuslistverify).png"
  screencapture -x -o -R"$1" "$png"
  "$PIXELAVG" "$png"
  rm -f "$png"
}

# list_texts — the labels inside the session list (the rightmost scroll area), as "value|x|y|w|h".
list_texts() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set best to missing value
    set bestX to -1
    repeat with sa in (scroll areas of window 1)
      set p to position of sa
      if (item 1 of p) > bestX then
        set bestX to item 1 of p
        set best to sa
      end if
    end repeat
    set out to ""
    if best is not missing value then
      repeat with t in (static texts of best)
        try
          set p to position of t
          set z to size of t
          set out to out & (value of t) & "|" & (item 1 of p) & "|" & (item 2 of p) & "|" & (item 1 of z) & "|" & (item 2 of z) & linefeed
        end try
      end repeat
    end if
    return out
  end tell
end tell
OSA
}

# cards — one line per card, top to bottom: "closeX closeY cardX cardY" (the × centre, and the card's
# top-left from its title label, which sits 22pt in and 7pt down).
cards() {
  list_texts | python3 -c '
import sys
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
closes = sorted((int(r[2]) + int(r[4]) // 2, int(r[1]) + int(r[3]) // 2) for r in rows if r[0] == "×")
for cy, cx in closes:
    band = [r for r in rows if r[0] != "×" and abs(int(r[2]) + int(r[4]) // 2 - cy) <= 23]
    title = min(band, key=lambda r: int(r[2]))
    print(cx, cy, int(title[1]) - 22, int(title[2]) - 7)'
}

# selected_row — the 1-based row whose background stands apart from the list's own background (sampled
# just below the last card), or 0 if none does. Unselected cards sit a few levels off the panel; the
# selected one carries the accent tint.
selected_row() {
  # Park the cursor on the status line first: a hovered card is lighter, and would read as selected.
  local sx sy; read -r sx sy <<<"$(texts | awk -F'|' '$1 ~ /^Focus · session /{print int($2 + 10), int($3 + $5 / 2); exit}')"
  [ -n "$sx" ] && "$CLICKER" 0 "$sx" "$sy" && pause 0.4
  local colors=() cx cy x y lastx=0 lasty=0
  while read -r cx cy x y; do
    colors+=("$(sample "$((x + 3)),$((y + 30)),4,8")")
    lastx="$x"; lasty="$y"
  done <<<"$(cards)"
  local panel; panel="$(sample "$((lastx + 3)),$((lasty + 70)),4,8")"
  python3 - "$panel" "${colors[@]}" <<'PY'
import sys
panel = [int(sys.argv[1][i:i + 2], 16) for i in (0, 2, 4)]
cs = [[int(c[i:i + 2], 16) for i in (0, 2, 4)] for c in sys.argv[2:]]
def d(a, b): return sum(abs(x - y) for x, y in zip(a, b))
off = [d(c, panel) for c in cs]
best = max(range(len(cs)), key=lambda i: off[i])
rest = [o for i, o in enumerate(off) if i != best]
result = best + 1 if off[best] >= 15 and all(o <= off[best] - 10 for o in rest) else 0
if result == 0: sys.stderr.write("selected_row: panel=%s cards=%s off=%s\n" % (sys.argv[1], sys.argv[2:], off))
print(result)
PY
}

hero_index() { status | sed -nE 's/^Focus · session ([0-9]+) of [0-9]+.*/\1/p'; }
total() { status | sed -nE 's/^Focus · session [0-9]+ of ([0-9]+).*/\1/p'; }
heading() { texts | cut -d'|' -f1 | grep -E '^SESSIONS · ' | head -1; }
close_row() { local cx cy; read -r cx cy _ <<<"$(cards | sed -n "${1}p")"; click 1 "$cx" "$cy"; pause 0.8; }

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  PREFS='{"themeKey":"%s","workspaceLayout":"missionControl","missionMode":"focus","missionLayout":"2x2","missionTracker":"off"}'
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
  for _ in 1 2 3; do key 'keystroke "t" using {command down}'; pause 1.3; done
  pause 1.0
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"

  # 1. the hero stays listed.
  [ "$(heading)" = "SESSIONS · 4" ] || fail "the list should hold all 4 sessions, heading reads '$(heading)'"
  [ "$(cards | grep -c .)" = 4 ] || fail "expected 4 cards, found $(cards | grep -c .)"
  echo "✓ [$THEME] list keeps the focused session: '$(heading)', 4 cards"

  # 2. exactly one selected card, and it is the hero.
  HERO="$(hero_index)"
  [ "$(selected_row)" = "$HERO" ] || fail "selected card should be row $HERO (the hero), looks like row $(selected_row)"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/focuslist-verify-$THEME.png"
  echo "✓ [$THEME] card $HERO looks selected and is the hero ('$(status)')"

  # 3. the selection follows the hero.
  key 'key code 123 using {control down, command down}'; pause 1.0   # ⌃⌘←
  HERO="$(hero_index)"
  [ "$(selected_row)" = "$HERO" ] || fail "after ⌃⌘← the selected card should be row $HERO, looks like row $(selected_row)"
  echo "✓ [$THEME] ⌃⌘← moves the selection to card $HERO"

  # 4. × asks first; Cancel keeps everything as it was.
  OTHER=1; [ "$HERO" = 1 ] && OTHER=2
  close_row "$OTHER"
  key 'key code 53'; pause 1.0   # Escape = Cancel
  [ "$(total)" = 4 ] || fail "Cancel should keep all 4 sessions, status reads '$(status)'"
  [ "$(hero_index)" = "$HERO" ] || fail "× + Cancel should not switch the hero ('$(status)')"
  echo "✓ [$THEME] × asks first; Cancel keeps the session and the hero"

  # 5. confirming closes that session; the hero stays the hero.
  close_row "$OTHER"
  key 'key code 36'; pause 1.5   # Return = Close
  [ "$(total)" = 3 ] || fail "Close should leave 3 sessions, status reads '$(status)'"
  [ "$(heading)" = "SESSIONS · 3" ] || fail "heading should read 'SESSIONS · 3', reads '$(heading)'"
  HERO="$(hero_index)"
  [ "$(selected_row)" = "$HERO" ] || fail "after closing another card the hero's card should stay selected"
  echo "✓ [$THEME] Close removes that session; the hero stays selected ('$(status)')"

  # 6. closing the hero's own card hands focus to another session, selected in the list.
  close_row "$HERO"
  key 'key code 36'; pause 1.5
  [ "$(total)" = 2 ] || fail "closing the hero should leave 2 sessions, status reads '$(status)'"
  HERO="$(hero_index)"
  [ "$(selected_row)" = "$HERO" ] || fail "the new hero's card should be selected (row $HERO), looks like row $(selected_row)"
  echo "✓ [$THEME] closing the hero's card makes session $HERO the hero, selected"
done

echo "PASS: Focus session list (hero kept + selected, follows focus, × confirms, close) in: $THEMES"
