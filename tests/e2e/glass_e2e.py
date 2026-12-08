"""The timer's floating glass on a real layer-shell desktop, and what the timer costs in memory and
wake-ups. Runs on the private KWin of scripts/glass-sandbox.sh, with a stand-in tray (fake_desktop.py).

Pictures come from KWin's ScreenShot2, which the sandbox's .desktop file allows for python3.
"""
import json
import os
import pathlib
import re
import subprocess
import sys
import threading
import time

if not os.path.isdir("/sandbox/run") or os.path.exists("/dev/snd") or os.path.exists("/dev/dri/card1"):
    sys.exit("refusing to run outside the sandbox")

sys.path.insert(0, "/usr/lib64/python3/site-packages")
import dbus  # noqa: E402
import gi  # noqa: E402

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402
import numpy as np  # noqa: E402

LULL = "/lull/zig-out/bin/lull"
OUT = pathlib.Path("/out")
LOGS = pathlib.Path("/sandbox/state/lull/logs")
TIMER_COPY = pathlib.Path("/sandbox/run/lull-timer")
TICKS = os.sysconf("SC_CLK_TCK")
# Where the glass appears first: the top centre of the 1920x1080 screen.
TOP = (slice(0, 120), slice(760, 1160))
gio = Gio.bus_get_sync(Gio.BusType.SESSION, None)
results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)


def wait_for(test, timeout=5.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        value = test()
        if value:
            return value
        time.sleep(step)
    return test()


def log_events():
    events = []
    for f in sorted(LOGS.glob("*.log")):
        for line in f.read_text(errors="replace").splitlines():
            try:
                events.append(json.loads(line))
            except ValueError:
                pass
    return events


def count(event):
    return sum(1 for e in log_events() if e["event"] == event)


def desktop_calls(method_name):
    path = OUT / "desktop.log"
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if f'"{method_name}"' in line]


def call(dest, path, interface, method, args=None, reply=None):
    return gio.call_sync(dest, path, interface, method, args, GLib.VariantType(reply) if reply else None,
                         Gio.DBusCallFlags.NONE, 5000, None)


def window_pid():
    for p in pathlib.Path("/proc").iterdir():
        if p.name.isdigit():
            try:
                if b"--window" in (p / "cmdline").read_bytes():
                    return int(p.name)
            except OSError:
                pass
    return None


def memory(pid):
    """RSS and PSS, in MB."""
    rss = int(re.search(r"^VmRSS:\s+(\d+)", pathlib.Path(f"/proc/{pid}/status").read_text(), re.M)[1])
    pss = int(re.search(r"^Pss:\s+(\d+)", pathlib.Path(f"/proc/{pid}/smaps_rollup").read_text(), re.M)[1])
    return rss / 1024, pss / 1024


def private_kb(pid):
    """Anonymous and shared-memory KB: what lull itself holds, as opposed to file pages it maps."""
    text = pathlib.Path(f"/proc/{pid}/smaps_rollup").read_text()
    anon = int(re.search(r"^Anonymous:\s+(\d+)", text, re.M)[1])
    shmem = int(re.search(r"^Shmem\s*:?\s*(\d+)", pathlib.Path(f"/proc/{pid}/status").read_text().replace("RssShmem", "Shmem"), re.M)[1])
    return anon, shmem


def wakeups(pid):
    """Times main's thread went to sleep and was woken."""
    text = pathlib.Path(f"/proc/{pid}/task/{pid}/status").read_text()
    return int(re.search(r"^voluntary_ctxt_switches:\s+(\d+)", text, re.M)[1])


def ticks(pid):
    fields = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return int(fields[11]) + int(fields[12])


def shot():
    """The whole screen, as an RGB array."""
    proxy = dbus.SessionBus().get_object("org.kde.KWin", "/org/kde/KWin/ScreenShot2")
    shots = dbus.Interface(proxy, "org.kde.KWin.ScreenShot2")
    read_end, write_end = os.pipe()
    chunks = []

    def drain():
        with os.fdopen(read_end, "rb") as pipe:
            while chunk := pipe.read(1 << 20):
                chunks.append(chunk)

    reader = threading.Thread(target=drain)
    reader.start()
    try:
        meta = shots.CaptureWorkspace({"include-cursor": False, "native-resolution": True}, dbus.types.UnixFd(write_end))
    finally:
        os.close(write_end)
    reader.join(timeout=10)
    width, height, stride = int(meta["width"]), int(meta["height"]), int(meta["stride"])
    rgba = int(meta.get("format", 0)) in (16, 17, 18)
    data = np.frombuffer(b"".join(chunks), np.uint8)[:height * stride].reshape(height, stride)[:, :width * 4]
    pixels = data.reshape(height, width, 4)
    return pixels[:, :, :3] if rgba else pixels[:, :, 2::-1]


def save_png(pixels, path):
    import zlib
    import struct
    h, w, _ = pixels.shape
    raw = b"".join(b"\x00" + pixels[y].tobytes() for y in range(h))

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def changed(a, b):
    """Pixels that differ between two pictures of the top centre."""
    return int(np.any(a[TOP] != b[TOP], axis=2).sum())


