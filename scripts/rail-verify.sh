#!/usr/bin/env bash
#
# rail-verify.sh — end-to-end GUI test for the connection rail with 1,000 connections (issue #153), in
# every theme.
#
# It launches the app in UI-test mode (BOSUN_UI_TEST=1) with BOSUN_UI_TEST_CONNECTIONS=1000, which adds
# node-0001…node-1000 to the seed: twenty per folder ("Fleet 01"…"Fleet 49"), the last twenty ungrouped,
# node-0250 and node-0750 favorites (UITestFixtures.bulkConnections). For each theme it checks, through
# the accessibility tree and real mouse and key events:
#   1. the rail holds views only for the rows near its viewport, not for all ~1,000;
#   2. a click on a folder header collapses it and another expands it; a double-click renames it inline;
#   3. dragging a row above its neighbour reorders the folder;
#   4. dragging a folder's last row onto the next folder's header moves it into that folder;
#   5. typing in the search field filters the rows, and Esc clears the filter;
#   6. after scrolling to the end the last rows are there and clickable: a click selects (the row shows
#      its accent bar, the row selected before loses it), and the selection survives scrolling away and
#      back;
#   7. a row's right-click menu works (Duplicate), also when the right-click or a Control-click lands on
#      the row's star (which must not toggle the favorite), and a folder header's right-click menu
#      offers Rename.
# A screenshot lands in .build/rail-verify-<theme>.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunRailVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences, connections and any running Bosun are never touched (UI-test mode keeps connections in
# memory); clicks and keystrokes are sent only while this script's process is frontmost, and only that
# process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/rail-verify.sh             # all four themes
#   THEMES="nord" bash scripts/rail-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as color-verify.sh.
#
# Exit 0 = every check passed in every theme. Non-zero = a hard failure (the message says which).

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunRailVerify"
DOMAIN="BosunRailVerify"
THEMES="${THEMES:-operator carbon nord light}"
CONNECTIONS=1000
# Labels the rail may hold at once: the rows on screen plus a margin, and every folder header (which stay
# in the tree while scrolled out). Building every row would be over 3,000.
MAX_RAIL_LABELS=600
# The app's main window, by subrole. Never `window 1`: that is whichever of the app's windows is in
# front, and macOS can put a transient one of its own there (see tailscale-verify.sh).
MAIN_WINDOW='(first window whose subrole is "AXStandardWindow")'
. "$REPO/scripts/lib/tools.sh"
# shellcheck source=lib/ax.sh
. "$REPO/scripts/lib/ax.sh"     # RAIL_STRIPE_X / RAIL_PLAIN_X
CLICKER="$(build_tool clicks)" || exit 1
DRAGGER="$(build_tool drag)" || exit 1
WHEEL="$(build_tool wheel)" || exit 1
PIXELAVG="$(build_tool pixelavg)" || exit 1
WORK="$(mktemp -d -t railverify)"
SNAP="$WORK/rail.txt"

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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/rail-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/rail-verify-$THEME-fail.png" >&2
  exit 1
}

front() {
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $APP_PID) to true" >/dev/null 2>&1 || true
  pause 0.4
}

# guard_front — refuse to send input unless this script's app is frontmost.
guard_front() {
  front
  local frontmost
  frontmost="$(osascript -e 'tell application "System Events" to unix id of first process whose frontmost is true' 2>/dev/null || echo 0)"
  [ "$frontmost" = "$APP_PID" ] || fail "another app is frontmost (pid $frontmost); refusing to send input"
}
key() { guard_front; osascript -e "tell application \"System Events\" to $1" >/dev/null 2>&1 || true; }
click() { guard_front; "$CLICKER" "$@"; pause 1.0; }   # the pause also outlasts the double-click interval
# click_label <n> <label> [right] — n clicks on the centre of a label on screen in the rail.
click_label() {
  local p; snap; p="$(at "$2")"
  [ -n "$p" ] || fail "'$2' is not on screen in the rail"
  # shellcheck disable=SC2086
  click "$1" $p ${3:-}
}

