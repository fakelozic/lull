#!/bin/sh
# Builds lull for release and runs the tray, media key and single instance checks against real KDE
# parts (kded's tray watcher, Plasma's tray widget), on private, invisible servers. About 4 min.
# Usage: scripts/desktop-e2e.sh [OUT_DIR]   (pictures and logs land there; default .zig-cache/desktop-e2e)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$root/.zig-cache/desktop-e2e}
rm -rf "$out"; mkdir -p "$out"
(cd "$root" && zig build -Doptimize=ReleaseSafe)
exec "$root/scripts/window-sandbox.sh" "$out" /usr/bin/python3 /lull/tests/e2e/desktop_e2e.py
