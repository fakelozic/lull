"""A private headless Mutter, driven like a person would: screenshots through its screen cast and
pointer and keys through its remote desktop. Only for use inside scripts/window-sandbox.sh."""
import os
import subprocess
import sys
import time

if not os.path.isdir("/sandbox/run") or os.path.exists("/dev/snd") or os.path.exists("/dev/dri"):
    sys.exit("refusing to run outside the sandbox")

sys.path.insert(0, "/usr/lib64/python3/site-packages")
import gi  # noqa: E402

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402
import numpy as np  # noqa: E402

bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
SCREEN_W, SCREEN_H = (int(n) for n in os.environ.get("LULL_SCREEN", "1920x1080").split("x"))


def call(name, path, interface, method, args=None, reply=None):
    return bus.call_sync(name, path, interface, method, args, GLib.VariantType(reply) if reply else None,
                         Gio.DBusCallFlags.NONE, 5000, None)


def connector():
    state = call("org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                 "org.gnome.Mutter.DisplayConfig", "GetCurrentState", None, "(ua((ssss)a(siiddada{sv})a{sv})a(iiduba(ssss)a{sv})a{sv})")
    return state.unpack()[1][0][0][0]


class Desk:
    """One remote-desktop session with a screen cast of the whole monitor."""

    def __init__(self):
        rd = call("org.gnome.Mutter.RemoteDesktop", "/org/gnome/Mutter/RemoteDesktop",
                  "org.gnome.Mutter.RemoteDesktop", "CreateSession", None, "(o)").unpack()[0]
        self.rd = rd
        session_id = bus.call_sync("org.gnome.Mutter.RemoteDesktop", rd, "org.freedesktop.DBus.Properties", "Get",
                                   GLib.Variant("(ss)", ("org.gnome.Mutter.RemoteDesktop.Session", "SessionId")),
                                   GLib.VariantType("(v)"), Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]
        sc = call("org.gnome.Mutter.ScreenCast", "/org/gnome/Mutter/ScreenCast", "org.gnome.Mutter.ScreenCast",
                  "CreateSession", GLib.Variant("(a{sv})", ({"remote-desktop-session-id": GLib.Variant("s", session_id)},)),
                  "(o)").unpack()[0]
        self.sc = sc
        self.stream = call("org.gnome.Mutter.ScreenCast", sc, "org.gnome.Mutter.ScreenCast.Session", "RecordMonitor",
                           GLib.Variant("(sa{sv})", (connector(), {"cursor-mode": GLib.Variant("u", 0)})), "(o)").unpack()[0]
        self.node = None

        def added(_c, _s, _p, _i, _sig, params):
            self.node = params.unpack()[0]

        bus.signal_subscribe("org.gnome.Mutter.ScreenCast", "org.gnome.Mutter.ScreenCast.Stream", "PipeWireStreamAdded",
                             self.stream, None, Gio.DBusSignalFlags.NONE, added)
        call("org.gnome.Mutter.RemoteDesktop", rd, "org.gnome.Mutter.RemoteDesktop.Session", "Start")
        ctx = GLib.MainContext.default()
        deadline = time.time() + 5
        while self.node is None and time.time() < deadline:
            ctx.iteration(False)
            time.sleep(0.01)
        if self.node is None:
            raise RuntimeError("no screen cast stream")
        # Mutter drops the first event of each virtual device while it creates it, so spend one of
        # each here: a move to the corner, where nothing is, and a lone Shift.
        for _ in range(2):
            self.move(0, 0)
            time.sleep(0.05)
        self.key(42)
        time.sleep(0.1)

    def _rd(self, method, fmt, *args):
        call("org.gnome.Mutter.RemoteDesktop", self.rd, "org.gnome.Mutter.RemoteDesktop.Session", method,
             GLib.Variant(fmt, args))

    def move(self, x, y):
        self._rd("NotifyPointerMotionAbsolute", "(sdd)", self.stream, float(x), float(y))

    def button(self, pressed, button=0x110):
        self._rd("NotifyPointerButton", "(ib)", button, pressed)

    def click(self, x, y):
        self.move(x, y)
        time.sleep(0.05)
        self.button(True)
        time.sleep(0.05)
        self.button(False)
        time.sleep(0.1)

    def drag(self, x0, y0, x1, y1, steps=8):
        self.move(x0, y0)
        time.sleep(0.05)
        self.button(True)
        for i in range(1, steps + 1):
            self.move(x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps)
            time.sleep(0.03)
        self.button(False)
        time.sleep(0.1)

    def key(self, code, pressed=None):
        """A Linux key code. Pressed and released unless `pressed` says which."""
        if pressed is None:
            self.key(code, True)
            time.sleep(0.03)
            self.key(code, False)
            time.sleep(0.05)
            return
        self._rd("NotifyKeyboardKeycode", "(ub)", code, pressed)

    def wheel(self, steps):
        self._rd("NotifyPointerAxisDiscrete", "(ui)", 0, steps)

    def frames(self, count=1):
        """The next `count` frames of the screen, as RGB arrays."""
        size = SCREEN_W * SCREEN_H * 4
        done = subprocess.run(
            ["gst-launch-1.0", "-q", "pipewiresrc", f"path={self.node}", "always-copy=true", "keepalive-time=100", f"num-buffers={count + 2}",
             "!", "videoconvert", "!", "video/x-raw,format=BGRx", "!", "fdsink", "fd=1"],
            capture_output=True, timeout=20)
        data = done.stdout
        n = len(data) // size
        if n == 0:
            raise RuntimeError("no frame: " + done.stderr.decode(errors="replace")[-400:])
        shots = []
        for i in range(max(0, n - count), n):
            bgrx = np.frombuffer(data[i * size:(i + 1) * size], np.uint8).reshape(SCREEN_H, SCREEN_W, 4)
            shots.append(bgrx[:, :, 2::-1].copy())
        return shots

    def shot(self):
        return self.frames(1)[-1]


def find_window(rgb, ground=(9, 13, 10), width=360, height=540):
    """The top-left corner of lull's window: the first 360x540 box whose corners are its ground."""
    mask = np.all(rgb == ground, axis=2)
    ys, xs = np.nonzero(mask)
    if len(xs) == 0:
        return None
    x0, y0 = xs.min(), ys.min()
    return int(x0), int(y0)


def save_png(rgb, path):
    from PIL import Image
    Image.fromarray(rgb).save(path)