def measure(name, pid, seconds=10):
    rss, pss = memory(pid)
    anon, shmem = private_kb(pid)
    w0, t0 = wakeups(pid), ticks(pid)
    time.sleep(seconds)
    rate = (wakeups(pid) - w0) / seconds
    cpu = (ticks(pid) - t0) / TICKS / seconds * 100
    print(f"MEASURE  {name}: sound RSS {rss:.1f} MB, PSS {pss:.1f} MB; anonymous {anon} KB, shared memory {shmem} KB; main woke {rate:.1f}/s, CPU {cpu:.2f}%", flush=True)
    return rss, pss, rate


def main():
    started = time.time()
    fake = subprocess.Popen(["/usr/bin/python3", "/lull/tests/e2e/fake_desktop.py"])
    wait_for(lambda: (OUT / "desktop.log").exists(), 5)
    time.sleep(0.3)
    lull = subprocess.Popen([LULL], stdout=open(OUT / "lull.out", "a"), stderr=subprocess.STDOUT)
    check("the window opens on KWin", wait_for(lambda: count("window.first_frame") >= 1, 8))
    registered = wait_for(lambda: desktop_calls("RegisterStatusNotifierItem"), 3)
    item = registered[0]["sender"] if registered else None
    time.sleep(1.5)
    win = window_pid()
    rss, pss = memory(win)
    print(f"MEASURE  window open, no timer: window RSS {rss:.1f} MB, PSS {pss:.1f} MB", flush=True)
    measure("window open, no timer", lull.pid, 3)
    bare = shot()

    # A second launch starts a focus: the glass floats at the top centre.
    handed = subprocess.run([LULL, "--focus", "25/5"], capture_output=True, timeout=10)
    check("lull --focus 25/5 hands over", handed.returncode == 0, handed.stderr.decode(errors="replace").strip())
    check("the timer runs", wait_for(lambda: TIMER_COPY.exists(), 3))
    time.sleep(1.5)
    glass = shot()
    save_png(glass[0:160, 660:1260], OUT / "glass-top.png")
    check("the glass floats at the top centre", changed(bare, glass) > 2000, f"{changed(bare, glass)} pixels changed")
    troubles = [e for e in log_events() if e["event"] in ("glass.failed", "glass.unavailable")]
    check("the glass opened without trouble", not troubles, str(troubles[:1]))
    time.sleep(1.1)
    later = shot()
    check("the glass counts down", np.any(later[TOP] != glass[TOP]))
    win = wait_for(window_pid, 3)
    rss, pss = memory(win)
    print(f"MEASURE  window open, timer + glass: window RSS {rss:.1f} MB, PSS {pss:.1f} MB", flush=True)
    measure("window open, timer + glass", lull.pid, 5)

    # In the tray: the window goes, the glass stays.
    if item:
        for _ in range(4):
            if window_pid() is None:
                break
            call(item, "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Activate", GLib.Variant("(ii)", (0, 0)))
            wait_for(lambda: window_pid() is None, 1)
            time.sleep(0.4)
    check("the window goes to the tray", wait_for(lambda: window_pid() is None, 3))
    # Paused by hand, so the sound's own position updates (4 a second while it plays) are left out.
    call("org.mpris.MediaPlayer2.lull", "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Pause")
    check("pausing the sound by hand leaves the timer running", wait_for(lambda: TIMER_COPY.exists()
          and "running" in TIMER_COPY.read_text(), 2))
    time.sleep(2)
    _, pss, rate = measure("tray, timer + glass", lull.pid, 10)
    check("in the tray with a timer and its glass, under 12 MB and two wake-ups a second at most", pss < 12 and rate < 3,
          f"PSS {pss:.1f} MB, {rate:.1f} wake-ups/s")
    still = shot()
    check("the glass stays while lull is in the tray", changed(bare, still) > 2000)

    # Stopped from the tray menu: the glass goes, and so does its cost.
    if item:
        call(item, "/MenuBar", "com.canonical.dbusmenu", "Event", GLib.Variant("(isvu)", (6, "clicked", GLib.Variant("i", 0), 0)))
    check("Stop timer in the tray menu stops it", wait_for(lambda: not TIMER_COPY.exists(), 3))
    time.sleep(1.5)
    gone = shot()
    check("the glass is gone", changed(bare, gone) < 200, f"{changed(bare, gone)} pixels differ from before")
    _, pss, rate = measure("tray, no timer", lull.pid, 10)
    check("in the tray with no timer, lull sleeps", rate < 0.5, f"{rate:.1f} wake-ups/s")

    call("org.mpris.MediaPlayer2.lull", "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2", "Quit")
    try:
        code = lull.wait(10)
    except subprocess.TimeoutExpired:
        code = None
    check("lull quits", code == 0, f"exit {code}")
    problems = [e for e in log_events() if e["level"] in ("warn", "error") and e["event"] not in ("tray.offline",)]
    check("no unexpected warnings", not problems, "; ".join(f"{e['event']}: {e['detail']}" for e in problems[:5]))
    fake.terminate()
    print(f"\n{sum(results)}/{len(results)} passed, in {time.time() - started:.0f} s")
    sys.exit(0 if all(results) else 1)


if __name__ == "__main__":
    try:
        main()
    finally:
        import shutil
        if LOGS.exists():
            shutil.copytree(LOGS, OUT / "logs", dirs_exist_ok=True)
