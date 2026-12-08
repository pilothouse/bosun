#!/usr/bin/env bash
#
# reconnect-verify.sh — end-to-end GUI test for "keep SSH sessions open through network loss" (issue
# #109), in every theme.
#
# No SSH server is involved. A fake `ssh` is put first on the app's PATH (only for the test app's
# process); it plays the remote side, steered by flag files in a scratch dir:
#   - `down` present → it refuses at once and exits 255, like ssh to a host that is down;
#   - `drop` appears mid-session → it exits 255, like ssh when the link dies;
#   - typing `exit` → it exits 0, like a normal logout.
# It counts its runs and records its arguments, so each reconnect attempt is visible.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) with two saved connection tabs
# (the seeded "build-box" and "Harbor · Worker") and checks, through the accessibility tree:
#   1. the connection command carries the keep-alive options (-o ServerAliveInterval=15 …);
#   2. drop: the pane shows "Reconnecting to build-box…", no tab closes, and attempts keep coming
#      while the host is down (backoff 1 s, 2 s, 5 s …);
#   3. back up: the next attempt connects and the overlay goes away, still in the same tab;
#   4. "Retry now" starts an attempt at once;
#   5. Mission Control: a drop shows the overlay inside the tile; the tile count stays the same;
#   6. "Close" on the overlay closes that pane only;
#   7. typing `exit` ends the session normally — no reconnect, the tab stays on ghostty's exit screen;
#   8. with "Reconnect SSH sessions" off, a drop does not reconnect, ssh gets no keep-alive options, and
#      no tab vanishes (a colored connection's tab used to close outright, #102).
# Screenshots land in .build/reconnect-verify-<theme>-{classic,mission}.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunReconnectVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences, ~/.ssh and any running Bosun are never touched; keystrokes and clicks are sent only while
# this script's process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/reconnect-verify.sh        # all four themes
#   THEMES="nord" bash scripts/reconnect-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as activity-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunReconnectVerify"
DOMAIN="BosunReconnectVerify"
THEMES="${THEMES:-operator carbon nord light}"
CLICKER="$REPO/.build/clicks"
WORK="$(mktemp -d -t reconnectverify)"
STATE="$WORK/state"
mkdir -p "$STATE" "$WORK/bin"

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
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/reconnect-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/reconnect-verify-$THEME-fail.png" >&2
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


# ── the fake ssh ──────────────────────────────────────────────────────────────────────────────────
cat > "$WORK/bin/ssh" <<'FAKE'
#!/bin/bash
# Fake ssh for reconnect-verify.sh: plays a remote host that can be down or drop the link.
state="$RECONNECT_VERIFY_STATE"
# One line per run, appended (atomic for a short line), so two tabs starting together both count.
echo "$*" >> "$state/runs"
echo "$*" > "$state/args"
n=$(wc -l < "$state/runs" | tr -d ' ')
if [ -f "$state/down" ]; then
  echo "ssh: connect to host test port 22: Connection refused" >&2
  exit 255
fi
echo "fake ssh: connected (run $n)"
while :; do
  if [ -f "$state/drop" ]; then echo "Connection to host closed by remote host."; exit 255; fi
  # macOS /bin/bash 3.2 takes whole seconds only.
  if read -r -t 1 line; then [ "$line" = "exit" ] && exit 0; fi
done
FAKE
chmod +x "$WORK/bin/ssh"

# strip_tabs — the console tab labels in the classic tab strip (static texts inside scroll areas; the
# rail's rows are the bare connection names, the strip's tabs carry their folder: "Lighthouse/build-box").
strip_tabs() {
  osascript <<OSA 2>/dev/null | grep -E '^(Lighthouse/build-box|Harbor/Harbor · Worker)$' || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set out to ""
    repeat with sa in (scroll areas of window 1)
      repeat with t in (static texts of sa)
        try
          set out to out & (value of t) & linefeed
        end try
      end repeat
    end repeat
    return out
  end tell
end tell
OSA
}
tab_count() { strip_tabs | grep -c . || true; }
# Headers and the strip rebuild on every attempt, so a single AX read can land mid-rebuild; counts are
# checked with a short wait for the expected value instead.
tabs_are() { [ "$(tab_count)" = "$1" ]; }
tiles_are() { [ "$(label_count "×")" = "$1" ]; }

