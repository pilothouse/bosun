#!/usr/bin/env bash
#
# claude-activity-verify.sh — end-to-end GUI test for Claude Code activity in Mission Control tiles
# (issue #137), in every theme.
#
# For each theme it launches the app in UI-test mode (BOSUN_UI_TEST=1) straight into Mission Control
# with "Show Claude Code activity" on and CLAUDE_CONFIG_DIR pointing at a scratch folder, opens a new
# local tab (tagged LC_BOSUN_PANE=<pane id>), and starts a fake Claude Code in it: a long-running process
# that inherits the pane's environment, registered in the scratch `sessions/<pid>.json` the way Claude
# Code registers itself. The script then writes transcript lines and checks, through the accessibility
# tree:
#   1. the tile header shows the latest tool call after the title ("· Edit Foo.swift");
#   2. hovering it lists recent calls newest first, then context size and call count;
#   3. the tiles kept their frames (the label lives in the existing header row);
#   4. a new transcript line replaces the label ("· Bash swift test --filter Tap");
#   5. when the fake Claude exits, the label goes away.
# Screenshots land in .build/claude-activity-verify-<theme>.png.
#
# The fake Claude is an ad-hoc re-signed copy of /bin/sleep: macOS hides the environment of Apple
# platform binaries from `ps -E`, which the poll uses to find the pane's process.
#
# Isolation: a copy of the binary, `.build/debug/BosunClaudeActivityVerify`, gets its own UserDefaults
# domain (seeded per theme, deleted afterwards). Your real ~/.claude is never read: the app and the
# fake Claude only see the scratch CLAUDE_CONFIG_DIR. Keystrokes are sent only while this script's
# process is frontmost, and only processes it started are killed.
#
# Usage:
#   swift build --disable-sandbox                # once, so .build/debug/Bosun exists
#   bash scripts/claude-activity-verify.sh       # all four themes
#   THEMES="nord" bash scripts/claude-activity-verify.sh
#
# Needs a real, unlocked GUI session plus Accessibility + Automation permission for the controlling
# terminal — same as the other *-verify.sh scripts.
#
# Exit 0 = every check passed in every theme. Non-zero = a hard failure (the message says which).

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_BIN="$REPO/.build/debug/Bosun"
BIN="$REPO/.build/debug/BosunClaudeActivityVerify"
DOMAIN="BosunClaudeActivityVerify"
THEMES="${THEMES:-operator carbon nord light}"
# shellcheck source=lib/ax.sh
. "$REPO/scripts/lib/ax.sh"     # MC_* geometry shared with the other Mission Control scripts

[ -x "$SRC_BIN" ] || { echo "✗ missing binary: $SRC_BIN — run: swift build --disable-sandbox" >&2; exit 1; }

SCRATCH="$(mktemp -d -t claudeactivity)"
CFG="$SCRATCH/claude"
STANDIN="$SCRATCH/claude-standin"
FAKE="$SCRATCH/fake-claude.sh"
TRANSCRIPT="$CFG/projects/-w/verify-1.jsonl"
mkdir -p "$CFG/sessions" "$CFG/projects/-w"
cp /bin/sleep "$STANDIN"
codesign --force --sign - "$STANDIN" 2>/dev/null
# Started in the pane, so it inherits LC_BOSUN_PANE; registers itself like Claude Code does.
cat >"$FAKE" <<'SH'
"$2" 600 &
pid=$!
printf '{"pid":%s,"sessionId":"verify-1","cwd":"/w","status":"busy"}' "$pid" > "$1/sessions/$pid.json"
echo "fake claude $pid"
wait
SH

CAF=""; APP_PID=""
stop_app() {
  if [ -n "$APP_PID" ]; then kill "$APP_PID" 2>/dev/null || true; wait "$APP_PID" 2>/dev/null || true; fi
  APP_PID=""
}
stop_fake() { pkill -f "$STANDIN" 2>/dev/null || true; }
cleanup() {
  stop_app
  stop_fake
  [ -n "$CAF" ] && kill "$CAF" 2>/dev/null || true
  rm -f "$BIN"
  rm -rf "$SCRATCH"
  defaults delete "$DOMAIN" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

pause() { python3 -c "import time; time.sleep($1)"; }
fail() {
  echo "✗ [$THEME] $*" >&2
  [ -n "${WX:-}" ] && screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/claude-activity-verify-$THEME-fail.png" \
    && echo "  screenshot: .build/claude-activity-verify-$THEME-fail.png" >&2
  exit 1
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
  [ "$frontmost" = "$APP_PID" ] || fail "another app is frontmost (pid $frontmost, $(ps -o comm= -p "$frontmost" 2>/dev/null)); refusing to type"
  osascript -e "tell application \"System Events\" to $1" >/dev/null 2>&1 || true
}

run_in_focused() { key "keystroke \"$1\""; key "key code 36"; }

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

has_text() { texts | cut -d'|' -f1 | grep -qxF "$1"; }

# help_of <label> — the hover text (AXHelp, i.e. the tool tip) of the window-level label with that value.
help_of() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $APP_PID)
    repeat with t in (get properties of every static text of window 1)
      if (value of t) is "$1" then return (help of t)
    end repeat
    return ""
  end tell
end tell
OSA
}

