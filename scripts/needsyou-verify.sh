#!/usr/bin/env bash
#
# needsyou-verify.sh — end-to-end GUI test for Mission Control's Highlight "needs you" (issue #112), in
# every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) into Mission Control (2×2 grid,
# tracker off, "Highlight activity" ON, Highlight "needs you" ON, busy shell hook ON), opens two more
# local tabs (3 tiles: A, B, C), and checks from real pixels and the accessibility tree:
#   1. C runs `sleep 3; tput bel` while A has focus → the bar reads "Needs you 1" and C's outline
#      turns amber — not the green "done" it would get from Highlight activity (attention wins);
#   2. focusing C clears it: the outline is plain again;
#   3. Focus view: C's card in the session list gets the amber outline too (pixels of its left edge);
#   4. toggle off (options ▾ → Highlight "needs you") → a waiting tile keeps a plain outline.
# Screenshots land in .build/needsyou-verify-<theme>-{amber,focus,off}.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunNeedsYouVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes are sent only while this script's
# process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/needsyou-verify.sh         # all four themes
#   THEMES="nord" bash scripts/needsyou-verify.sh
#
# Needs a real, unlocked GUI session, a zsh login shell ($SHELL) for the busy hook, plus Accessibility
# + Automation permission for the controlling terminal — same as activity-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunNeedsYouVerify"
DOMAIN="BosunNeedsYouVerify"
THEMES="${THEMES:-operator carbon nord light}"
LEFTCLICK="$REPO/.build/leftclick"
PIXELAVG="$REPO/.build/pixelavg"

[ -x "$SRC_BIN" ] || { echo "✗ missing binary: $SRC_BIN — run: swift build --disable-sandbox" >&2; exit 1; }
case "${SHELL:-}" in *zsh) ;; *) echo "✗ the busy hook needs a zsh \$SHELL (got '${SHELL:-}')" >&2; exit 1 ;; esac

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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/needsyou-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/needsyou-verify-$THEME-fail.png" >&2
  exit 1
}

# ── helpers (compiled once, cached in .build/) ────────────────────────────────────────────────────
if [ ! -x "$LEFTCLICK" ]; then
  SRC="$(mktemp -t leftclick).swift"
  cat > "$SRC" <<'SWIFT'
import CoreGraphics
import Foundation

// Synthesise a left click at a screen point (top-left origin, matching AX `position`).
let argv = CommandLine.arguments
guard argv.count >= 3, let posX = Double(argv[1]), let posY = Double(argv[2]) else {
    FileHandle.standardError.write(Data("usage: leftclick <x> <y>\n".utf8))
    exit(2)
}
let point = CGPoint(x: posX, y: posY)
func post(_ type: CGEventType) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
        .post(tap: .cghidEventTap)
}
post(.mouseMoved)
usleep(200_000)
post(.leftMouseDown)
usleep(100_000)
post(.leftMouseUp)
SWIFT
  swiftc -O "$SRC" -o "$LEFTCLICK" 2>/dev/null || { echo "✗ could not compile the click helper" >&2; exit 1; }
  rm -f "$SRC"
fi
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
  local png; png="$(mktemp -t needsyouverify).png"
  screencapture -x -o -R"$1" "$png"
  "$PIXELAVG" "$png"
  rm -f "$png"
}

# dist <hex> <hex> — summed per-channel distance (0…765).
dist() {
  python3 -c "a,b='$1','$2'; print(sum(abs(int(a[i:i+2],16)-int(b[i:i+2],16)) for i in (0,2,4)))"
}

# channel <hex> <r|g|b> — one channel as 0…255.
channel() {
  python3 -c "s='$1'; print(int(s[{'r':0,'g':2,'b':4}['$2']:][:2],16))"
}

front() {
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $APP_PID) to true" >/dev/null 2>&1 || true
  pause 0.4
}

# key <applescript> — send a keystroke ONLY while this script's app is frontmost, so it can never land
# in another app (or in a Bosun you are using).
key() {
  front
  local frontmost
  frontmost="$(osascript -e 'tell application "System Events" to unix id of first process whose frontmost is true' 2>/dev/null || echo 0)"
  [ "$frontmost" = "$APP_PID" ] || fail "another app is frontmost (pid $frontmost); refusing to type"
  osascript -e "tell application \"System Events\" to $1" >/dev/null 2>&1 || true
}

run_in_focused() { key "keystroke \"$1\""; key "key code 36"; }
focus_next() { key 'key code 124 using {control down, command down}'; pause 0.6; }      # ⌃⌘→
focus_previous() { key 'key code 123 using {control down, command down}'; pause 0.6; }  # ⌃⌘←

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

has_text() { texts | cut -d'|' -f1 | grep -qx "$1"; }

