#!/bin/sh
# Silent end-to-end test of the release build on a private sound server. About three minutes.
# The checks are the Rust Lull's tests/e2e/e2e.py, unchanged except for the binary's path.
# Needs: bwrap, pipewire, wireplumber, pactl, parec, cc, and the rain file in ~/Music/lull.
set -eu
cd "$(dirname "$0")/.."
zig build -Doptimize=safe
out=zig-out/e2e
rm -rf "$out"
mkdir -p "$out"
cc -O2 -o "$out/reference" tests/e2e/reference.c
"$out/reference" "$HOME/Music/lull/Rain on Window with Thunder (8h).opus" 136320000 576000 "$out/reference.raw"
status=0
scripts/sandbox.sh "$out" /usr/bin/python3 -I /lull/tests/e2e/e2e.py || status=$?
exit "$status"