# ── reading the rail ──────────────────────────────────────────────────────────────────────────────────
# snap — write the rail to $SNAP: first "AREA|x|y|w|h" (the rail's scroll area: the leftmost one in the
# main window), then "value|x|y|w|h" per label in it, and "FIELD|value" per text field in it (the inline
# folder rename editor). One snapshot per query, iterated atomically (see lib/ax.sh).
snap() {
  osascript > "$SNAP" 2>/dev/null <<OSA || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set best to missing value
    set bestX to 100000
    repeat with sa in (get scroll areas of $MAIN_WINDOW)
      set q to position of sa
      if (item 1 of q) < bestX then
        set best to sa
        set bestX to item 1 of q
      end if
    end repeat
    if best is missing value then return ""
    set q to position of best
    set s to size of best
    set out to "AREA|" & (item 1 of q) & "|" & (item 2 of q) & "|" & (item 1 of s) & "|" & (item 2 of s) & linefeed
    repeat with t in (get properties of every static text of best)
      try
        set p to position of t
        set z to size of t
        set out to out & (value of t) & "|" & (item 1 of p) & "|" & (item 2 of p) & "|" & (item 1 of z) & "|" & (item 2 of z) & linefeed
      end try
    end repeat
    repeat with f in (get properties of every text field of best)
      try
        set out to out & "FIELD|" & (value of f) & linefeed
      end try
    end repeat
    return out
  end tell
end tell
OSA
}

# area — "x y w h" of the rail's scroll area in the last snapshot.
area() { awk -F'|' '$1=="AREA"{print $2, $3, $4, $5; exit}' "$SNAP"; }
# labels — how many labels the rail holds in the last snapshot.
labels() { awk -F'|' '$1!="AREA" && $1!="FIELD" && NF==5' "$SNAP" | wc -l | tr -d ' '; }
# has <label> — the label exists in the last snapshot (on screen or not).
has() { awk -F'|' -v l="$1" '$1==l && NF==5{f=1} END{exit !f}' "$SNAP"; }
# field <value> — the rail holds a text field with this value in the last snapshot.
field() { awk -F'|' -v v="$1" '$1=="FIELD" && $2==v{f=1} END{exit !f}' "$SNAP"; }
# at <label> — "x y" centre of the label if it lies wholly inside the rail's viewport, else nothing.
at() {
  awk -F'|' -v l="$1" '
    $1=="AREA" { ax=$2; ay=$3; aw=$4; ah=$5; next }
    $1==l && NF==5 && $3 >= ay && $3 + $5 <= ay + ah { print int($2 + $4 / 2), int($3 + $5 / 2); exit }' "$SNAP"
}
# y_of <label> — the label's top edge, whether on screen or not.
y_of() { awk -F'|' -v l="$1" '$1==l && NF==5{print $3; exit}' "$SNAP"; }
# star_at <label> — "x y" centre of the favorite star on the same row as <label>.
star_at() {
  awk -F'|' -v l="$1" '
    NF==5 && $1==l { cy = $3 + $5 / 2 }
    NF==5 && ($1=="☆" || $1=="★") { sx[NR] = int($2 + $4 / 2); sy[NR] = $3 + $5 / 2 }
    END { for (i in sx) if (cy != "" && sy[i] - cy < 12 && cy - sy[i] < 12) { print sx[i], int(sy[i]); exit } }' "$SNAP"
}
# star_glyph <label> — the favorite star ("☆" or "★") on the same row as <label>.
star_glyph() {
  awk -F'|' -v l="$1" '
    NF==5 && $1==l { cy = $3 + $5 / 2 }
    NF==5 && ($1=="☆" || $1=="★") { g[NR] = $1; sy[NR] = $3 + $5 / 2 }
    END { for (i in g) if (cy != "" && sy[i] - cy < 12 && cy - sy[i] < 12) { print g[i]; exit } }' "$SNAP"
}

