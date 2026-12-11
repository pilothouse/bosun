#!/usr/bin/env bash
#
# owners-verify.sh — end-to-end GUI test for Mission Control's Owners sidebar (plan Stage 4), in every
# theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) into Mission Control (2×2 grid,
# missionTracker "list" = the Owners sidebar), which loads the offline seed (`UITestOwnersFixtures`:
# viewer deckhand), and checks through the accessibility tree and real pixels:
#   1. the header and chips: "OWNERS", All 9 · Your move 2 · Ready 5 · Blocked 3 · Waiting 1, and the
#      status bar's "· 5 ready · 3 blocked · 1 waiting";
#   2. the pills: your move, blocked by #480, blocked by #468, frees 1, waiting 4d, 1/3 done,
#      blocked by #306;
#   3. folds: #468 sits one fold (20pt) in under its blocker #480, #306 under its epic #305; atlas-web
#      shows the ghost row "#91 sits under atlas-api#468" (#91 folds under #468 in atlas-api);
#   4. the Blocked chip narrows the list to the blocked items, All brings the rest back; Esc then
#      gives the keyboard back to the tiles;
#   5. tile emphasis: a tab whose folder is harborworks/atlas-api#468 links to #468 (its tile shows the
#      "#468" chip and a "blocked by #480" pill). Selecting the #468 card outlines that tile in accent
#      and dims the other one; selecting #480 instead marks it related (dashed);
#   6. ↑ / ↓ move the selection between #480 and #468 (the detail's sentence follows);
#   7. a click on the #468 tile's header selects its card;
#   8. blocker edits (Stage 5) through the panel: adding atlas-web#88 as a blocker of #480 works at once
#      (Blocked 4 · Ready 4, #480 folds under #88 with a ghost row in atlas-api, one more "frees 1");
#   9. adding #480 as a blocker of #88 is refused with the loop message and changes nothing;
#  10. the × on #468's "#480" blocker removes it (Blocked 3 · Ready 5);
#  11. a forced reload (titlebar ⟳) reads the edits back from the fake: both sides still show.
# Screenshots land in .build/owners-verify-<theme>-{list,selected,related,edit,loop}.png — read them to
# judge the look next to the demo.
#
# Pixel checks are RELATIVE (a tile before vs after, linked vs unlinked), never exact hex.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunOwnersVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences and any running Bosun are never touched; keystrokes and clicks are sent only while this
# script's process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/owners-verify.sh           # all four themes
#   THEMES="light" bash scripts/owners-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as activity-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunOwnersVerify"
DOMAIN="BosunOwnersVerify"
THEMES="${THEMES:-operator carbon nord light}"
. "$REPO/scripts/lib/tools.sh"
# shellcheck source=lib/ax.sh
. "$REPO/scripts/lib/ax.sh"     # MC_* geometry shared with the other Mission Control scripts
CLICKER="$(build_tool clicks)" || exit 1
PIXELAVG="$(build_tool pixelavg)" || exit 1

[ -x "$SRC_BIN" ] || { echo "✗ missing binary: $SRC_BIN — run: swift build --disable-sandbox" >&2; exit 1; }

WORK="$(mktemp -d -t ownersverify)"
# The linked tab's folder: its title (the path) ends in "harborworks/atlas-api#468", so it links to #468.
LINKED_DIR="$WORK/harborworks/atlas-api#468"
mkdir -p "$LINKED_DIR"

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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/owners-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/owners-verify-$THEME-fail.png" >&2
  exit 1
}

# sample <x,y,w,h> — the average color of a screen rect (top-left origin, points) as rrggbb.
sample() {
  local png; png="$(mktemp -t ownersverify).png"
  screencapture -x -o -R"$1" "$png"
  "$PIXELAVG" "$png"
  rm -f "$png"
}

# dist <hex> <hex> — summed per-channel distance (0…765).
dist() {
  python3 -c "a,b='$1','$2'; print(sum(abs(int(a[i:i+2],16)-int(b[i:i+2],16)) for i in (0,2,4)))"
}

