#!/bin/sh
# Checks the timer's floating glass on a private, invisible KWin (Wayland, 1920x1080), which has the
# layer-shell the glass needs and headless Mutter lacks. A PipeWire with a virtual sink and a session
# bus with a stand-in tray come with it, so lull runs whole. Memory is measured on the way.
# Usage: scripts/glass-sandbox.sh [OUT_DIR] [TEST [ARGS...]]   (pictures and logs land in OUT_DIR, default
# .zig-cache/glass; TEST is a file in tests/e2e, default glass_e2e.py)
# Inside: its own home, runtime folder and bus; the GPU's render node only (no display), no sound
# device, no network.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$root/.zig-cache/glass}
[ $# -gt 0 ] && shift
test=${1:-glass_e2e.py}
[ $# -gt 0 ] && shift
rm -rf "$out"; mkdir -p "$out"
(cd "$root" && zig build -Doptimize=ReleaseSafe)
out=$(realpath "$out")
gpu=""
for node in /dev/nvidiactl /dev/nvidia0; do [ -e "$node" ] && gpu="$gpu --dev-bind $node $node"; done
# A core limit of exactly 1 makes the kernel skip the dump handler, so a crash in here can't pop up
# KDE's crash reporter on the real desktop. KDE_DEBUG switches KCrash off too.
# shellcheck disable=SC2086
exec prlimit --core=1:1 -- bwrap --die-with-parent --unshare-all --new-session \
  --ro-bind /usr /usr --ro-bind /etc /etc \
  --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
  --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --tmpfs /var \
  --dev-bind /dev/dri/renderD128 /dev/dri/renderD128 $gpu --ro-bind /sys /sys \
  --dir /sandbox --perms 0700 --dir /sandbox/run --dir /sandbox/home --dir /sandbox/state \
  --ro-bind "$HOME/Music/lull" /sandbox/home/Music/lull --ro-bind "$root" /lull --bind "$out" /out \
  --clearenv --setenv KDE_DEBUG 1 --setenv PATH /usr/bin --setenv LANG C.UTF-8 --setenv HOME /sandbox/home \
  --setenv XDG_RUNTIME_DIR /sandbox/run --setenv XDG_STATE_HOME /sandbox/state --setenv XDG_CURRENT_DESKTOP KDE \
  --chdir /sandbox /bin/sh /lull/scripts/glass-sandbox-init.sh /usr/bin/python3 "/lull/tests/e2e/$test" "$@"
