#!/bin/sh
# Runs inside glass-sandbox.sh only: starts the private bus, sound server and KWin, then the command.
set -eu
grep -q "^Max core file size *1 *1 " /proc/self/limits || { echo "refusing: crash dumps would reach the desktop" >&2; exit 1; }
[ ! -e /dev/dri/card1 ] && [ ! -e /dev/snd ] || { echo "refusing: a real display or sound device is visible" >&2; exit 1; }
[ "$XDG_RUNTIME_DIR" = /sandbox/run ] || { echo "refusing: not in the sandbox" >&2; exit 1; }
cat > /tmp/bus.conf <<'CONF'
<busconfig>
  <type>session</type>
  <listen>unix:path=/sandbox/run/bus</listen>
  <policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/><allow user="*"/></policy>
</busconfig>
CONF
dbus-daemon --config-file=/tmp/bus.conf --fork > /out/dbus.log 2>&1
export DBUS_SESSION_BUS_ADDRESS=unix:path=/sandbox/run/bus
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
# KWin lets only programs a .desktop file vouches for take screenshots.
apps=$HOME/.local/share/applications
mkdir -p "$apps"
cat > "$apps/lull-shot.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=lull test screenshots
Exec=/usr/bin/python3
NoDisplay=true
X-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2
DESKTOP
kwin_wayland --virtual --width 1920 --height 1080 --socket lull-kwin --no-lockscreen --no-global-shortcuts > /out/kwin.log 2>&1 &
tries=0
until [ -S "$XDG_RUNTIME_DIR/lull-kwin" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || { echo "the private compositor did not start" >&2; cat /out/kwin.log >&2; exit 1; }
  sleep 0.2
done
sleep 1
export WAYLAND_DISPLAY=lull-kwin
exec "$@"
