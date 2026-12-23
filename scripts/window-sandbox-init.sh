#!/bin/sh
# Runs inside window-sandbox.sh only: starts the private sound server, bus and compositor, then the command.
set -eu
grep -q "^Max core file size *1 *1 " /proc/self/limits || { echo "refusing: crash dumps would reach the desktop" >&2; exit 1; }
[ ! -e /dev/dri ] && [ ! -e /dev/snd ] || { echo "refusing: real devices are visible" >&2; exit 1; }
[ "$XDG_RUNTIME_DIR" = /sandbox/run ] || { echo "refusing: not in the sandbox" >&2; exit 1; }
# No service folders, so this bus can't start portals or anything else.
cat > /tmp/bus.conf <<'CONF'
<busconfig>
  <type>session</type>
  <listen>unix:path=/sandbox/run/bus</listen>
  <policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/><allow user="*"/></policy>
</busconfig>
CONF
dbus-daemon --config-file=/tmp/bus.conf --fork > /out/dbus.log 2>&1
export DBUS_SESSION_BUS_ADDRESS=unix:path=/sandbox/run/bus
# A dark desktop.
mkdir -p "$HOME/.config"
printf '[Colors:Window]\nBackgroundNormal=32,35,38\n' > "$HOME/.config/kdeglobals"
conf=$HOME/.config/pipewire/pipewire.conf.d
mkdir -p "$conf"
cat > "$conf/sinks.conf" <<'CONF'
context.objects = [
  { factory = adapter args = { factory.name = support.null-audio-sink node.name = test_a media.class = Audio/Sink audio.position = [ FL FR ] priority.session = 2000 object.linger = true monitor.channel-volumes = false } }
]
CONF
pipewire > /out/pipewire.log 2>&1 &
sleep 1
wireplumber -p policy > /out/wireplumber.log 2>&1 &
sleep 1
pipewire-pulse > /out/pipewire-pulse.log 2>&1 &
mutter --headless --wayland --no-x11 --wayland-display lull-mutter --virtual-monitor "$LULL_SCREEN" > /out/mutter.log 2>&1 &
tries=0
until [ -S "$XDG_RUNTIME_DIR/lull-mutter" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || { echo "the private compositor did not start" >&2; cat /out/mutter.log >&2; exit 1; }
  sleep 0.2
done
sleep 1
export WAYLAND_DISPLAY=lull-mutter
exec "$@"