# wait_for <seconds> <what> <command…> — re-snapshot until the command succeeds.
wait_for() {
  local limit="$1" what="$2"; shift 2
  local start; start=$(date +%s)
  while :; do
    snap
    "$@" && return 0
    [ $(( $(date +%s) - start )) -lt "$limit" ] || fail "timed out after ${limit}s waiting for: $what"
    pause 0.4
  done
}
lacks() { ! has "$1"; }
# in_order <label…> — the labels all exist and their tops increase in this order.
in_order() {
  local prev="" y l
  for l in "$@"; do
    y="$(y_of "$l")"; [ -n "$y" ] || return 1
    if [ -n "$prev" ] && [ "$y" -le "$prev" ]; then return 1; fi
    prev="$y"
  done
}
no_field() { ! awk -F'|' '$1=="FIELD"{f=1} END{exit !f}' "$SNAP"; }
visible() { [ -n "$(at "$1")" ]; }

# ── scrolling ─────────────────────────────────────────────────────────────────────────────────────────
# wheel <dy> <count> — scroll the rail with the mouse wheel (negative: towards the end), then snapshot.
wheel() {
  local ax ay aw ah
  snap; read -r ax ay aw ah <<<"$(area)"
  guard_front
  "$WHEEL" "$((ax + aw / 2))" "$((ay + ah / 2))" "$1" "$2"
  pause 0.6
  snap   # positions moved: never aim from the snapshot taken before the scroll
}
scroll_top() { wheel 4000 30; }
scroll_end() { wheel -4000 30; }

# reveal <label> — scroll from the top until <label> is on screen in the upper 70 % of the rail. It moves
# up 200pt per step, so it lands at least 40 % down: there's room above it for the row before it.
reveal() {
  local ax ay aw ah y
  scroll_top
  for _ in $(seq 1 120); do
    snap; read -r ax ay aw ah <<<"$(area)"
    if visible "$1"; then
      y="$(at "$1" | cut -d' ' -f2)"
      [ "$y" -le $((ay + ah * 7 / 10)) ] && return 0
    fi
    guard_front
    "$WHEEL" "$((ax + aw / 2))" "$((ay + ah / 2))" -200 1
    pause 0.3
  done
  fail "could not scroll '$1' into view"
}

# ── pixels ────────────────────────────────────────────────────────────────────────────────────────────
# park — move the cursor onto the window's title bar, so no row is drawn in its hover state while its
# pixels are sampled.
park() { "$CLICKER" 0 "$((WX + WW / 2))" "$((WY + 12))"; pause 0.3; }

sample() {
  local png; png="$WORK/sample.png"
  screencapture -x -o -R"$1" "$png"
  "$PIXELAVG" "$png"
}
dist() { python3 -c "a,b='$1','$2'; print(sum(abs(int(a[i:i+2],16)-int(b[i:i+2],16)) for i in (0,2,4)))"; }

# bar_check <label> <selected|plain> — a selected row without a color shows a 2pt accent bar at its
# leading edge over the hover fill; any other row is plain panel there. Compares the bar's column with
# the row just right of it (RAIL_* offsets in lib/ax.sh), never exact colors.
bar_check() {
  local ax ay aw ah cy bar inner d
  park
  snap; read -r ax ay aw ah <<<"$(area)"
  cy="$(at "$1" | cut -d' ' -f2)"
  [ -n "$cy" ] || fail "row '$1' is not on screen for the selection check"
  bar="$(sample "$((ax + RAIL_STRIPE_X)),$((cy - 4)),2,12")"
  inner="$(sample "$((ax + RAIL_PLAIN_X)),$((cy - 4)),4,12")"
  d="$(dist "$bar" "$inner")"
  if [ "$2" = selected ] && [ "$d" -lt 40 ]; then fail "'$1' should show the selection bar (bar $bar vs row $inner, distance $d)"; fi
  if [ "$2" = plain ] && [ "$d" -gt 8 ]; then fail "'$1' should not be selected (bar $bar vs row $inner, distance $d)"; fi
  echo "  '$1' is $2 (bar $bar, row $inner)"
}

