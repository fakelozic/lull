"""End-to-end checks of both lull processes, on the private servers of scripts/window-sandbox.sh:
a headless Mutter (it really draws, so frame callbacks flow), a PipeWire with a virtual sink, and a
session bus with a stand-in tray and notification server (fake_desktop.py).

Pointer and keys go through Mutter's remote desktop and pictures come from its screen cast, so the
window is used the way a person uses it. Run it with scripts/window-e2e.sh.
"""
import json
import os
import pathlib
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402  (refuses to run outside the sandbox)
from desk import GLib, Gio, bus, np  # noqa: E402

LULL = "/lull/zig-out/bin/lull"
OUT = pathlib.Path("/out")
STATE = pathlib.Path("/sandbox/state/lull/state")
LOGS = pathlib.Path("/sandbox/state/lull/logs")
RATE = 48000
TICKS = os.sysconf("SC_CLK_TCK")
NAME = "org.mpris.MediaPlayer2.lull"
OBJECT = "/org/mpris/MediaPlayer2"
PLAYER = "org.mpris.MediaPlayer2.Player"
RAIN = "/sandbox/home/Music/lull/Rain on Window with Thunder (8h).opus"
TIMER_COPY = pathlib.Path("/sandbox/run/lull-timer")
SLOTS = pathlib.Path("/sandbox/state/lull/slots")
FOCUS_ORANGE = (255, 128, 69)
PANEL_GROUND = (0x1a, 0x1c, 0x25)
# The window, in logical pixels.
W, H = 360, 470
results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)


def fresh(volume=45, position=2840 * RATE):
    STATE.parent.mkdir(parents=True, exist_ok=True)
    STATE.write_bytes(f"lull-state 1\nposition={position}\nvolume={volume}\ntrack={RAIN}".encode())


def saved(field="position"):
    return int(re.search(rf"{field}=(\d+)".encode(), STATE.read_bytes())[1])


def focused():
    """lull knows its window has focus."""
    states = [e["detail"] for e in log_events() if e["event"] == "window.focus"]
    return bool(states) and states[-1] == "focused=true"


def log_events():
    events = []
    for f in sorted(LOGS.glob("*.log")):
        for line in f.read_text(errors="replace").splitlines():
            try:
                events.append(json.loads(line))
            except ValueError:
                pass
    return events


def when(event):
    """An event's time, in seconds since 1970."""
    from datetime import datetime
    return datetime.fromisoformat(event["time"].replace("Z", "+00:00")).timestamp()


def count(event):
    return sum(1 for e in log_events() if e["event"] == event)


def wait_for(test, timeout=5.0, step=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        value = test()
        if value:
            return value
        time.sleep(step)
    return test()


def prop(name, interface=PLAYER, path=OBJECT, dest=NAME):
    reply = bus.call_sync(dest, path, "org.freedesktop.DBus.Properties", "Get", GLib.Variant("(ss)", (interface, name)),
                          GLib.VariantType("(v)"), Gio.DBusCallFlags.NONE, 3000, None)
    return reply.unpack()[0]


def method(name, args=None, interface=PLAYER, path=OBJECT, dest=NAME, reply=None):
    out = bus.call_sync(dest, path, interface, name, args, GLib.VariantType(reply) if reply else None,
                        Gio.DBusCallFlags.NONE, 3000, None)
    return out.unpack() if out is not None else None


def set_prop(name, value, interface=PLAYER):
    bus.call_sync(NAME, OBJECT, "org.freedesktop.DBus.Properties", "Set", GLib.Variant("(ssv)", (interface, name, value)),
                  None, Gio.DBusCallFlags.NONE, 3000, None)


def window_pid():
    for p in pathlib.Path("/proc").iterdir():
        if p.name.isdigit():
            try:
                if b"--window" in (p / "cmdline").read_bytes():
                    return int(p.name)
            except OSError:
                pass
    return None


def pss_mb(pid):
    text = pathlib.Path(f"/proc/{pid}/smaps_rollup").read_text()
    return int(re.search(r"^Pss:\s+(\d+)", text, re.M)[1]) / 1024


def ticks(pid):
    fields = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return int(fields[11]) + int(fields[12])


def desktop_calls(method_name):
    path = OUT / "desktop.log"
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if f'"{method_name}"' in line]


