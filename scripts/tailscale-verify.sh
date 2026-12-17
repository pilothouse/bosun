#!/usr/bin/env bash
#
# tailscale-verify.sh — end-to-end GUI test for a connection's Tailscale address (issue #138), in every
# theme.
#
# No SSH server is involved. A fake `ssh` is put first on the app's PATH (only for the test app's
# process); it records its arguments and stays up like a live session. The seeded "studio" connection
# has main host 127.0.0.1:47220 and Tailscale address studio.tail1234.ts.net. This script opens or
# closes a TCP listener on 127.0.0.1:47220 to make the main host answer or stay silent. For each theme
# it launches the app in UI-test mode (BOSUN_UI_TEST=1) and checks:
#   1. main host silent → ssh dials the Tailscale address and checks the host key under the main host
#      (`-o HostKeyAlias=127.0.0.1`);
#   2. main host answering → ssh dials 127.0.0.1 with no HostKeyAlias (the command as it always was);
#   3. Edit… shows the box ticked with the address; unticking and saving clears it;
#   4. ticking with an empty address shows "Tailscale address is empty"; typing one and saving keeps it.
# Screenshots land in .build/tailscale-verify-<theme>-sheet.png.
#
# Isolation: the run uses a copy of the binary, `.build/debug/BosunTailscaleVerify`, so it gets its own
# UserDefaults domain (seeded per theme, deleted afterwards) and its own process name. Your real
# preferences, ~/.ssh and any running Bosun are never touched; keystrokes and clicks are sent only while
# this script's process is frontmost, and only that process is killed.
#
# Usage:
#   swift build --disable-sandbox           # once, so .build/debug/Bosun exists
#   bash scripts/tailscale-verify.sh        # all four themes
#   THEMES="nord" bash scripts/tailscale-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as reconnect-verify.sh.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
BIN="$REPO/.build/debug/BosunTailscaleVerify"
DOMAIN="BosunTailscaleVerify"
THEMES="${THEMES:-operator carbon nord light}"
PORT=47220
TAILSCALE="studio.tail1234.ts.net"
# The app's main window, by subrole. Never `window 1`: that is whichever of the app's windows is in
# front, and macOS can put a transient one of its own there — an empty AXDialog showed up about a second
# after the Edit sheet focused a field (likely the input-source indicator, with several keyboard layouts
# enabled), and every label and field query then came back empty.
MAIN_WINDOW='(first window whose subrole is "AXStandardWindow")'
. "$REPO/scripts/lib/tools.sh"
CLICKER="$(build_tool clicks)" || exit 1
WORK="$(mktemp -d -t tailscaleverify)"
STATE="$WORK/state"
mkdir -p "$STATE" "$WORK/bin"

[ -x "$SRC_BIN" ] || { echo "✗ missing binary: $SRC_BIN — run: swift build --disable-sandbox" >&2; exit 1; }

CAF=""; APP_PID=""; LISTENER=""
stop_app() {
  if [ -n "$APP_PID" ]; then kill "$APP_PID" 2>/dev/null || true; wait "$APP_PID" 2>/dev/null || true; fi
  APP_PID=""
}
stop_listener() {
  if [ -n "$LISTENER" ]; then kill "$LISTENER" 2>/dev/null || true; wait "$LISTENER" 2>/dev/null || true; fi
  LISTENER=""
}
cleanup() {
  stop_app
  stop_listener
  [ -n "$CAF" ] && kill "$CAF" 2>/dev/null || true
  rm -f "$BIN"
  rm -rf "$WORK"
  defaults delete "$DOMAIN" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

pause() { python3 -c "import time; time.sleep($1)"; }
fail() {
  echo "✗ [$THEME] $*" >&2
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/tailscale-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/tailscale-verify-$THEME-fail.png" >&2
  exit 1
}

port_open() { python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.5); sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)"; }
start_listener() {
  python3 -c "
import socket
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', $PORT)); s.listen(16)
while True:
    c, _ = s.accept(); c.close()
" &
  LISTENER=$!
  for _ in $(seq 1 20); do port_open && return 0; pause 0.2; done
  fail "the listener on 127.0.0.1:$PORT never came up"
}