# menu_pick <x> <y> <type-select prefix> [right|ctrl] — right-click (or Control-click) a point and choose
# a context-menu item by NSMenu type-select (context menus are not in the accessibility tree).
menu_pick() {
  [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] || fail "menu_pick needs a point and a prefix"
  click 1 "$1" "$2" "${4:-right}"
  key "keystroke \"$3\""
  pause 0.3
  key "key code 36"   # Return
  pause 0.6
}

launch() {   # launch <theme>
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  local prefs
  prefs="$(printf '{"themeKey":"%s","workspaceLayout":"classic","missionTracker":"off"}' "$1")"
  defaults write "$DOMAIN" bosun.preferences -data "$(printf '%s' "$prefs" | xxd -p | tr -d '\n')"
  BOSUN_UI_TEST=1 BOSUN_UI_TEST_CONNECTIONS="$CONNECTIONS" "$BIN" >/dev/null 2>&1 &
  APP_PID=$!
  local main_up=0 W
  for _ in $(seq 1 40); do
    ps -p "$APP_PID" >/dev/null 2>&1 || { echo "✗ app exited early (no Metal display?)" >&2; exit 1; }
    W=$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get item 1 of (get size of '"$MAIN_WINDOW"')' 2>/dev/null || echo 0)
    [ "${W:-0}" -ge 1000 ] 2>/dev/null && { main_up=1; break; }
    pause 0.5
  done
  [ "$main_up" = 1 ] || fail "main window never appeared"
  if pgrep -x SecurityAgent >/dev/null; then fail "SecurityAgent (Keychain dialog) is up"; fi
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of '"$MAIN_WINDOW" | tr -d ',')"
  wait_for 20 "the seeded rows" has "node-0001"
  # The first synthetic click after the app activates is swallowed by window activation: prime it.
  front
  local p; p="$(at beacon)"
  [ -n "$p" ] || fail "rail row 'beacon' not on screen"
  # shellcheck disable=SC2086
  "$CLICKER" 1 $p
  pause 0.6
}

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  launch "$THEME"
  echo "── $THEME (pid $APP_PID)"

  # 1. Only the rows near the viewport have views.
  snap
  n="$(labels)"
  [ "$n" -le "$MAX_RAIL_LABELS" ] || fail "the rail holds $n labels: rows off screen are still built"
  echo "✓ [$THEME] the rail holds $n labels for $CONNECTIONS connections"

  # 2. Folder header: click collapses, click expands, double-click renames inline.
  reveal "FLEET 01"
  click_label 1 "FLEET 01"
  wait_for 5 "Fleet 01 to collapse" lacks "node-0001"
  click_label 1 "FLEET 01"
  wait_for 5 "Fleet 01 to expand" has "node-0001"
  click_label 2 "FLEET 01"
  wait_for 5 "the inline rename editor" field "Fleet 01"
  key 'keystroke "Renamed"'
  key "key code 36"
  wait_for 5 "the renamed header" has "RENAMED"
  has "FLEET 01" && fail "the old folder name is still shown"
  echo "✓ [$THEME] a folder header collapses, expands and renames inline"

  # 3. Drag node-0002 above node-0001: the folder reorders.
  reveal "node-0002"
  read -r x1 y1 <<<"$(at node-0002)"
  read -r _ y0 <<<"$(at node-0001)"
  [ -n "${y0:-}" ] || fail "node-0001 is not on screen above node-0002"
  guard_front
  "$DRAGGER" "$x1" "$y1" "$x1" "$((y0 - 12))" 0.3
  pause 0.8
  wait_for 5 "node-0002 to sit above node-0001" in_order node-0002 node-0001
  echo "✓ [$THEME] dragging a row within its folder reorders it"

  # 4. Drag Fleet 01's last row onto the "FLEET 02" header: it moves into Fleet 02.
  reveal "FLEET 02"
  read -r x1 y1 <<<"$(at node-0020)"
  read -r _ yh <<<"$(at "FLEET 02")"
  [ -n "${y1:-}" ] || fail "node-0020 is not on screen above the FLEET 02 header"
  guard_front
  "$DRAGGER" "$x1" "$y1" "$x1" "$yh" 0.4
  pause 0.8
  wait_for 5 "node-0020 to sit in Fleet 02" in_order "FLEET 02" node-0020 node-0021
  echo "✓ [$THEME] dragging a row onto another folder's header moves it there"

  # 5. Search filters the rows (folder headers stay, as drop targets); Esc clears the filter.
  key 'keystroke "k" using {command down}'
  pause 0.5
  key 'keystroke "node-0005"'
  wait_for 5 "the filtered list" visible "node-0005"
  others="$(awk -F'|' 'NF==5 && $1 ~ /^node-/ && $1 != "node-0005"' "$SNAP" | wc -l | tr -d ' ')"
  [ "$others" = 0 ] || fail "the search for node-0005 still shows $others other node rows"
  has "FAVORITES" && fail "the search for node-0005 still shows the Favorites section"
  key "key code 53"   # Esc
  wait_for 5 "the cleared filter" visible "FAVORITES"
  has "node-0001" || has "node-0002" || fail "clearing the search did not bring the rows back"
  echo "✓ [$THEME] search filters the rows and Esc clears it"

  # 6. The end of the list: the last rows exist and select on click; the selection survives scrolling.
  scroll_end
  wait_for 5 "the last row on screen" visible "node-1000"
  visible "node-0999" || fail "node-0999 is not on screen at the end of the list"
  click_label 1 node-0999
  click_label 1 node-1000
  bar_check node-1000 selected
  bar_check node-0999 plain
  scroll_top
  scroll_end
  wait_for 5 "the last row on screen again" visible "node-1000"
  bar_check node-1000 selected
  bar_check node-0999 plain
  echo "✓ [$THEME] the last rows are on screen, select on click, and keep the selection across scrolling"

  # 7. Context menus, built when they open: on the row, through its star, and on a folder header.
  snap; p="$(at node-1000)"
  [ -n "$p" ] || fail "node-1000 is not on screen"
  # shellcheck disable=SC2086
  menu_pick $p "dup"
  wait_for 5 "node-1000 (copy)" has "node-1000 (copy)"
  scroll_end
  star="$(star_at node-0999)"
  [ -n "$star" ] || fail "node-0999's star is not on screen"
  # shellcheck disable=SC2086
  menu_pick $star "dup"
  wait_for 5 "node-0999 (copy)" has "node-0999 (copy)"
  # A Control-click on the star is a one-button mouse's right-click: the row's menu, not a favorite.
  star="$(star_at node-0998)"
  [ -n "$star" ] || fail "node-0998's star is not on screen"
  # shellcheck disable=SC2086
  menu_pick $star "dup" ctrl
  wait_for 5 "node-0998 (copy) from a Control-click on the star" has "node-0998 (copy)"
  [ "$(star_glyph node-0998)" = "☆" ] || fail "a Control-click on node-0998's star toggled the favorite"
  reveal "RENAMED"
  p="$(at RENAMED)"
  # shellcheck disable=SC2086
  menu_pick $p "ren"
  wait_for 5 "the rename editor from the header menu" field "Renamed"
  key "key code 53"   # Esc cancels the rename
  wait_for 5 "the rename editor to close" no_field
  has "RENAMED" || fail "cancelling the rename lost the folder name"
  echo "✓ [$THEME] row, star (right-click and Control-click) and folder-header context menus work"

  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/rail-verify-$THEME.png"
done

echo "PASS: rail with $CONNECTIONS connections — windowing, folders, drag, search, selection, menus in: $THEMES"