# accent <theme> — the theme's accent colour (Theme.swift). Nord's is cyan, not blue, so "turned
# accent" is measured against each theme's own accent rather than as "got bluer".
accent() {
  case "$1" in
    operator|carbon) echo 7c8cff ;;
    nord) echo 88c0d0 ;;
    light) echo 4f5bff ;;
    *) fail "no accent known for theme '$1'" ;;
  esac
}
# toward_accent <hex> <than hex> — the first sits clearly closer to the theme's accent than the second.
toward_accent() {
  local a; a="$(accent "$THEME")"
  [ $(( $(dist "$2" "$a") - $(dist "$1" "$a") )) -ge 40 ]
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

# click <n> <x> <y> — n clicks, only while this script's app is frontmost.
click() {
  front
  local frontmost
  frontmost="$(osascript -e 'tell application "System Events" to unix id of first process whose frontmost is true' 2>/dev/null || echo 0)"
  [ "$frontmost" = "$APP_PID" ] || fail "another app is frontmost (pid $frontmost); refusing to click"
  "$CLICKER" "$1" "$2" "$3"
  pause 1.0
}

# texts — every window-level label as "value|x|y|w|h", one per line, in view order (bar, banner,
# tile headers, the sidebar's header and chips, the status bar).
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

# list_texts — the labels inside the Owners list (the rightmost scroll area; the rail is the leftmost),
# as "value|x|y|w|h".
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
      repeat with t in (get properties of every static text of best)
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

has_text() { texts | cut -d'|' -f1 | grep -qxF "$1"; }
list_has() { list_texts | cut -d'|' -f1 | grep -qxF "$1"; }
# list_contains <fragment> — some list label contains the fragment (the detail's sentence).
list_contains() { list_texts | cut -d'|' -f1 | grep -qF "$1"; }
status() { texts | cut -d'|' -f1 | grep -E '^(Sessions? |Focus · session )' | head -1; }

# center_of <texts-fn> <label> — "x y" centre of the first label exactly <label>.
center_of() { "$1" | awk -F'|' -v l="$2" '$1==l{print int($2+$4/2), int($3+$5/2); exit}'; }
x_of() { list_texts | awk -F'|' -v l="$1" '$1==l{print $2; exit}'; }

# last_center_of <label> — "x y" centre of the LAST list label exactly <label> (a detail's relation row
# comes after the card with the same key).
last_center_of() { list_texts | awk -F'|' -v l="$1" '$1==l{c=int($2+$4/2) " " int($3+$5/2)} END{if (c) print c}'; }
# label_count <label> — how many list labels read exactly <label>.
label_count() { list_texts | cut -d'|' -f1 | grep -cxF "$1" || true; }
# close_on_row <y> — "x y" centre of the list's "×" on the row whose centre is <y> (a blocker's ×).
close_on_row() {
  list_texts | awk -F'|' -v y="$1" '$1=="×"{c=int($3+$5/2); d=c-y; if (d<0) d=-d; if (d<=6) {print int($2+$4/2), c; exit}}'
}
# add_blocker <type-select prefix> — pick the candidate in the selected item's popup, then "Add blocker".
# The popup has no label; it fills the row left of the button, so aim 40pt left of the button.
add_blocker() {
  local bx by ax ay
  reveal "Add blocker"
  read -r bx by <<<"$(list_texts | awk -F'|' '$1=="Add blocker"{print int($2), int($3+$5/2); exit}')"
  [ -n "${bx:-}" ] || fail "no 'Add blocker' control in the selected item's detail"
  click 1 "$((bx - 40))" "$by"
  key "keystroke \"$1\""; pause 0.4
  key 'key code 36'; pause 1.0
  read -r ax ay <<<"$(center_of list_texts "Add blocker")"
  click 1 "$ax" "$ay"
}

# reveal <label> [last] — scroll the Owners list until the label (the first match, or the last with
# "last") sits inside the visible list. AX reports positions for labels scrolled out of view too, and a
# click at such a centre lands on whatever is drawn there: a selected item's detail opens inline and can
# push the next card below the list. It nudges the list's scroll bar once and reads how far the label
# moved, so it needs no content height. Fails when the label is missing or the list can't scroll to it.
reveal() {
  local result
  result="$(osascript <<OSA 2>/dev/null || true
on labelY(sa, l, wantLast)
  tell application "System Events"
    set found to missing value
    repeat with t in (get properties of every static text of sa)
      try
        if (value of t) is l then
          set found to (item 2 of (position of t)) + ((item 2 of (size of t)) / 2)
          if not wantLast then return found
        end if
      end try
    end repeat
    return found
  end tell
end labelY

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
    if best is missing value then return "no list"
    set top to item 2 of (get position of best)
    set h to item 2 of (get size of best)
    set y0 to my labelY(best, "$1", $([ "${2:-}" = last ] && echo true || echo false))
    if y0 is missing value then return "missing"
    if y0 > top + 24 and y0 < top + h - 24 then return "visible"
    try
      set bar to scroll bar 1 of best
    on error
      return "no scroll bar"
    end try
    set v0 to value of bar
    if v0 < 0.5 then
      set probe to v0 + 0.05
    else
      set probe to v0 - 0.05
    end if
    set value of bar to probe
    delay 0.3
    set y1 to my labelY(best, "$1", $([ "${2:-}" = last ] && echo true || echo false))
    if y1 is missing value or y1 = y0 then return "stuck"
    set v to v0 + (y0 - (top + h / 2)) / ((y0 - y1) / (probe - v0))
    if v < 0 then set v to 0
    if v > 1 then set v to 1
    set value of bar to v
    delay 0.3
    set y2 to my labelY(best, "$1", $([ "${2:-}" = last ] && echo true || echo false))
    if y2 is missing value or y2 < top or y2 > top + h then return "still out of view"
    return "scrolled"
  end tell
end tell
OSA
)"
  case "$result" in
    visible|scrolled) ;;
    *) fail "can't bring '$1' into the Owners list's view (${result:-osascript error})" ;;
  esac
}

