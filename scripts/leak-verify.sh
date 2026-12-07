#!/usr/bin/env bash
#
# leak-verify.sh — regression check: closing a terminal tab frees its libghostty surface.
#
# Each console is a `GhosttySurfaceView` whose `deinit` calls `ghostty_surface_free`, which tears down
# the surface's Metal renderer, IOSurface swapchain, CVDisplayLink and pty/child shell. If anything
# keeps a closed pane's view alive (a retain cycle in its callbacks, a stale dictionary entry, Mission
# Control holding the session), none of that is released: a three-day-old 1.3.0 build with one open
# tab held 12 live surfaces and ~1 GB, almost all of it GPU memory. `perf-sim.sh` measures only the
# open-tab peak and never closes anything, so it can't see this. This script does the one thing it
# skips: open N tabs, close them, and assert the live surface count (and the child shell count) falls
# back to where it started.
#
# How it counts: `heap <pid>` lists live instances per class, so the number of `GhosttySurfaceView`
# objects is read straight from the process — no instrumentation in the app. That works on any build,
# even the notarized one (`heap` can still enumerate a hardened process's objects). Prefer a local
# `swift build` anyway: run unbundled, it keeps its preferences in its own `Bosun` domain. Any
# Bosun.app (the installed one, or a CI .dmg) uses `dev.anvas.bosun` — your daily copy's preferences —
# and this run's tab churn would be persisted into that copy's open-tabs list. If you must point it
# at an app bundle, quit your own Bosun first and expect to reopen your tabs.
#
# Usage:
#   swift build --disable-sandbox     # once, so .build/debug/Bosun exists
#   bash scripts/leak-verify.sh       # or: TABS=8 BOSUN_APP_PATH=/path/to/Bosun bash scripts/leak-verify.sh
#
# Needs a real, unlocked GUI session (Metal/libghostty can't render on a locked display) plus
# Accessibility + Automation permission for the controlling terminal — same as ui-verify.sh. Runs in
# UI-test mode (BOSUN_UI_TEST=1), so the Keychain and the real connections.json are never touched.
#
# Exit 0 = every closed tab's surface and shell were freed. Non-zero = a leak or a driving failure.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${BOSUN_APP_PATH:-$REPO/.build/debug/Bosun}"
TABS="${TABS:-5}"

[ -x "$BIN" ] || { echo "✗ missing binary: $BIN — run: swift build --disable-sandbox" >&2; exit 1; }

CAF=""; APP_PID=""
# Kill only the instance this script launched. Never `pkill -x Bosun`: that would also quit the
# user's own running copy of the app.
cleanup() {
  [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null || true
  [ -n "$CAF" ] && kill "$CAF" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

fail() { echo "✗ $*" >&2; exit 1; }

# Live instances of one Swift class. The class column may be module-qualified in some builds.
live_instances() {
  heap "$APP_PID" 2>/dev/null | awk -v cls="$1" '$4 == cls || $4 ~ ("\\." cls "$") { n += $1 } END { print n + 0 }'
}

# The surfaces (what must be freed) and the dock's sessions. A closed tab's `TerminalSession` is
# dropped from the dock and holds no cycle, so its count proves ⌘W really closed the tabs — without
# it, "⌘W did nothing" and "the surfaces leaked" look identical.
live_surfaces() { live_instances GhosttySurfaceView; }
live_sessions() { live_instances TerminalSession; }

# Child processes of the app: one `login` (→ shell) per live surface.
child_shells() {
  pgrep -P "$APP_PID" 2>/dev/null | wc -l | tr -d ' '
}

# ⌘<key> to the frontmost app. ⌘T / ⌘W are libghostty's own keybinds on the focused surface (Bosun
# has no menu items for them), so they reach the dock's onNewTab / close callbacks.
command_key() {
  osascript -e 'tell application "System Events" to keystroke "'"$1"'" using command down' >/dev/null
}

caffeinate -dis & CAF=$!

BOSUN_UI_TEST=1 "$BIN" >/dev/null 2>&1 &
APP_PID=$!
echo "launched $BIN (pid $APP_PID) with BOSUN_UI_TEST=1"

# ── wait for the MAIN window (Bosun's min width is 1100pt) ────────────────────────────────────────
main_up=0
for _ in $(seq 1 40); do
  ps -p "$APP_PID" >/dev/null 2>&1 || fail "app exited early (no Metal display?)"
  W=$(osascript -e 'tell application "System Events" to tell (first process whose unix id is '"$APP_PID"') to get item 1 of (get size of window 1)' 2>/dev/null || echo 0)
  [ "${W:-0}" -ge 1000 ] 2>/dev/null && { main_up=1; break; }
  sleep 0.5
done
[ "$main_up" = 1 ] || fail "main window never appeared"
echo "✓ main window is up"

osascript -e 'tell application "System Events" to set frontmost of (first process whose unix id is '"$APP_PID"') to true' >/dev/null 2>&1 || true
sleep 2   # let the seed tab's shell start

BASE_SURFACES=$(live_surfaces)
BASE_SESSIONS=$(live_sessions)
BASE_SHELLS=$(child_shells)
[ "$BASE_SURFACES" -ge 1 ] || fail "no live GhosttySurfaceView found — is heap allowed on this binary?"
echo "baseline: $BASE_SURFACES surface(s), $BASE_SESSIONS session(s), $BASE_SHELLS shell(s)"

# ── open N tabs ───────────────────────────────────────────────────────────────────────────────────
for _ in $(seq 1 "$TABS"); do command_key t; sleep 0.8; done
sleep 1.5
OPEN_SURFACES=$(live_surfaces)
[ "$OPEN_SURFACES" -ge $((BASE_SURFACES + TABS)) ] \
  || fail "⌘T opened $((OPEN_SURFACES - BASE_SURFACES)) of $TABS tabs — is the console focused?"
echo "✓ opened $TABS tabs: $OPEN_SURFACES surface(s), $(child_shells) shell(s)"

# ── close the same N tabs ─────────────────────────────────────────────────────────────────────────
# A fresh shell has no foreground child, so ⌘W closes without a confirmation sheet.
for _ in $(seq 1 "$TABS"); do command_key w; sleep 0.8; done
sleep 2   # deferred close (DispatchQueue.main.async) + autorelease drain

AFTER_SURFACES=$(live_surfaces)
AFTER_SESSIONS=$(live_sessions)
AFTER_SHELLS=$(child_shells)
echo "after closing: $AFTER_SURFACES surface(s), $AFTER_SESSIONS session(s), $AFTER_SHELLS shell(s)"

[ "$AFTER_SESSIONS" -le "$BASE_SESSIONS" ] \
  || fail "⌘W closed only $((BASE_SESSIONS + TABS - AFTER_SESSIONS)) of $TABS tabs — a driving failure, not a leak"
echo "✓ the dock closed all $TABS tabs"
[ "$AFTER_SURFACES" -le "$BASE_SURFACES" ] \
  || fail "LEAK: $((AFTER_SURFACES - BASE_SURFACES)) closed surface(s) still alive (GPU memory + pty never freed)"
[ "$AFTER_SHELLS" -le "$BASE_SHELLS" ] \
  || fail "LEAK: $((AFTER_SHELLS - BASE_SHELLS)) closed tab shell(s) still running"
echo "✓ every closed tab freed its surface and its shell"
