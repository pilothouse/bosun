#!/usr/bin/env bash
#
# needsyoubar-verify.sh — end-to-end GUI test for the waiting sessions in Mission Control's control bar
# (issue #135), in every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) into Mission Control (2×2 grid,
# Owners off), opens two more local tabs (3 tiles: A, B, C) and checks from the accessibility tree:
#   1. C rings (`sleep 3; tput bel`) while A has focus → the bar reads "Needs you 1", a chip with C's
#      title shows in the bar, there is no "NEEDS YOU" strip, and no tile moved or changed size;
#      clicking the chip focuses C (the bell clears: "Needs you 0"), and still no tile moved;
#   2. C rings again → ⌃⌘J focuses it;
#   3. C rings again → the ▾ after "Needs you" opens a menu; its first session item focuses C;
#   4. three sessions ring with long titles in a 1100pt window → the chips that fit, then "+N" for the
#      rest, all clear of the right-hand group; "+N" opens the menu, whose item focuses a session.
# Screenshots land in .build/needsyoubar-verify-<theme>-{chip,more}.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunNeedsYouBarVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes are sent only while this script's
# process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/needsyoubar-verify.sh      # all four themes
#   THEMES="nord" bash scripts/needsyoubar-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as needsyou-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunNeedsYouBarVerify"
DOMAIN="BosunNeedsYouBarVerify"
THEMES="${THEMES:-operator carbon nord light}"
. "$REPO/scripts/lib/tools.sh"
# shellcheck source=lib/ax.sh
. "$REPO/scripts/lib/ax.sh"     # MC_* geometry shared with the other Mission Control scripts
CLICKER="$(build_tool clicks)" || exit 1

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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/needsyoubar-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/needsyoubar-verify-$THEME-fail.png" >&2
  exit 1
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

# texts — every window-level label as "value|x|y|w|h", one per line, in view order.
texts() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set out to ""
    repeat with t in (get properties of every static text of window 1)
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