# chip_count <label> — the count label right after the chip's label (they are separate labels).
chip_count() { texts | cut -d'|' -f1 | awk -v l="$1" 'found{print; exit} $0==l{found=1}'; }
# chip_is <label> <n> — the chip counts n (a command, so `expect` re-reads it on every try).
chip_is() { [ "$(chip_count "$1")" = "$2" ]; }

# tiles — "minX headerMidY title" per tile (see lib/ax.sh: the title is the label right after "×").
tiles() {
  texts | python3 -c '
import sys
title_x = int(sys.argv[1])
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
out = []
for i, r in enumerate(rows[:-1]):
    if r[0] == "×":
        t = rows[i + 1]
        out.append((int(t[2]) + int(t[4]) // 2, int(t[1]) - title_x, t[0]))
for y, x, title in sorted(out):
    print(x, y, title)' "$MC_TILE_TITLE_X"
}
# border <minX> <headerMidY> — the tile's left outline, mid-body (2pt wide).
border() { echo "$1,$(($2 + 60)),2,40"; }
textrect() { echo "$(($1 + 4)),$(($2 + MC_TILE_TEXT_BELOW_TITLE)),300,60"; }

expect() {   # expect <description> <command…> — poll ~6 s for the command to succeed
  local what="$1"; shift
  for _ in $(seq 1 12); do "$@" && return 0; pause 0.5; done
  fail "$what"
}

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  PREFS='{"themeKey":"%s","workspaceLayout":"missionControl","missionMode":"grid","missionLayout":"2x2","missionTracker":"list"}'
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
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  expect "the Owners list never loaded (no #482 card): $(list_texts | cut -d'|' -f1 | tr '\n' ';')" list_has "#482"
  pause 1.0

  # 1. Header, chips, status bar.
  has_text "OWNERS" || fail "no OWNERS heading"
  for pair in "All:9" "Your move:2" "Ready:5" "Blocked:3" "Waiting:1"; do
    chip="${pair%%:*}"; want="${pair##*:}"
    got="$(chip_count "$chip")"
    [ "$got" = "$want" ] || fail "chip '$chip' should count $want, reads '$got'"
  done
  case "$(status)" in *" · 5 ready · 3 blocked · 1 waiting") ;; *) fail "status bar should end with the Owners counts: '$(status)'" ;; esac
  echo "✓ [$THEME] header, chips (All 9 · Your move 2 · Ready 5 · Blocked 3 · Waiting 1), status counts"

  # 2. Pills.
  for pill in "your move" "blocked by #480" "blocked by #468" "frees 1" "waiting 4d" "1/3 done" "blocked by #306"; do
    list_has "$pill" || fail "no '$pill' pill in the list"
  done
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/owners-verify-$THEME-list.png"
  echo "✓ [$THEME] pills: your move, blocked by #480 / #468 / #306, frees 1, waiting 4d, 1/3 done"

  # 3. Folds (one fold = 20pt in) and ghost rows.
  for pair in "#480:#468" "#305:#306"; do
    host="${pair%%:*}"; child="${pair##*:}"
    hx="$(x_of "$host")"; cx="$(x_of "$child")"
    [ -n "$hx" ] && [ -n "$cx" ] || fail "cards $host / $child not both in the list"
    d=$((cx - hx))
    [ "$d" -ge 17 ] && [ "$d" -le 23 ] || fail "$child should sit one fold (20pt) in under $host, offset is $d"
  done
  list_has "#91 sits under atlas-api#468" || fail "atlas-web should show the ghost row '#91 sits under atlas-api#468'"
  echo "✓ [$THEME] folds: #468 under #480, #306 under #305; ghost row '#91 sits under atlas-api#468'"

  # 4. The Blocked chip narrows the list; All brings it back.
  read -r BX BY <<<"$(center_of texts "Blocked")"
  click 1 "$BX" "$BY"
  expect "the Blocked chip should leave #468, #91 and #307 only" list_has "#307"
  list_has "#468" || fail "Blocked: #468 missing"
  list_has "#91" || fail "Blocked: #91 missing"
  list_has "#482" && fail "Blocked: #482 (your move) should be filtered out"
  read -r AX AY <<<"$(center_of texts "All")"
  click 1 "$AX" "$AY"
  expect "the All chip should bring #482 back" list_has "#482"
  echo "✓ [$THEME] Blocked chip narrows to the blocked items; All restores"

  # 5. Tile emphasis. A second tab in the folder named after #468 links to it by its title. The chip
  #    clicks gave the sidebar the keyboard; Esc hands it back to the tile, and ⌘T (the terminal's own
  #    key, not a menu item) only opens a tab if it did — so this also checks Esc.
  key 'key code 53'; pause 0.8                                        # Esc
  key 'keystroke "t" using {command down}'; pause 1.5
  key "keystroke \"cd '$LINKED_DIR'\""; key 'key code 36'; pause 1.5
  expect "the new tab should link to #468 (tile chip '#468'); if no tab opened, Esc didn't return the keyboard" has_text "#468"
  has_text "blocked by #480" || fail "the linked tile's header should show 'blocked by #480'"
  TILES="$(tiles)"
  [ "$(echo "$TILES" | grep -c .)" -ge 2 ] || fail "expected 2 tiles, found: $(echo "$TILES" | tr '\n' ';')"
  read -r LX LY _ <<<"$(echo "$TILES" | grep -F 'atlas-api#468' | head -1)"
  read -r PX PY _ <<<"$(echo "$TILES" | grep -vF 'atlas-api#468' | head -1)"
  [ -n "${LX:-}" ] && [ -n "${PX:-}" ] || fail "could not tell the linked tile from the plain one: $(echo "$TILES" | tr '\n' ';')"
  # Put the keyboard on the plain tile, so the linked one carries no focus ring.
  key 'key code 123 using {control down, command down}'; pause 1.0   # ⌃⌘←
  L_PLAIN="$(sample "$(border "$LX" "$LY")")"; P_TEXT="$(sample "$(textrect "$PX" "$PY")")"

  read -r KX KY <<<"$(center_of list_texts "#468")"
  [ -n "${KX:-}" ] || fail "no #468 card to click"
  click 1 "$KX" "$KY"
  expect "selecting #468 should open its detail ('Held by #480')" list_contains "Held by #480"
  L_SEL="$(sample "$(border "$LX" "$LY")")"; P_DIM="$(sample "$(textrect "$PX" "$PY")")"
  toward_accent "$L_SEL" "$L_PLAIN" || fail "the #468 tile's outline $L_SEL should turn accent (was $L_PLAIN)"
  d="$(dist "$P_TEXT" "$P_DIM")"
  [ "$d" -ge 6 ] || fail "the unlinked tile should dim (text $P_DIM vs $P_TEXT, distance $d)"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/owners-verify-$THEME-selected.png"
  echo "✓ [$THEME] selecting #468: its tile outlined ($L_PLAIN → $L_SEL), the other dimmed (distance $d)"

  # 6. ↑ / ↓ (the sidebar has the keyboard after the card click). #468 folds right under #480.
  key 'key code 126'; pause 1.0                                       # ↑
  expect "↑ should select #480 ('Closing it frees 1 item')" list_contains "Closing it frees 1 item"
  L_REL="$(sample "$(border "$LX" "$LY")")"
  d="$(dist "$L_REL" "$L_PLAIN")"
  if [ "$d" -lt 8 ]; then
    echo "  NOTE [$THEME] related (dashed) outline reads close to plain ($L_REL vs $L_PLAIN) — check the screenshot"
  fi
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/owners-verify-$THEME-related.png"
  key 'key code 125'; pause 1.0                                       # ↓
  expect "↓ should select #468 again ('Held by #480')" list_contains "Held by #480"
  echo "✓ [$THEME] ↑ / ↓ move the selection #468 → #480 → #468"

  # 7. A tile's header click selects its card. Select #480 first, then focus the #468 tile.
  key 'key code 126'; pause 1.0                                       # ↑ → #480
  expect "↑ should select #480 before the tile click" list_contains "Closing it frees 1 item"
  read -r HX HY _ <<<"$(echo "$(tiles)" | grep -F 'atlas-api#468' | head -1)"
  click 1 "$((HX + MC_TILE_TITLE_X + 24))" "$HY"
  expect "clicking the #468 tile should select its card ('Held by #480')" list_contains "Held by #480"
  echo "✓ [$THEME] a tile click selects its card"

  # 8. Add atlas-web#88 as a blocker of #480: the panel shows it at once, then the fake confirms it.
  FREES_BEFORE="$(label_count "frees 1")"
  reveal "#480"
  read -r CX CY <<<"$(center_of list_texts "#480")"
  click 1 "$CX" "$CY"
  expect "#480's detail should open ('Closing it frees 1 item')" list_contains "Closing it frees 1 item"
  add_blocker "atlas-web#88"
  expect "adding #88 should say '#480 is now blocked by atlas-web#88.'" list_has "#480 is now blocked by atlas-web#88."
  expect "after the add, the Blocked chip should count 4, reads '$(chip_count Blocked)'" chip_is Blocked 4
  [ "$(chip_count Ready)" = 4 ] || fail "after the add, the Ready chip should count 4, reads '$(chip_count Ready)'"
  list_has "#480 sits under atlas-web#88" || fail "atlas-api should show the ghost row '#480 sits under atlas-web#88'"
  list_has "blocked by #88" || fail "#480 (now under #88 in atlas-web) should read 'blocked by #88'"
  FREES_AFTER="$(label_count "frees 1")"
  [ "$FREES_AFTER" = "$((FREES_BEFORE + 1))" ] || fail "#88 should gain a 'frees 1' pill ($FREES_BEFORE → $FREES_AFTER)"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/owners-verify-$THEME-edit.png"
  echo "✓ [$THEME] add #88 → #480: Blocked 4 · Ready 4, ghost row, 'blocked by #88', frees $FREES_BEFORE → $FREES_AFTER"

  # 9. #480 as a blocker of #88 would close a loop: refused, nothing changes.
  reveal "#88"
  read -r CX CY <<<"$(center_of list_texts "#88")"
  click 1 "$CX" "$CY"
  expect "#88's detail should open ('you replied last')" list_contains "you replied last"
  add_blocker "atlas-api#480"
  expect "the loop should be refused ('That would make a loop: atlas-api#480 already waits on #88.')" \
    list_has "That would make a loop: atlas-api#480 already waits on #88."
  [ "$(chip_count Blocked)" = 4 ] || fail "a refused edit should change nothing: Blocked reads '$(chip_count Blocked)'"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/owners-verify-$THEME-loop.png"
  echo "✓ [$THEME] #480 → #88 refused as a loop, nothing changed"

  # 10. Remove #480 from #468 with the × on its "Blocked by" row (#468 now sits in atlas-web, so its keys
  #     read "atlas-api#…").
  reveal "atlas-api#468"
  read -r CX CY <<<"$(center_of list_texts "atlas-api#468")"
  [ -n "${CX:-}" ] || fail "no atlas-api#468 card under #480"
  click 1 "$CX" "$CY"
  expect "#468's detail should open ('Held by')" list_contains "Held by"
  reveal "atlas-api#480" last
  read -r _ RY <<<"$(last_center_of "atlas-api#480")"
  read -r XX XY <<<"$(close_on_row "${RY:-0}")"
  [ -n "${XX:-}" ] || fail "no × on #468's '#480' blocker row"
  click 1 "$XX" "$XY"
  expect "removing should say '#480 no longer blocks #468.'" list_has "#480 no longer blocks #468."
  expect "after the removal, the Blocked chip should count 3, reads '$(chip_count Blocked)'" chip_is Blocked 3
  [ "$(chip_count Ready)" = 5 ] || fail "after the removal, the Ready chip should count 5, reads '$(chip_count Ready)'"
  echo "✓ [$THEME] × removes #480 from #468: Blocked 3 · Ready 5"

  # 11. A forced reload reads the edits back: #480 still under #88 (both sides), #468 free.
  click 1 "$((WX + WW - TITLEBAR_REFRESH_FROM_RIGHT))" "$((WY + TITLEBAR_MID_Y))"
  pause 2.0
  [ "$(chip_count Blocked)" = 3 ] || fail "after ⟳, Blocked should still count 3, reads '$(chip_count Blocked)'"
  [ "$(chip_count Ready)" = 5 ] || fail "after ⟳, Ready should still count 5, reads '$(chip_count Ready)'"
  list_has "#480 sits under atlas-web#88" || fail "after ⟳, #480 should still sit under atlas-web#88"
  list_has "blocked by #88" || fail "after ⟳, #480 should still read 'blocked by #88'"
  echo "✓ [$THEME] forced reload keeps both sides of the edits"
done

echo "PASS: Owners sidebar (chips, pills, folds, filter, tile emphasis, ↑/↓, tile → card, blocker edits) in: $THEMES"
