#!/bin/sh
# The one command that checks everything. Makes no sound and cannot reach the speakers.
# About 15 s.
set -eu
cd "$(dirname "$0")/.."
zig fmt --check build.zig build.zig.zon src
zig build test
zig build -Doptimize=safe
python3 -I tests/program.py zig-out/bin/lull
