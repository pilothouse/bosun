# shellcheck shell=bash
#
# ax.sh — accessibility helpers and Mission Control geometry shared by the GUI verification scripts
# (ui-verify.sh, duplicate-verify.sh, color-verify.sh and the Mission Control *-verify.sh scripts).
# Source it; don't execute it.
#
# Bosun draws its UI over Metal, and two properties of the resulting accessibility tree are
# non-obvious enough to be worth stating once, here, instead of rediscovering them per script:
#
#   1. `entire contents of window 1` returns an EMPTY list. AppleScript's recursion does not descend
#      this view hierarchy at all — a traversal written that way silently finds nothing and every
#      assertion built on it passes vacuously. (That is exactly what happened to ui-verify.sh's
#      seeded-text check until #101.)
#   2. The labels ARE reachable one level down: as direct `static text` children of the window and of
#      each of its `scroll area`s. The connection rail, the org/repo panel and the detail pane are
#      each one of those scroll areas.
#
# A third property matters when *driving* the UI rather than reading it: rows are `AXStaticText`, not
# `AXButton`, so they can be located but not clicked through AX — use `ax_center` to get a point and
# click it with a synthesised event. Contextual menus aren't in the tree at all; drive them with
# NSMenu type-select. See Tests/UITests/README.md.
#
# A fourth matters to every loop over labels: iterate a SNAPSHOT, `repeat with t in (get properties
# of every static text of …)`, never `repeat with t in (static texts of …)`. The latter makes `t` an
# index reference that is re-resolved on every property read, so when a label appears or disappears
# mid-loop, `position`, `size` and `value` can come from different labels. reconnect-verify.sh got
# "Close" paired with the "Retry now" pill's position (the pill hides while an attempt runs) and
# clicked Retry instead. The snapshot is one Apple event, so it is also much faster.

# ── Mission Control geometry ────────────────────────────────────────────────────────────────────────
# Offsets in points at 100 % zoom, mirrored from the views. The scripts find a control through the
# accessibility tree, then aim at a point a fixed distance from it; keeping those distances here, in one
# place, keeps the scripts in step when a view's layout changes.

# A connection rail row (ConnectionRailView.connRow), from the left edge of the rail's scroll area —
# which sits 1pt left of the row: the connection's 3pt color stripe, then plain panel up to the 22pt
# icon box (16pt into the row). Both layouts share the rail.
RAIL_STRIPE_X=1
RAIL_PLAIN_X=6

# A tile's header (MissionTileView.buildHeader), from the tile's left edge: where the status mark starts
# (the 10pt done check; the 8pt dot starts 1pt further in) and where the title label starts. The "×"
# label starts this far in from the tile's right edge. The title is the label right after the "×".
MC_TILE_STATUS_X=9
MC_TILE_TITLE_X=23
MC_TILE_CLOSE_INSET=26
# The terminal's first text rows start about this far below the title's centre (30pt header, 2×2 grid).
MC_TILE_TEXT_BELOW_TITLE=19

# A Focus-view session card (MissionFocusCardsView.makeCard): its title and meta labels start this far
# in from the card's left edge; the title this far down, the meta line ("needs you …") this far down.
MC_CARD_TEXT_X=22
MC_CARD_TITLE_Y=7
MC_CARD_META_Y=25

# The bar (MissionBarView): the ▾ preset button's centre sits this far left of the "All N" filter pill's
# left edge (12pt group gap + half of the 34pt button).
MC_BAR_DENSE_LEFT_OF_ALL=29
# While a tile is dragged, numbered page chips sit right before the "›" pill: this wide (one-digit
# pages), with this gap between buttons.
MC_BAR_PAGE_CHIP_W=28
MC_BAR_BUTTON_GAP=2

# The title bar (TitlebarView, 34pt at 100 % zoom): the ⟳ refresh icon's centre sits this far left of
# the window's right edge, on the bar's middle line. It has no label to find it by.
TITLEBAR_REFRESH_FROM_RIGHT=145
TITLEBAR_MID_Y=17

# ax_texts <pid> — every rendered label in the main window, one per line.
ax_texts() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $1)
    set out to ""
    repeat with t in (get properties of every static text of window 1)
      try
        set out to out & (value of t) & linefeed
      end try
    end repeat
    repeat with sa in (scroll areas of window 1)
      repeat with t in (get properties of every static text of sa)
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

# ax_center <pid> <label> — "x,y" screen centre of the label whose value is exactly <label>
# (top-left origin, matching CGEvent). Empty output means it isn't on screen.
ax_center() {
  osascript <<OSA 2>/dev/null || true
tell application "System Events"
  tell (first process whose unix id is $1)
    repeat with sa in (scroll areas of window 1)
      repeat with t in (get properties of every static text of sa)
        try
          if (value of t) is "$2" then
            set p to position of t
            set z to size of t
            return (((item 1 of p) + ((item 1 of z) div 2)) as string) & "," & (((item 2 of p) + ((item 2 of z) div 2)) as string)
          end if
        end try
      end repeat
    end repeat
  end tell
end tell
OSA
}