class Lull:
    def __init__(self, *args):
        self.proc = subprocess.Popen([LULL, *args], stdout=open(OUT / "lull.out", "a"), stderr=subprocess.STDOUT)

    def wait(self, timeout=10):
        return self.proc.wait(timeout)


def tray_labels(item):
    revision, layout = method("GetLayout", GLib.Variant("(iias)", (0, -1, [])), "com.canonical.dbusmenu",
                              "/MenuBar", item, "(u(ia{sv}av))")
    return [child[1].get("label", "-") for child in layout[2]]


def popups(title):
    return [c for c in desktop_calls("Notify") if c["args"][3] == title]


def timer_copy(done_ms, paused=False):
    """A running timer as lull keeps it across a crash: 1 min focus, 1 min break, `done_ms` in."""
    now_ms = time.time_ns() // 1_000_000
    TIMER_COPY.write_text(f"1/1 {done_ms} {now_ms} {'paused' if paused else 'running'}\n")


def window_box(d):
    """Where the window is on screen, waiting for it to be drawn."""
    for _ in range(40):
        found = desk.find_window(d.shot())
        if found:
            return found
        time.sleep(0.1)
    raise RuntimeError("the window never appeared")


def main():
    fake = subprocess.Popen(["/usr/bin/python3", "/lull/tests/e2e/fake_desktop.py"])
    wait_for(lambda: (OUT / "desktop.log").exists(), 5)
    time.sleep(0.3)
    fresh()
    started = time.time()
    launched = time.time()
    lull = Lull()
    d = desk.Desk()
    ok = wait_for(lambda: count("window.first_frame") >= 1, 5)
    frame = [e for e in log_events() if e["event"] == "window.first_frame"]
    shown = when(frame[0]) - launched if frame else 0
    check("the window opens and draws", bool(ok) and shown < 0.2, f"{shown * 1000:.0f} ms from launch to the first frame")
    x0, y0 = window_box(d)
    shot = d.shot()
    desk.save_png(shot[y0:y0 + H, x0:x0 + W], OUT / "window-paused.png")

    def at(x, y):
        return x0 + x, y0 + y

    check("MPRIS says lull, lowercase, and paused", prop("Identity", "org.mpris.MediaPlayer2") == "lull"
          and prop("PlaybackStatus") == "Paused", prop("Identity", "org.mpris.MediaPlayer2"))
    registered = wait_for(lambda: desktop_calls("RegisterStatusNotifierItem"), 3)
    check("the tray icon registers", bool(registered), registered[0]["args"][0] if registered else "")

    # Pointer: play, then the ring moves.
    d.click(*at(52, 414))
    check("a click on play plays", wait_for(lambda: prop("PlaybackStatus") == "Playing", 3))
    time.sleep(1.0)
    frames = []
    for _ in range(3):
        frames.extend(f[y0 + 18:y0 + 318, x0 + 30:x0 + 330] for f in d.frames(20))
    distinct = sum(1 for a, b in zip(frames, frames[1:]) if not np.array_equal(a, b))
    check("the ring moves while playing", distinct > 10, f"{distinct} changes in {len(frames)} frames")
    desk.save_png(d.shot()[y0:y0 + H, x0:x0 + W], OUT / "window-playing.png")

    win = window_pid()
    sound = lull.proc.pid
    a, b = ticks(win), ticks(sound)
    time.sleep(10)
    window_cpu = (ticks(win) - a) / TICKS / 10 * 100
    sound_cpu = (ticks(sound) - b) / TICKS / 10 * 100
    check("CPU while playing with the ring", window_cpu < 15, f"window {window_cpu:.1f}% sound {sound_cpu:.1f}% of a core")
    total = pss_mb(win) + pss_mb(sound)
    check("memory under 50 MB", total < 50, f"window {pss_mb(win):.1f} MB + sound {pss_mb(sound):.1f} MB")

    # Keys.
    d.click(*at(120, 340))  # focus, on nothing (beside the title: the ring plays or pauses)
    d.key(57)  # Space
    check("Space pauses", wait_for(lambda: prop("PlaybackStatus") == "Paused", 3))
    # Once paused the ring settles and stops, and the window logs the rate frames reached the screen at.
    runs = wait_for(lambda: [e for e in log_events() if e["event"] == "window.ring_stopped"], 5)
    fps = float(runs[0]["detail"].split("fps=")[1]) if runs else 0
    check("the ring ran at 30 fps", fps >= 29.5, runs[0]["detail"] if runs else "no run logged")
    d.key(57)
    check("Space plays", wait_for(lambda: prop("PlaybackStatus") == "Playing", 3))
    d.key(57)
    wait_for(lambda: prop("PlaybackStatus") == "Paused", 3)
    d.key(103)  # Up
    check("Up is louder", wait_for(lambda: abs(prop("Volume") - 0.50) < 0.001, 3), f"{prop('Volume'):.2f}")
    d.key(108)  # Down
    check("Down is quieter", wait_for(lambda: abs(prop("Volume") - 0.45) < 0.001, 3), f"{prop('Volume'):.2f}")
    before = prop("Position")
    d.key(106)  # Right
    check("Right seeks 30 s on", wait_for(lambda: abs(prop("Position") - before - 30_000_000) < 1_500_000, 3))

    # Drags.
    d.drag(*at(110, 414), *at(199, 414))
    target = 14406
    check("dragging the seek bar seeks", wait_for(lambda: abs(prop("Position") / 1e6 - target) < 200, 3),
          f"{prop('Position') / 1e6:.0f} s")
    # Volume: pointing at the speaker opens the panel above it, and a drag in the panel sets it.
    d.move(*at(326, 414))
    time.sleep(0.3)
    panel = d.shot()[y0:y0 + H, x0:x0 + W]
    desk.save_png(panel, OUT / "window-volume.png")
    check("pointing at the speaker opens the volume panel", np.all(panel[360:378, 195:199] == PANEL_GROUND, axis=2).all())
    # A slanted way up to the slider's middle crosses the seek bar's end, and the panel stays open.
    for i in range(1, 9):
        d.move(*at(326 + (268 - 326) * i / 8, 414 + (369 - 414) * i / 8))
        time.sleep(0.03)
    time.sleep(0.3)
    check("a slanted way from the speaker to the slider keeps it open",
          np.all(d.shot()[y0 + 360:y0 + 378, x0 + 195:x0 + 199] == PANEL_GROUND, axis=2).all())
    d.drag(*at(240, 369), *at(268, 369))
    check("dragging volume sets it", wait_for(lambda: 0.47 <= prop("Volume") <= 0.53, 3), f"{prop('Volume'):.2f}")
    # The wheel over the speaker turns it 5% a notch, the panel showing.
    d.move(*at(120, 340))
    time.sleep(0.4)
    closed = d.shot()[y0:y0 + H, x0:x0 + W]
    check("the panel closes when the pointer leaves", not np.all(closed[360:378, 195:199] == PANEL_GROUND, axis=2).any())
    before = prop("Volume")
    d.move(*at(326, 414))
    time.sleep(0.1)
    d.wheel(-2)
    check("the wheel over the speaker is louder, 5% a notch", wait_for(lambda: abs(prop("Volume") - before - 0.10) < 0.001, 3),
          f"{before:.2f} to {prop('Volume'):.2f}")
    d.wheel(1)
    check("and quieter", wait_for(lambda: abs(prop("Volume") - before - 0.05) < 0.001, 3), f"{prop('Volume'):.2f}")
    # The slider reaches both ends.
    d.drag(*at(268, 369), *at(342, 369))
    check("dragged to the end it is all the way up", wait_for(lambda: prop("Volume") > 0.999, 3), f"{prop('Volume'):.2f}")
    time.sleep(0.3)
    desk.save_png(d.shot()[y0:y0 + H, x0:x0 + W], OUT / "window-volume-full.png")
    d.drag(*at(327, 369), *at(195, 369))
    check("and to the other end silent", wait_for(lambda: prop("Volume") < 0.001, 3), f"{prop('Volume'):.2f}")
    set_prop("Volume", GLib.Variant("d", 0.5))
    d.move(*at(120, 340))
    time.sleep(0.3)

    # No title bar: a pull on nothing, or on the ring, moves the window. Its corners are cut.
    corner = d.shot()[y0:y0 + 2, x0:x0 + 2]
    check("the corners are round", not np.all(corner == (16, 17, 22), axis=2).any())
    for what, (px, py), (dx, dy) in (("under the seek bar", (200, 456), (90, -60)), ("on the ring", (180, 168), (-90, 60))):
        before, playing = (x0, y0), prop("PlaybackStatus")
        d.drag(*at(px, py), x0 + px + dx, y0 + py + dy)
        time.sleep(0.5)
        x0, y0 = window_box(d)
        moved = x0 - before[0], y0 - before[1]
        check(f"a pull {what} moves the window", abs(moved[0] - dx) <= 12 and abs(moved[1] - dy) <= 12, f"by {moved}, pulled {dx, dy}")
        check("and plays or pauses nothing", prop("PlaybackStatus") == playing)

    # The Sounds list.
    d.click(*at(300, 327))
    time.sleep(0.6)
    sheet = d.shot()[y0:y0 + H, x0:x0 + W]
    desk.save_png(sheet, OUT / "window-sheet.png")
    # Below the ring, right of it: the list's panel when it is open, the bare ground when not.
    ground = (16, 17, 22)
    raised = not np.all(sheet[272:284, 334:344] == ground, axis=2).any()
    check("Sounds opens the list", raised)
    d.key(1)  # Escape
    time.sleep(0.4)
    closed = np.all(d.shot()[y0 + 272:y0 + 284, x0 + 334:x0 + 344] == ground, axis=2).all()
    check("Escape closes it", closed)

    # The desktop turns light while the window is open, and dark again.
    colours = pathlib.Path.home() / ".config/kdeglobals"
    dark = colours.read_text()
    for name, text, want in (("light", "[Colors:Window]\nBackgroundNormal=239,240,241\n", (0xF1, 0xF3, 0xF8)), ("dark", dark, ground)):
        written = colours.with_suffix(".new")
        written.write_text(text)
        written.rename(colours)
        time.sleep(0.6)
        now = d.shot()[y0:y0 + H, x0:x0 + W]
        desk.save_png(now, OUT / f"window-turned-{name}.png")
        check(f"the window follows the desktop to {name}", np.all(now[272:284, 334:344] == want, axis=2).all())

    # The Timer: the pill opens the drawer, a row's Play starts it, and the sound follows.
    d.click(*at(300, 33))
    time.sleep(0.4)
    drawer = d.shot()[y0:y0 + H, x0:x0 + W]
    desk.save_png(drawer, OUT / "window-timer.png")
    check("the Timer pill opens the drawer", not np.all(drawer[272:284, 334:344] == ground, axis=2).any())
    check("the slots start as tomat's or the defaults", not SLOTS.exists() or SLOTS.read_text().count("/") == 3)
    d.click(*at(308, 110))  # the first row's Play
    check("Play on a slot starts the timer and the sound", wait_for(lambda: TIMER_COPY.exists(), 3)
          and wait_for(lambda: prop("PlaybackStatus") == "Playing", 3), TIMER_COPY.read_text().strip() if TIMER_COPY.exists() else "")
    time.sleep(1.2)
    running = d.shot()[y0:y0 + H, x0:x0 + W]
    desk.save_png(running, OUT / "window-timer-running.png")
    pill = running[11:55, 244:348]
    check("the pill shows the running phase", np.all(np.abs(pill.astype(int) - FOCUS_ORANGE) < 8, axis=2).any())
    item = registered[0]["sender"] if registered else None
    if item:
        labels = tray_labels(item)
        check("the tray menu gains the timer's items", labels == ["Pause", "Pause timer", "Stop timer", "Open lull", "-", "Quit"],
              str(labels))
        tip = prop("ToolTip", "org.kde.StatusNotifierItem", "/StatusNotifierItem", item)
        check("the tray tooltip says a focus runs", "Focus timer" in tip[3], tip[3])
    d.click(*at(100, 210))  # Pause
    check("pausing the focus pauses the sound", wait_for(lambda: prop("PlaybackStatus") == "Paused", 3)
          and wait_for(lambda: "paused" in TIMER_COPY.read_text(), 3))
    d.click(*at(250, 210))  # Stop
    check("Stop ends the timer and erases its copy", wait_for(lambda: not TIMER_COPY.exists(), 3))
    check("Stop leaves the sound as it was", prop("PlaybackStatus") == "Paused")
    if item:
        check("the tray menu drops the timer's items", wait_for(lambda: tray_labels(item) == ["Play", "Open lull", "-", "Quit"], 3))
    check("the glass is tried, and a desktop without layer-shell is only noted", count("glass.unavailable") >= 1)
    d.click(*at(300, 33))  # the drawer closes
    time.sleep(0.3)

    # The bus drives what the window shows.
    set_prop("Volume", GLib.Variant("d", 0.3))
    check("MPRIS volume reaches lull", wait_for(lambda: abs(prop("Volume") - 0.3) < 0.001, 3))
    method("PlayPause")
    check("MPRIS PlayPause plays", wait_for(lambda: prop("PlaybackStatus") == "Playing", 3))
    method("Pause")
    wait_for(lambda: prop("PlaybackStatus") == "Paused", 3)

    # The tray.
    item = registered[0]["sender"] if registered else None
    if item:
        tip = prop("ToolTip", "org.kde.StatusNotifierItem", "/StatusNotifierItem", item)
        icons = prop("IconPixmap", "org.kde.StatusNotifierItem", "/StatusNotifierItem", item)
        check("the tray has its icon at every size and a tooltip", len(icons) == 8 and tip[2] == "Rain on Window",
              f"{[i[0] for i in icons]} {tip[2]!r} {tip[3]!r}")
        revision, layout = method("GetLayout", GLib.Variant("(iias)", (0, -1, [])), "com.canonical.dbusmenu",
                                  "/MenuBar", item, "(u(ia{sv}av))")
        labels = [child[1].get("label", "-") for child in layout[2]]
        check("the tray menu", labels == ["Play", "Open lull", "-", "Quit"], str(labels))
        d.click(*at(120, 340))  # on nothing
        wait_for(focused, 5)
        method("ProvideXdgActivationToken", GLib.Variant("(s)", ("test-token",)), "org.kde.StatusNotifierItem",
               "/StatusNotifierItem", item)
        method("Activate", GLib.Variant("(ii)", (0, 0)), "org.kde.StatusNotifierItem", "/StatusNotifierItem", item)
        check("a tray click on a focused window puts it away", wait_for(lambda: window_pid() is None, 3))
        time.sleep(1)
        check("memory in the tray only", pss_mb(lull.proc.pid) < 15, f"{pss_mb(lull.proc.pid):.1f} MB")
        notices = wait_for(lambda: desktop_calls("Notify"), 3)
        check("the one-time notice says lull", bool(notices) and notices[0]["args"][3].startswith("lull is"),
              notices[0]["args"][3] if notices else "")
        time.sleep(0.4)
        method("Activate", GLib.Variant("(ii)", (0, 0)), "org.kde.StatusNotifierItem", "/StatusNotifierItem", item)
        check("a tray click brings it back", wait_for(lambda: window_pid() is not None and count("window.opened") >= 2, 5))
        method("Scroll", GLib.Variant("(is)", (240, "vertical")), "org.kde.StatusNotifierItem", "/StatusNotifierItem", item)
        check("scrolling on the tray icon is louder", wait_for(lambda: abs(prop("Volume") - 0.40) < 0.001, 3),
              f"{prop('Volume'):.2f}")

        # Escape with nothing open puts the window away too, and lull goes on in the tray.
        x0, y0 = window_box(d)
        d.click(*at(120, 340))  # on nothing
        wait_for(focused, 5)
        d.key(1)
        check("Escape puts the window away", wait_for(lambda: window_pid() is None, 3) and lull.proc.poll() is None)
        windows = count("window.opened")
        method("Activate", GLib.Variant("(ii)", (0, 0)), "org.kde.StatusNotifierItem", "/StatusNotifierItem", item)
        check("and a tray click brings it back once more", wait_for(lambda: count("window.opened") > windows, 5))

    # A second launch hands over and leaves.
    t = time.time()
    second = subprocess.run([LULL, "--play"], capture_output=True, timeout=10)
    took = time.time() - t
    check("a second lull hands over and exits", second.returncode == 0 and took < 2, f"{took * 1000:.0f} ms")
    check("the first one plays", wait_for(lambda: prop("PlaybackStatus") == "Playing", 3))

    # A crashed window comes back.
    victim = wait_for(window_pid, 3)
    os.kill(victim, 9)
    check("a crashed window restarts", wait_for(lambda: (window_pid() or victim) != victim and count("window.restarted") >= 1, 5))

    # A second launch with --timer opens the window at the drawer.
    wait_for(lambda: count("window.opened") >= 3, 5)
    time.sleep(0.5)
    windows = count("window.opened")
    second = subprocess.run([LULL, "--timer"], capture_output=True, timeout=10)
    opened = wait_for(lambda: count("window.opened") > windows, 5)
    time.sleep(0.6)
    x0, y0 = window_box(d)
    drawer = d.shot()[y0:y0 + H, x0:x0 + W]
    desk.save_png(drawer, OUT / "window-timer-launch.png")
    check("lull --timer, launched again, opens the drawer", second.returncode == 0 and bool(opened)
          and not np.all(drawer[272:284, 334:344] == ground, axis=2).any(),
          f"exit {second.returncode} opened={bool(opened)} {second.stderr.decode(errors='replace').strip()}")
    d.key(1)  # Escape closes it
    time.sleep(0.3)

    # Ctrl+Q quits, saving the place.
    window_box(d)
    d.click(*at(120, 340))  # on nothing
    d.key(29, True)
    d.key(16)
    d.key(29, False)
    try:
        code = lull.wait(10)
    except subprocess.TimeoutExpired:
        code = None
    check("Ctrl+Q fades out and quits", code == 0, f"exit {code}")
    check("the place was saved", saved() > 14000 * RATE, f"{saved() / RATE:.0f} s")
    check("no window is left behind", window_pid() is None)

    # A focus that ends: the sound pauses, a chime, and a popup that is gone in 2 s.
    fresh()
    timer_copy(58_000)
    lull = Lull("--play")
    done = wait_for(lambda: popups("Focus done"), 8)
    check("a focus ending says so in a short popup", bool(done) and done[0]["args"][0] == "lull" and done[0]["args"][4] == "1 min break"
          and done[0]["args"][6].get("transient") == "True" and done[0]["args"][7] == 2000, str(done[0]["args"] if done else ""))
    check("the break pauses the linked sound", wait_for(lambda: prop("PlaybackStatus") == "Paused", 3))
    check("the timer's copy follows it into the break", TIMER_COPY.exists() and TIMER_COPY.read_text().startswith("1/1 6"),
          TIMER_COPY.read_text().strip() if TIMER_COPY.exists() else "")
    method("Quit", None, "org.mpris.MediaPlayer2")
    try:
        code = lull.wait(10)
    except subprocess.TimeoutExpired:
        code = None
    check("a running timer is kept at quit", code == 0 and TIMER_COPY.exists())
    timer_copy(118_000)
    lull = Lull()
    over = wait_for(lambda: popups("Break over"), 8)
    check("the break's end says the timer stopped", bool(over) and over[0]["args"][4] == "lull timer stopped")
    check("and its copy is gone", wait_for(lambda: not TIMER_COPY.exists(), 3))
    method("Quit", None, "org.mpris.MediaPlayer2")
    try:
        lull.wait(10)
    except subprocess.TimeoutExpired:
        pass

    # Without a tray, closing quits; and Quit from the bus.
    fresh()
    frames = count("window.first_frame")
    lull = Lull()
    wait_for(lambda: count("window.first_frame") > frames, 5)
    time.sleep(0.5)
    method("Quit", None, "org.mpris.MediaPlayer2")
    try:
        code = lull.wait(10)
    except subprocess.TimeoutExpired:
        code = None
    check("MPRIS Quit quits", code == 0, f"exit {code}")

    problems = [e for e in log_events() if e["level"] in ("warn", "error") and e["event"] not in
                ("window.crashed", "window.ended", "window.restarted", "tray.offline")]
    check("no unexpected warnings", not problems, "; ".join(f"{e['event']}: {e['detail']}" for e in problems[:5]))
    fake.terminate()
    print(f"\n{sum(results)}/{len(results)} passed, in {time.time() - started:.0f} s")
    sys.exit(0 if all(results) else 1)


if __name__ == "__main__":
    try:
        main()
    finally:
        import shutil
        shutil.copytree(LOGS, OUT / "logs", dirs_exist_ok=True)