port_open && { echo "✗ something already listens on 127.0.0.1:$PORT — free it first" >&2; exit 1; }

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
click() { guard_front; "$CLICKER" "$@"; pause 1.0; }

# texts — every window-level label as "value|x|y|w|h", one per line (the sheet's labels live here).
texts() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set out to ""
    repeat with t in (get properties of every static text of $MAIN_WINDOW)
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
has_label() { texts | cut -d'|' -f1 | grep -qx "$1"; }
has_label_prefix() { texts | cut -d'|' -f1 | grep -q "^$1"; }
no_label() { ! has_label "$1"; }

# field_values — the values of the window's text fields, one per line.
field_values() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set out to ""
    repeat with f in (get properties of every text field of $MAIN_WINDOW)
      try
        set out to out & (value of f) & linefeed
      end try
    end repeat
    return out
  end tell
end tell
OSA
}

click_label() {
  local at
  at="$(texts | awk -F'|' -v l="$1" '$1==l{print int($2+$4/2), int($3+$5/2); exit}')"
  [ -n "$at" ] || fail "label '$1' is not on screen"
  # shellcheck disable=SC2086
  click 1 $at
}

# row_center <label> — "x y" centre of the rail row labelled <label> (the leftmost scroll area). Retries
# while the accessibility tree fills in after launch or a rail rebuild; empty means it never appeared.
row_center() {
  local at=""
  for _ in $(seq 1 10); do
    at="$(row_center_once "$1")"
    [ -n "$at" ] && break
    pause 0.5
  done
  echo "$at"
}

row_center_once() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    set best to ""
    set bestX to 100000
    repeat with sa in (scroll areas of $MAIN_WINDOW)
      set q to position of sa
      set sx to item 1 of q
      if sx < bestX then
        repeat with t in (get properties of every static text of sa)
          try
            if (value of t) is "$1" then
              set p to position of t
              set z to size of t
              set best to (((item 1 of p) + ((item 1 of z) div 2)) as string) & " " & (((item 2 of p) + ((item 2 of z) div 2)) as string)
              set bestX to sx
              exit repeat
            end if
          end try
        end repeat
      end if
    end repeat
    return best
  end tell
end tell
OSA
}

wait_for() {
  local limit="$1" what="$2"; shift 2
  local start; start=$(date +%s)
  until "$@"; do
    [ $(( $(date +%s) - start )) -lt "$limit" ] || fail "timed out after ${limit}s waiting for: $what"
    pause 0.5
  done
}

runs() { if [ -f "$STATE/runs" ]; then wc -l < "$STATE/runs" | tr -d ' '; else echo 0; fi; }
runs_at_least() { [ "$(runs)" -ge "$1" ]; }
last_args() { tail -1 "$STATE/runs"; }

# open_studio — double-click the "studio" rail row; waits for one more ssh run.
open_studio() {
  local before at
  before="$(runs)"
  at="$(row_center studio)"
  [ -n "$at" ] || fail "rail row 'studio' not found"
  # shellcheck disable=SC2086
  click 2 $at
  wait_for 10 "ssh to start for studio" runs_at_least $((before + 1))
}

# edit_studio — open the sheet through the rail's context menu ("Edit…").
edit_studio() {
  local at
  at="$(row_center studio)"
  [ -n "$at" ] || fail "rail row 'studio' not found"
  # shellcheck disable=SC2086
  click 1 $at right
  key 'keystroke "edi"'
  pause 0.3
  key "key code 36"
  wait_for 5 "the Edit connection sheet" has_label "Edit connection"
}

# ── the fake ssh ──────────────────────────────────────────────────────────────────────────────────
cat > "$WORK/bin/ssh" <<'FAKE'
#!/bin/bash
# Fake ssh for tailscale-verify.sh: records its arguments, then stays up like a live session.
echo "$*" >> "$TAILSCALE_VERIFY_STATE/runs"
echo "fake ssh: connected"
while :; do sleep 1; done
FAKE
chmod +x "$WORK/bin/ssh"

