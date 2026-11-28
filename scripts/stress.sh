#!/bin/sh
# Stress test of terminal mode: fails at 50 MB. Private sound server only: silent. About 6 minutes plus the soak.
# Usage: scripts/stress.sh [BINARY inside this repo] [SOAK_SECONDS] [test,names]
set -eu
cd "$(dirname "$0")/.."
binary=${1:-zig-out/bin/lull}
[ "$binary" != zig-out/bin/lull ] || zig build -Doptimize=safe
out=zig-out/stress
rm -rf "$out"
mkdir -p "$out"
shift 2>/dev/null || true
exec scripts/sandbox.sh "$out" /usr/bin/python3 -I /lull/tests/e2e/stress.py "/lull/$binary" "$@"
