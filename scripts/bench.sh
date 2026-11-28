#!/bin/sh
# Measures builds side by side on a private sound server. Silent. About 3 minutes per build.
# Usage: scripts/bench.sh NAME=BINARY [NAME=BINARY ...]   (binaries inside this repo)
set -eu
cd "$(dirname "$0")/.."
out=zig-out/bench
rm -rf "$out"
mkdir -p "$out"
args=""
for pair in "$@"; do args="$args ${pair%%=*}=/lull/${pair#*=}"; done
# shellcheck disable=SC2086
exec scripts/sandbox.sh "$out" /usr/bin/python3 -I /lull/tests/e2e/bench.py $args