# wait_text <label> <seconds> — until the label shows; wait_gone <label> <seconds> — until it doesn't.
wait_text() { for _ in $(seq 1 $(($2 * 2))); do has_text "$1" && return 0; pause 0.5; done; return 1; }
wait_gone() { for _ in $(seq 1 $(($2 * 2))); do has_text "$1" || return 0; pause 0.5; done; return 1; }

# tiles — "x y" of each tile title (the label right after each header's "×"), sorted.
tiles() {
  texts | python3 -c '
import sys
rows = [l.rstrip("\n").split("|") for l in sys.stdin if l.count("|") == 4]
print("\n".join(sorted(f"{rows[i+1][1]} {rows[i+1][2]}" for i, r in enumerate(rows[:-1]) if r[0] == "×")))'
}

tool_line() {  # tool_line <name> <input json>
  printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"%s","input":%s}]}}\n' "$1" "$2"
}

caffeinate -dis & CAF=$!

for THEME in $THEMES; do
  stop_app
  stop_fake
  rm -f "$CFG"/sessions/* "$TRANSCRIPT"
  # A fresh file each time: copying over a binary that just ran keeps its inode, and macOS then kills
  # the next launch for an invalid code signature.
  rm -f "$BIN"
  cp "$SRC_BIN" "$BIN"
  PREFS='{"themeKey":"%s","workspaceLayout":"missionControl","missionLayout":"2x2","missionTracker":"off","claudeActivity":true}'
  defaults write "$DOMAIN" bosun.preferences -data "$(printf "$PREFS" "$THEME" | xxd -p | tr -d '\n')"

  CLAUDE_CONFIG_DIR="$CFG" BOSUN_UI_TEST=1 "$BIN" >/dev/null 2>&1 &
  APP_PID=$!

  main_up=0
  for _ in $(seq 1 40); do
    ps -p "$APP_PID" >/dev/null 2>&1 || { echo "✗ app exited early (no Metal display?)" >&2; exit 1; }
    W=$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get item 1 of (get size of window 1)' 2>/dev/null || echo 0)
    [ "${W:-0}" -ge 1000 ] 2>/dev/null && { main_up=1; break; }
    pause 0.5
  done
  [ "$main_up" = 1 ] || fail "main window never appeared"
  echo "── $THEME (pid $APP_PID)"
  pause 1.5

  # A new tab: opened after the saved preferences loaded, so it carries the pane tag (the launch tab
  # is created before they load).
  key 'keystroke "t" using {command down}'; pause 2.0
  read -r WX WY WW WH <<<"$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get {position, size} of window 1' | tr -d ',')"
  BEFORE="$(tiles)"
  [ "$(echo "$BEFORE" | grep -c .)" -ge 2 ] || fail "expected 2 tiles, found: $(echo "$BEFORE" | tr '\n' ';')"

  run_in_focused "sh $FAKE $CFG $STANDIN"
  pause 1.0
  pgrep -f "$STANDIN" >/dev/null || fail "the fake Claude didn't start in the new tab"
  { tool_line Read '{"file_path":"/w/Sources/a.swift"}'
    tool_line Edit '{"file_path":"/w/Sources/Foo.swift"}'
    printf '{"type":"assistant","message":{"content":[],"usage":{"input_tokens":12,"cache_read_input_tokens":84000,"cache_creation_input_tokens":300}}}\n'
  } >>"$TRANSCRIPT"

  # 1. the label
  wait_text "· Edit Foo.swift" 10 || fail "tile header never showed '· Edit Foo.swift': $(texts | cut -d'|' -f1 | tr '\n' ';')"
  echo "✓ [$THEME] header shows the latest tool call"

  # 2. the hover text
  HELP="$(help_of "· Edit Foo.swift")"
  EXPECTED="$(printf 'Edit Foo.swift\nRead a.swift\ncontext 84k tokens · 2 tool calls')"
  [ "$HELP" = "$EXPECTED" ] || fail "tooltip should be '$EXPECTED', got '$HELP'"
  echo "✓ [$THEME] tooltip lists recent calls, context and count"

  # 3. no layout shift
  AFTER="$(tiles)"
  [ "$AFTER" = "$BEFORE" ] || fail "tiles moved: before '$(echo "$BEFORE" | tr '\n' ';')' after '$(echo "$AFTER" | tr '\n' ';')'"
  echo "✓ [$THEME] tile frames unchanged"
  screencapture -x -o -R"$WX,$WY,$WW,$WH" "$REPO/.build/claude-activity-verify-$THEME.png"

  # 4. the label follows the transcript
  tool_line Bash '{"command":"swift test --filter Tap"}' >>"$TRANSCRIPT"
  wait_text "· Bash swift test --filter Tap" 10 || fail "label didn't follow the new tool call"
  has_text "· Edit Foo.swift" && fail "the old label is still shown"
  echo "✓ [$THEME] label follows new transcript lines"

  # 5. Claude exits → the label goes
  stop_fake
  wait_gone "· Bash swift test --filter Tap" 20 || fail "label still shown after the fake Claude exited"
  echo "✓ [$THEME] label clears when Claude exits"
  echo "✓ [$THEME] screenshot: .build/claude-activity-verify-$THEME.png"
done

echo "PASS: Claude Code activity in tiles (label, tooltip, no shift, follow, clear) in: $THEMES"