runs() { if [ -f "$STATE/runs" ]; then wc -l < "$STATE/runs" | tr -d ' '; else echo 0; fi; }
overlay_up() { texts | cut -d'|' -f1 | grep -q '^Reconnecting to '; }
label_count() { texts | cut -d'|' -f1 | grep -cx "$1" || true; }

# wait_for <seconds> <description> <command…> — poll until the command succeeds.
wait_for() {
  local limit="$1" what="$2"; shift 2
  local start; start=$(date +%s)
  until "$@"; do
    [ $(( $(date +%s) - start )) -lt "$limit" ] || fail "timed out after ${limit}s waiting for: $what"
    pause 0.5
  done
}
overlay_gone() { ! overlay_up; }
runs_at_least() { [ "$(runs)" -ge "$1" ]; }

# click_label <label> — click the centre of a window-level label.
click_label() {
  local at
  at="$(texts | awk -F'|' -v l="$1" '$1==l{print int($2+$4/2), int($3+$5/2); exit}')"
  [ -n "$at" ] || fail "label '$1' is not on screen"
  # shellcheck disable=SC2086
  click 1 $at
}

# drop_link — wait until the session has been up long enough to count as connected (the policy
# shows the error instead for a first failure under 10 s on a live network), then cut it.
drop_link() {
  pause 11
  touch "$STATE/down" "$STATE/drop"
}
restore_link() { rm -f "$STATE/down" "$STATE/drop"; }

