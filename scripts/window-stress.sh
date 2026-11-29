#!/bin/sh
# Attacks both processes with the window open, on private, invisible servers. Fails at 50 MB. About 10 min.
# Usage: scripts/window-stress.sh [SOAK_SECONDS] [test,names]   (logs and pictures land in .zig-cache/window-stress)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=$root/.zig-cache/window-stress
rm -rf "$out"; mkdir -p "$out"
(cd "$root" && zig build -Doptimize=ReleaseSafe)
exec "$root/scripts/window-sandbox.sh" "$out" /usr/bin/python3 /lull/tests/e2e/window_stress.py "$@"