# tiles — "minX headerMidY maxX title" per tile, sorted top-left → bottom-right. A tile header lays out
# its close "×" before its title, so the label right after each "×" is that tile's title.
tiles() {
  texts | python3 -c '
import sys
title_x, close_inset = int(sys.argv[1]), int(sys.argv[2])
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") >= 4]
out = []
for i, r in enumerate(rows[:-1]):
    if r[0] == "×":
        t = rows[i + 1]
        out.append((int(t[2]) + int(t[4]) // 2, int(t[1]) - title_x, int(r[1]) + close_inset, t[0]))
for y, x, mx, title in sorted(out):
    print(x, y, mx, title)' "$MC_TILE_TITLE_X" "$MC_TILE_CLOSE_INSET"
}

# geometry — the tiles without their titles (a title may change; the frames must not).
geometry() { tiles | cut -d' ' -f1-3; }

# bar_texts — labels in the control bar's row (level with "Needs you N"), "value|x|y|w|h".
bar_texts() {
  local all; all="$(texts)"
  local row; row="$(echo "$all" | awk -F'|' '$1 ~ /^Needs you [0-9]+$/ { print $3; exit }')"
  [ -n "$row" ] || return 0
  echo "$all" | awk -F'|' -v row="$row" '$3 >= row - 8 && $3 <= row + 8'
}

# chips — the waiting chips' labels: between the "Needs you" ▾ and "options ▾", not the "+N".
chips() {
  local bar; bar="$(bar_texts)"
  local from; from="$(echo "$bar" | awk -F'|' '$1 == "▾" { print $2 + $4; exit }')"
  local to; to="$(echo "$bar" | awk -F'|' '$1 == "options ▾" { print $2; exit }')"
  echo "$bar" | awk -F'|' -v from="${from:-99999}" -v to="${to:-0}" '$2 >= from && $2 + $4 <= to && $1 !~ /^[+][0-9]+$/'
}
center_of() { awk -F'|' 'NR == 1 { print int($2 + $4 / 2), int($3 + $5 / 2) }'; }

click_at() {
  front
  # shellcheck disable=SC2086
  "$CLICKER" 1 $1; pause 1.0
}

# ring_c — C rings after 3 s while A has focus. Starts with C focused (each check ends by focusing
# C again); leaves A focused.
ring_c() {
  run_in_focused "sleep 3; tput bel"
  focus_next                                   # C → A
  pause 4.5
  has_text "Needs you 1" || fail "bar should read 'Needs you 1': $(texts | cut -d'|' -f1 | grep 'Needs you' || true)"
}

expect_cleared() {
  has_text "Needs you 0" || fail "$1 should focus the waiting session (bar still reads: $(texts | cut -d'|' -f1 | grep 'Needs you' || true))"
}

expect_still() {
  [ "$(geometry)" = "$BEFORE" ] || fail "tiles moved $1:
before: $(echo "$BEFORE" | tr '\n' ';')
after:  $(geometry | tr '\n' ';')"
}

caffeinate -dis & CAF=$!

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  PREFS='{"themeKey":"%s","workspaceLayout":"missionControl","missionMode":"grid","missionLayout":"2x2","missionTracker":"off"}'
  # A clean domain per theme: step 4 shrinks the window, and its saved frame would leave the next theme
  # too narrow for even one chip.
  defaults delete "$DOMAIN" >/dev/null 2>&1 || true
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
  [ "$(tiles | grep -c .)" -ge 3 ] || fail "expected 3 tiles, found: $(tiles | tr '\n' ';')"
  BEFORE="$(geometry)"                         # C, the newest tab, has focus

  # 1. A chip in the bar; nothing moves; the chip focuses C.
  ring_c
  expect_still "when C started waiting"
  has_text "▲ NEEDS YOU" && fail "the old NEEDS YOU strip is back"
  [ "$(chips | grep -c .)" = 1 ] || fail "expected one chip in the bar: $(bar_texts | cut -d'|' -f1 | tr '\n' ';')"
  C_TITLE="$(chips | cut -d'|' -f1)"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/needsyoubar-verify-$THEME-chip.png"
  click_at "$(chips | center_of)"
  expect_cleared "clicking the chip"
  expect_still "when C stopped waiting"
  [ -z "$(chips)" ] || fail "the chip should go once C is answered: $(chips | cut -d'|' -f1)"
  echo "✓ [$THEME] chip '$C_TITLE' in the bar; click focuses it; no tile moved"

  # 2. ⌃⌘J.
  ring_c
  key 'key code 38 using {control down, command down}'; pause 1.0   # ⌃⌘J
  expect_cleared "⌃⌘J"
  echo "✓ [$THEME] ⌃⌘J focuses the waiting session"

  # 3. The ▾ menu after "Needs you".
  ring_c
  CARET="$(bar_texts | awk -F'|' '$1 == "▾"' | center_of)"
  [ -n "$CARET" ] || fail "no ▾ after 'Needs you' in the bar"
  click_at "$CARET"
  key 'key code 125'; key 'key code 36'; pause 1.0                  # ↓ (first session) ↩
  expect_cleared "the ▾ menu's session item"
  expect_still "after the menu"
  echo "✓ [$THEME] ▾ menu lists the waiting session and focuses it"

  # 4. Long titles in a narrow window: chips that fit, then "+N", clear of the right-hand group.
  osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to set size of window 1 to {1100, '"$WH"'}' >/dev/null
  pause 1.5
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  # A, B and C each set a long title, ring after 6 s and keep running (so the shell can't retitle them).
  # C keeps focus, so at least A and B are waiting (C too if a focused bell counts).
  for _ in 1 2 3; do
    focus_next                                 # C → A → B → C
    run_in_focused "printf '\\\\e]2;a-rather-long-session-title-that-needs-you\\\\a'; sleep 6; tput bel; sleep 120"
  done
  pause 7
  NEEDS="$(texts | cut -d'|' -f1 | grep '^Needs you ' || true)"
  [ "$NEEDS" = "Needs you 3" ] || [ "$NEEDS" = "Needs you 2" ] || fail "expected 2–3 waiting, bar reads '$NEEDS'"
  WAITING="${NEEDS#Needs you }"
  MORE="$(bar_texts | awk -F'|' '$1 ~ /^\+[0-9]+$/ { print $1; exit }')"
  [ -n "$MORE" ] || fail "no +N in a 1100pt bar with $WAITING long chips: $(bar_texts | cut -d'|' -f1 | tr '\n' ';')"
  SHOWN="$(chips | grep -c . || true)"
  [ "$((SHOWN + ${MORE#+}))" = "$WAITING" ] || fail "$SHOWN chips + $MORE should make $WAITING"
  MORE_RIGHT="$(bar_texts | awk -F'|' -v v="$MORE" '$1 == v { print $2 + $4; exit }')"
  OPT_LEFT="$(bar_texts | awk -F'|' '$1 == "options ▾" { print $2; exit }')"
  [ "$MORE_RIGHT" -lt "$OPT_LEFT" ] || fail "+N (right edge $MORE_RIGHT) overlaps options ▾ (x $OPT_LEFT)"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/needsyoubar-verify-$THEME-more.png"
  click_at "$(bar_texts | awk -F'|' -v v="$MORE" '$1 == v' | center_of)"
  key 'key code 125'; key 'key code 36'; pause 1.0
  AFTER="$(texts | cut -d'|' -f1 | grep '^Needs you ' || true)"
  [ "$AFTER" = "Needs you $((WAITING - 1))" ] || fail "+N's menu should focus one waiting session ($NEEDS → $AFTER)"
  echo "✓ [$THEME] $SHOWN chip(s) + $MORE in an 1100pt bar, clear of options ▾; its menu focuses a session"
done

echo "PASS: needs-you chips, ⌃⌘J and ▾ menu with no tile movement in: $THEMES"