launch() {   # launch <theme> <autoReconnect true|false>
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  rm -f "$STATE"/*
  local tabs='[{"id":"P1","kind":{"connection":{"id":"A1111111-0000-4000-8000-000000000003"}},"title":"build-box","locked":true},{"id":"P2","kind":{"connection":{"id":"A1111111-0000-4000-8000-000000000002"}},"title":"Harbor · Worker","locked":true}]'
  local prefs
  prefs="$(printf '{"themeKey":"%s","workspaceLayout":"classic","missionMode":"grid","missionLayout":"2x2","missionTracker":"off","autoReconnect":%s,"openTabs":%s,"activeTabId":"P1"}' "$1" "$2" "$tabs")"
  defaults write "$DOMAIN" bosun.preferences -data "$(printf '%s' "$prefs" | xxd -p | tr -d '\n')"
  PATH="$WORK/bin:$PATH" RECONNECT_VERIFY_STATE="$STATE" BOSUN_UI_TEST=1 "$BIN" >/dev/null 2>&1 &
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
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  # Both saved connection tabs start their (fake) ssh.
  wait_for 15 "both connection tabs to start ssh" runs_at_least 2
}

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  launch "$THEME" true
  echo "── $THEME (pid $APP_PID)"
  front
  wait_for 5 "the two saved connection tabs" tabs_are 2

  # 1. keep-alive options on the ssh command line.
  grep -q -- "-o ServerAliveInterval=15 -o ServerAliveCountMax=3" "$STATE/args" \
    || fail "ssh should get keep-alive options, got: $(cat "$STATE/args")"
  echo "✓ [$THEME] ssh runs with keep-alive: $(cat "$STATE/args")"

  # 2. drop → overlay in place, no tab closes, attempts continue while the host is down. Both tabs
  #    lose their link; build-box is colored (#102), which used to close its tab outright.
  BEFORE="$(runs)"
  drop_link
  wait_for 15 "the reconnect overlay after the drop" overlay_up
  wait_for 5 "both tabs to stay on the drop" tabs_are 2
  wait_for 15 "failed attempts while the host is down" runs_at_least $((BEFORE + 4))
  overlay_up || fail "the overlay went away while the host is still down"
  wait_for 5 "both tabs to stay while reconnecting" tabs_are 2
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/reconnect-verify-$THEME-classic.png"
  echo "✓ [$THEME] drop: 'Reconnecting to build-box…' in place, both tabs kept, $(( $(runs) - BEFORE )) attempts so far"

  # 3. host back → the next attempt connects and the overlay goes, in the same tabs.
  restore_link
  wait_for 40 "the overlay to go after the host came back" overlay_gone
  wait_for 5 "both tabs after reconnecting" tabs_are 2
  echo "✓ [$THEME] back up: both tabs reconnected in place after $(runs) ssh runs"

  # 4. Retry now → an attempt at once.
  drop_link
  wait_for 15 "the overlay after the second drop" overlay_up
  pause 1.5
  BEFORE="$(runs)"
  click_label "Retry now"
  wait_for 3 "Retry now to start an attempt" runs_at_least $((BEFORE + 1))
  restore_link
  wait_for 40 "the overlay to go after Retry now" overlay_gone
  echo "✓ [$THEME] Retry now starts an attempt at once"

  # 5. Mission Control: the overlay shows inside the tiles, and the tiles stay.
  key 'key code 46 using {control down, command down}'; pause 2.0   # ⌃⌘M
  wait_for 5 "Mission Control to show 2 tiles" tiles_are 2
  drop_link
  wait_for 15 "the overlay inside the Mission Control tiles" overlay_up
  wait_for 5 "both tiles to stay on the drop" tiles_are 2
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/reconnect-verify-$THEME-mission.png"
  restore_link
  wait_for 40 "the overlay to go in Mission Control" overlay_gone
  wait_for 5 "both tiles after reconnecting in Mission Control" tiles_are 2
  key 'key code 46 using {control down, command down}'; pause 2.0   # back to classic
  echo "✓ [$THEME] Mission Control: overlays inside the tiles, 2 tiles before and after"

  # 6. Close on the overlay closes that pane (the active build-box tab); the other keeps reconnecting.
  drop_link
  wait_for 15 "the overlay before Close" overlay_up
  click_label "Close"
  pause 2
  wait_for 5 "Close to leave exactly one tab" tabs_are 1
  restore_link
  wait_for 40 "the remaining tab to reconnect" overlay_gone
  echo "✓ [$THEME] Close on the overlay closes its pane; the other reconnects"

  # 7. exit → normal end, no reconnect, tab kept with ghostty's exit screen.
  pause 2
  BEFORE="$(runs)"
  key 'keystroke "exit"'; key 'key code 36'
  pause 4
  overlay_up && fail "typing exit should not start a reconnect"
  [ "$(runs)" = "$BEFORE" ] || fail "typing exit should not run ssh again ($BEFORE → $(runs))"
  wait_for 5 "the tab to stay on its exit screen after exit" tabs_are 1
  echo "✓ [$THEME] exit ends the session normally (no reconnect, tab kept)"

  # 8. Setting off → no keep-alive, no reconnect, and no tab vanishes (ghostty's exit screen instead).
  launch "$THEME" false
  grep -q -- "ServerAlive" "$STATE/args" && fail "with reconnect off, ssh should get no keep-alive options"
  BEFORE="$(runs)"
  drop_link
  pause 6
  overlay_up && fail "with reconnect off, a drop should not show the overlay"
  [ "$(runs)" = "$BEFORE" ] || fail "with reconnect off, nothing should run ssh again ($BEFORE → $(runs))"
  wait_for 5 "with reconnect off, both tabs to stay on their exit screen" tabs_are 2
  restore_link
  echo "✓ [$THEME] off: no keep-alive options, no reconnect, both tabs kept"
done

echo "PASS: SSH reconnect in place (keep-alive, drop, back up, retry now, Mission Control, close, exit, off) in: $THEMES"