launch() {   # launch <theme>
  stop_app
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  rm -f "$STATE"/*
  local prefs
  prefs="$(printf '{"themeKey":"%s","workspaceLayout":"classic","missionTracker":"off"}' "$1")"
  defaults write "$DOMAIN" bosun.preferences -data "$(printf '%s' "$prefs" | xxd -p | tr -d '\n')"
  PATH="$WORK/bin:$PATH" TAILSCALE_VERIFY_STATE="$STATE" BOSUN_UI_TEST=1 "$BIN" >/dev/null 2>&1 &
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
  # The first synthetic click after the app activates is swallowed by window activation: prime it.
  front
  local at; at="$(row_center beacon)"
  [ -n "$at" ] || fail "rail row 'beacon' not found"
  # shellcheck disable=SC2086
  "$CLICKER" 1 $at
  pause 0.6
}

caffeinate -dis & CAF=$!                 # keep the display awake so Metal surfaces can be created

for THEME in $THEMES; do
  launch "$THEME"
  echo "── $THEME (pid $APP_PID)"

  # 1. Main host silent → Tailscale, host key checked under the main host.
  stop_listener
  open_studio
  case "$(last_args)" in
    *"-o HostKeyAlias=127.0.0.1"*"-p $PORT -- $TAILSCALE") ;;
    *) fail "silent main host: ssh got '$(last_args)', expected the Tailscale address with HostKeyAlias=127.0.0.1" ;;
  esac
  echo "✓ [$THEME] main host silent → ssh $(last_args)"

  # 2. Main host answering → the main host, command unchanged (no alias).
  start_listener
  open_studio
  case "$(last_args)" in
    *HostKeyAlias*) fail "answering main host: ssh got '$(last_args)', expected no HostKeyAlias" ;;
    *"-p $PORT -- 127.0.0.1") ;;
    *) fail "answering main host: ssh got '$(last_args)', expected it to end with '-p $PORT -- 127.0.0.1'" ;;
  esac
  echo "✓ [$THEME] main host answering → ssh $(last_args)"
  stop_listener

  # 3. The sheet shows the ticked box and the address; unticking and saving clears it.
  edit_studio
  has_label "☑" || fail "Edit sheet: the Tailscale box should be ticked"
  has_label_prefix "TAILSCALE ADDRESS" || fail "Edit sheet: the TAILSCALE ADDRESS row should show"
  field_values | grep -qx "$TAILSCALE" || fail "Edit sheet: no field holds $TAILSCALE"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/tailscale-verify-$THEME-sheet.png"
  click_label "Also via Tailscale"
  wait_for 3 "the box to untick" has_label "☐"
  has_label_prefix "TAILSCALE ADDRESS" && fail "unticked: the TAILSCALE ADDRESS row should hide"
  click_label "Save"
  wait_for 5 "the sheet to close" no_label "Edit connection"
  edit_studio
  has_label "☐" || fail "after unticking and saving, the box should stay unticked"
  echo "✓ [$THEME] Edit… shows the address; unticking clears it"

  # 4. Ticked + empty → error; typed + saved → kept.
  click_label "Also via Tailscale"
  wait_for 3 "the address row" has_label_prefix "TAILSCALE ADDRESS"
  click_label "Save"
  wait_for 3 "the empty-address error" has_label "Tailscale address is empty"
  key "keystroke \"$TAILSCALE\""   # ticking focused the address field
  click_label "Save"
  wait_for 5 "the sheet to close" no_label "Edit connection"
  edit_studio
  has_label "☑" || fail "after typing an address and saving, the box should be ticked"
  field_values | grep -qx "$TAILSCALE" || fail "after saving, no field holds $TAILSCALE"
  key "key code 53"   # Esc closes the sheet
  wait_for 5 "the sheet to close" no_label "Edit connection"
  echo "✓ [$THEME] an empty address is refused; a typed one is saved"
done

echo "✓ tailscale-verify passed in: $THEMES"
