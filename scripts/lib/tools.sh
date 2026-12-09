# shellcheck shell=bash
# Helper binaries the GUI verify scripts share, compiled into .build/ from scripts/lib/<name>.swift.
#
# One source per helper. Each script used to embed its own copy and compile it to the same .build
# path only when the binary was missing, so whichever script ran first decided what the others got:
# after focus-verify.sh had built `clicks`, focuslist-verify.sh's `clicks 0` (park the cursor) became
# a real click. A binary older than its source is rebuilt, so a fix reaches every script.
#
# Needs $REPO (the repo root). Usage:
#   . "$REPO/scripts/lib/tools.sh"
#   CLICKER="$(build_tool clicks)" || exit 1

# build_tool <name> — print the path of .build/<name>, compiling scripts/lib/<name>.swift first when
# the binary is missing or older than the source.
build_tool() {
  local name="$1" src bin
  src="$REPO/scripts/lib/$name.swift"
  bin="$REPO/.build/$name"
  [ -f "$src" ] || { echo "✗ no helper source: $src" >&2; return 1; }
  if [ ! -x "$bin" ] || [ "$src" -nt "$bin" ]; then
    mkdir -p "$REPO/.build"
    swiftc -O "$src" -o "$bin" 2>/dev/null || { echo "✗ could not compile the $name helper" >&2; return 1; }
  fi
  printf '%s\n' "$bin"
}
