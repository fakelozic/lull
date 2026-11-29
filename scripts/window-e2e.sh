#!/bin/sh
# Builds lull for release and runs the window end-to-end checks on private, invisible servers.
# Usage: scripts/window-e2e.sh [OUT_DIR]   (pictures and logs land there; default .zig-cache/e2e)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$root/.zig-cache/e2e}
rm -rf "$out"; mkdir -p "$out"
(cd "$root" && zig build -Doptimize=ReleaseSafe)
exec "$root/scripts/window-sandbox.sh" "$out" /usr/bin/python3 /lull/tests/e2e/window_e2e.py
