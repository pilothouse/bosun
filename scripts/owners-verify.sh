#!/usr/bin/env bash
#
# owners-verify.sh — end-to-end GUI test for Mission Control's Owners sidebar (plan Stage 4), in every
# theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) into Mission Control (2×2 grid,
# missionTracker "list" = the Owners sidebar), which loads the offline seed (`UITestOwnersFixtures`:
# viewer deckhand), and checks through the accessibility tree and real pixels:
#   1. the header and chips: "OWNERS", All 8 · Your move 2 · Ready 5 · Blocked 2 · Waiting 1, and the
#      status bar's "· 5 ready · 2 blocked · 1 waiting";
#   2. the pills: your move, blocked by #480, frees 1, waiting 4d, 1/3 done, blocked by #306;
#   3. folds: #468 sits one fold (20pt) in under its blocker #480, #306 under its epic #305; a ghost
#      row ("… sits under …") when the seed has a cross-repo fold (it doesn't yet: SKIP is printed);
#   4. the Blocked chip narrows the list to the blocked items, All brings the rest back; Esc then
#      gives the keyboard back to the tiles;
#   5. tile emphasis: a tab whose folder is harborworks/atlas-api#468 links to #468 (its tile shows the
#      "#468" chip and a "blocked by #480" pill). Selecting the #468 card outlines that tile in accent
#      and dims the other one; selecting #480 instead marks it related (dashed);
#   6. ↑ / ↓ move the selection between #480 and #468 (the detail's sentence follows);
#   7. a click on the #468 tile's header selects its card.
# Screenshots land in .build/owners-verify-<theme>-{list,selected,related}.png — read them to judge the
# look next to the demo.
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

# bluer <hex> <than hex> — the first is bluer (b − r) than the second by a clear margin.
bluer() {
  python3 -c "
a='$1'; p='$2'
r,b=int(a[0:2],16),int(a[4:6],16); pr,pb=int(p[0:2],16),int(p[4:6],16)
exit(0 if (b-r)-(pb-pr) >= 25 else 1)"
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

# chip_count <label> — the count label right after the chip's label (they are separate labels).
chip_count() { texts | cut -d'|' -f1 | awk -v l="$1" 'found{print; exit} $0==l{found=1}'; }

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
  for pair in "All:8" "Your move:2" "Ready:5" "Blocked:2" "Waiting:1"; do
    chip="${pair%%:*}"; want="${pair##*:}"
    got="$(chip_count "$chip")"
    [ "$got" = "$want" ] || fail "chip '$chip' should count $want, reads '$got'"
  done
  case "$(status)" in *" · 5 ready · 2 blocked · 1 waiting") ;; *) fail "status bar should end with the Owners counts: '$(status)'" ;; esac
  echo "✓ [$THEME] header, chips (All 8 · Your move 2 · Ready 5 · Blocked 2 · Waiting 1), status counts"

  # 2. Pills.
  for pill in "your move" "blocked by #480" "frees 1" "waiting 4d" "1/3 done" "blocked by #306"; do
    list_has "$pill" || fail "no '$pill' pill in the list"
  done
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/owners-verify-$THEME-list.png"
  echo "✓ [$THEME] pills: your move, blocked by #480, frees 1, waiting 4d, 1/3 done, blocked by #306"

  # 3. Folds (one fold = 20pt in) and ghost rows.
  for pair in "#480:#468" "#305:#306"; do
    host="${pair%%:*}"; child="${pair##*:}"
    hx="$(x_of "$host")"; cx="$(x_of "$child")"
    [ -n "$hx" ] && [ -n "$cx" ] || fail "cards $host / $child not both in the list"
    d=$((cx - hx))
    [ "$d" -ge 17 ] && [ "$d" -le 23 ] || fail "$child should sit one fold (20pt) in under $host, offset is $d"
  done
  GHOST="$(list_texts | cut -d'|' -f1 | grep -F ' sits under ' | head -1 || true)"
  if [ -n "$GHOST" ]; then
    echo "✓ [$THEME] folds: #468 under #480, #306 under #305; ghost row '$GHOST'"
  else
    echo "✓ [$THEME] folds: #468 under #480, #306 under #305"
    echo "  SKIP [$THEME] ghost row: the seed has no cross-repo fold (add atlas-web#91 blocked by atlas-api#468)"
  fi

  # 4. The Blocked chip narrows the list; All brings it back.
  read -r BX BY <<<"$(center_of texts "Blocked")"
  click 1 "$BX" "$BY"
  expect "the Blocked chip should leave #468 and #307 only" list_has "#307"
  list_has "#468" || fail "Blocked: #468 missing"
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
  bluer "$L_SEL" "$L_PLAIN" || fail "the #468 tile's outline $L_SEL should turn accent (was $L_PLAIN)"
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
done

echo "PASS: Owners sidebar (chips, pills, folds, filter, tile emphasis, ↑/↓, tile → card) in: $THEMES"
