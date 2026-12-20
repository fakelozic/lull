#!/bin/sh
# Runs a command on private, invisible servers for window tests: a PipeWire with two virtual sinks,
# a session bus, and a headless Mutter (1920x1080, or LULL_SCREEN) that really draws, so frame callbacks flow.
# Usage: [LULL_SCREEN=3840x2160] scripts/window-sandbox.sh OUT_DIR COMMAND [ARGS...]
# Inside: no GPU, no sound devices, no real runtime folder, no real session bus, no network.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=$(realpath "$1"); shift
# The host handles core dumps even for sandboxed processes, so a crash in here used to pop up
# KDE's crash reporter on the real desktop. A core limit of exactly 1 makes the kernel skip the
# dump handler, and KDE_DEBUG switches KCrash off.
exec prlimit --core=1:1 -- bwrap --die-with-parent --unshare-all --new-session \
  --ro-bind /usr /usr --ro-bind /etc /etc \
  --symlink usr/bin /bin --symlink usr/sbin /sbin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
  --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --tmpfs /var \
  --dir /sandbox --perms 0700 --dir /sandbox/run --dir /sandbox/home --dir /sandbox/state \
  --ro-bind "$HOME/Music/lull" /sandbox/home/Music/lull --ro-bind "$root" /lull --bind "$out" /out \
  --clearenv --setenv KDE_DEBUG 1 --setenv PATH /usr/bin --setenv LANG C.UTF-8 --setenv HOME /sandbox/home \
  --setenv LULL_SCREEN "${LULL_SCREEN:-1920x1080}" \
  --setenv XDG_RUNTIME_DIR /sandbox/run --setenv XDG_STATE_HOME /sandbox/state --chdir /sandbox \
  /bin/sh /lull/scripts/window-sandbox-init.sh "$@"