# tiles — "minX headerMidY maxX" per tile, sorted top-left → bottom-right. A tile header lays out its
# close "×" before its title, so the label right after each "×" is that tile's title, drawn 20pt in
# from the tile's left edge; the "×" sits 20pt in from the right edge.
tiles() {
  texts | python3 -c '
import sys
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
out = []
for i, r in enumerate(rows[:-1]):
    if r[0] == "×":
        t = rows[i + 1]
        out.append((int(t[2]) + int(t[4]) // 2, int(t[1]) - 20, int(r[1]) + 20))
for y, x, mx in sorted(out):
    print(x, y, mx)'
}

caffeinate -dis & CAF=$!

is_amber() { python3 -c "s='$1'; r,g,b=(int(s[i:i+2],16) for i in (0,2,4)); exit(0 if r>b+40 and g>b+15 else 1)"; }
border() { echo "$1,$(($2 + 60)),2,40"; }
# amber_vs <sample> <plain> — warmer than the plain outline by a clear margin. Relative, because the
# outline pulses between full and 45 % alpha, so its absolute color depends on when it is sampled.
amber_vs() {
  python3 -c "
a='$1'; p='$2'
r,g,b=(int(a[i:i+2],16) for i in (0,2,4)); pr,pg,pb=(int(p[i:i+2],16) for i in (0,2,4))
exit(0 if (r-b)-(pr-pb) >= 30 and (g-b)-(pg-pb) >= 10 else 1)"
}

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  PREFS='{"themeKey":"%s","workspaceLayout":"missionControl","missionMode":"grid","missionLayout":"2x2","missionTracker":"off","missionHighlightActivity":true,"missionHighlightAttention":true,"terminalBusySpinner":true}'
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

  key 'keystroke "t" using {command down}'; pause 1.5
  key 'keystroke "t" using {command down}'; pause 2.0
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  TILES="$(tiles)"
  [ "$(echo "$TILES" | grep -c .)" -ge 3 ] || fail "expected 3 tiles, found: $(echo "$TILES" | tr '\n' ';')"
  read -r BX BY _ <<<"$(echo "$TILES" | sed -n 2p)"
  read -r CX CY _ <<<"$(echo "$TILES" | sed -n 3p)"

  # 1. C (focused, newest) rings after 3 s while A has focus → amber, and attention beats "done".
  run_in_focused "sleep 3; tput bel"
  focus_next                                   # C → A
  pause 5
  has_text "Needs you 1" || fail "bar should read 'Needs you 1': $(texts | cut -d'|' -f1 | grep 'Needs you')"
  C_BORDER="$(sample "$(border "$CX" "$CY")")"; B_BORDER="$(sample "$(border "$BX" "$BY")")"
  amber_vs "$C_BORDER" "$B_BORDER" || fail "the waiting tile's outline $C_BORDER should be amber (plain is $B_BORDER)"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/needsyou-verify-$THEME-amber.png"
  echo "✓ [$THEME] waiting tile: amber outline $C_BORDER (plain $B_BORDER), 'Needs you 1'"

  # 3. Focus view (⌃⌘2): C's card carries the amber outline (A is the hero, C is in the list).
  key 'keystroke "2" using {control down, command down}'; pause 1.5
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/needsyou-verify-$THEME-focus.png"
  # The waiting card's meta line reads "needs you"; the card's left edge (its outline) is 22pt left of it.
  META="$(osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    repeat with sa in (scroll areas of window 1)
      repeat with t in (static texts of sa)
        try
          if (value of t) is "needs you" then
            set p to position of t
            return ((item 1 of p) as string) & " " & ((item 2 of p) as string)
          end if
        end try
      end repeat
    end repeat
  end tell
end tell
OSA
)"
  [ -n "$META" ] || fail "Focus view's list has no 'needs you' card"
  read -r MX MY <<<"$META"
  EDGE="$(sample "$((MX - 22)),$((MY - 15)),1,12")"
  is_amber "$EDGE" || fail "the waiting card's outline $EDGE should be amber"
  echo "✓ [$THEME] Focus view: the waiting card has an amber outline ($EDGE)"
  key 'keystroke "1" using {control down, command down}'; pause 1.5

  # 2. focusing C clears it.
  focus_previous                               # A → C
  pause 1
  C_BORDER="$(sample "$(border "$CX" "$CY")")"; B_BORDER="$(sample "$(border "$BX" "$BY")")"
  amber_vs "$C_BORDER" "$B_BORDER" && fail "the outline should clear once the tile has focus ($C_BORDER)"
  has_text "Needs you 0" || fail "bar should read 'Needs you 0' after focusing"
  echo "✓ [$THEME] focus clears it ($C_BORDER)"

  # 4. toggle off: options ▾ → 4th item (Repo ▸, Group by repo, Highlight activity, Highlight "needs you").
  OPT="$(texts | awk -F'|' '$1=="options ▾"{print $2+$4/2, $3+$5/2}')"
  STATUS="$(texts | awk -F'|' '$1 ~ /^Sessions? /{print $2+$4/2, $3+$5/2}')"
  front
  # shellcheck disable=SC2086
  "$LEFTCLICK" $STATUS || true; pause 0.5
  # shellcheck disable=SC2086
  "$LEFTCLICK" $OPT; pause 0.8
  for _ in 1 2 3 4; do key 'key code 125'; done
  key 'key code 36'; pause 1.0
  run_in_focused "sleep 3; tput bel"
  focus_next
  pause 5
  has_text "Needs you 1" || fail "bar should read 'Needs you 1' again"
  C_BORDER="$(sample "$(border "$CX" "$CY")")"; B_BORDER="$(sample "$(border "$BX" "$BY")")"
  amber_vs "$C_BORDER" "$B_BORDER" && fail "with Highlight \"needs you\" off, the outline should not be amber ($C_BORDER)"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/needsyou-verify-$THEME-off.png"
  echo "✓ [$THEME] off: waiting tile keeps a non-amber outline ($C_BORDER)"
done

echo "PASS: Highlight \"needs you\" (amber, beats done, clears on focus, off) in: $THEMES"
