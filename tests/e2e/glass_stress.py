"""Stress test of the focus timer and its floating glass, on the private KWin of scripts/glass-sandbox.sh.
The rule is the same as for the rest of lull: always under 50 MB, no matter what. Every lull process is
sampled every 100 ms, and the run fails if their total PSS ever reaches 50 MB.
    scripts/glass-sandbox.sh .zig-cache/glass-stress glass_stress.py [SOAK_SECONDS] [test,names]
"""
import os
import pathlib
import random
import re
import signal
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(__file__))
import glass_e2e as g  # noqa: E402  (refuses to run outside the sandbox)
from glass_e2e import GLib  # noqa: E402

LIMIT_MB = 50
LULL = g.LULL
OUT = g.OUT
COPY = g.TIMER_COPY
STATE = pathlib.Path("/sandbox/state/lull")
CONFIG = pathlib.Path("/sandbox/home/.config")
SOAK = int(sys.argv[1]) if len(sys.argv) > 1 else 120
ONLY = sys.argv[2].split(",") if len(sys.argv) > 2 else None
PLAYER = ("org.mpris.MediaPlayer2.lull", "/org/mpris/MediaPlayer2")
random.seed(7)
results = []
lull = None
bare = None


def report(name, ok, detail=""):
    results.append((name, ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name:<34} {detail}", flush=True)


def lull_pids():
    found = []
    for p in pathlib.Path("/proc").iterdir():
        if p.name.isdigit():
            try:
                if (p / "comm").read_text().strip() == "lull":
                    found.append(int(p.name))
            except OSError:
                pass
    return found


def pss(pid):
    try:
        return int(re.search(r"^Pss:\s+(\d+)", pathlib.Path(f"/proc/{pid}/smaps_rollup").read_text(), re.M)[1]) / 1024
    except (OSError, TypeError):
        return 0.0


def anon_kb(pid):
    try:
        return g.private_kb(pid)[0]
    except (OSError, TypeError):
        return 0


def fds(pid):
    try:
        return len(os.listdir(f"/proc/{pid}/fd"))
    except OSError:
        return -1


class Sampler:
    """The total PSS of every lull process, every 100 ms, for the whole run."""

    def __init__(self):
        self.peak = 0.0
        self.where = ""
        self.stage = "start"
        self.done = False
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while not self.done:
            total = sum(pss(pid) for pid in lull_pids())
            if total > self.peak:
                self.peak, self.where = total, self.stage
            time.sleep(0.1)


sampler = Sampler()


def tray_item():
    """The tray item of the lull running now: each lull registers anew."""
    calls = g.desktop_calls("RegisterStatusNotifierItem")
    return calls[-1]["sender"] if calls else None


def menu(item_id):
    g.call(tray_item(), "/MenuBar", "com.canonical.dbusmenu", "Event",
           GLib.Variant("(isvu)", (item_id, "clicked", GLib.Variant("i", 0), 0)))


def menu_ids():
    """The tray menu's items as the tray shows them now."""
    try:
        layout = g.call(tray_item(), "/MenuBar", "com.canonical.dbusmenu", "GetLayout",
                        GLib.Variant("(iias)", (0, -1, [])), "(u(ia{sv}av))").unpack()
    except GLib.Error:
        return {}
    return {child[0]: child[1].get("label", "") for child in layout[1][2]}


def tray_shows(running, paused=None):
    """Waits until the tray menu shows the timer as said: what a person clicks is what they see."""
    def ok():
        ids = menu_ids()
        if not running:
            return 6 not in ids
        if 6 not in ids:
            return False
        return paused is None or (ids.get(5) == "Resume timer") == paused
    return g.wait_for(ok, 3, 0.01)


def activate():
    g.call(tray_item(), "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Activate", GLib.Variant("(ii)", (0, 0)))


def show_timer(slot, open_drawer=False):
    g.call(*PLAYER, "local.lull.Control1", "ShowTimer", GLib.Variant("(sbxsbs)", ("", False, -1, "", open_drawer, slot)))


def playback():
    try:
        return g.call(*PLAYER, "org.freedesktop.DBus.Properties", "Get",
                      GLib.Variant("(ss)", ("org.mpris.MediaPlayer2.Player", "PlaybackStatus")), "(v)").unpack()[0]
    except GLib.Error:
        return None


def copy_text():
    try:
        return COPY.read_text()
    except OSError:
        return ""


def done_ms():
    """How far into the round the saved copy says it is."""
    words = copy_text().split()
    return int(words[1]) if len(words) == 4 and words[1].isdigit() else -1


def start(*args, wait_window=True):
    global lull
    before = g.count("window.first_frame")
    registered = len(g.desktop_calls("RegisterStatusNotifierItem"))
    lull = subprocess.Popen([LULL, *args], stdout=open(OUT / "lull.out", "a"), stderr=subprocess.STDOUT)
    ok = g.wait_for(lambda: len(g.desktop_calls("RegisterStatusNotifierItem")) > registered, 8)
    if wait_window:
        ok = g.wait_for(lambda: g.count("window.first_frame") > before, 8) and ok
    time.sleep(0.5)
    return bool(ok)


def quit_lull():
    global lull
    if lull is None:
        return None
    try:
        g.call(*PLAYER, "org.mpris.MediaPlayer2", "Quit")
    except GLib.Error:
        lull.send_signal(signal.SIGTERM)
    try:
        code = lull.wait(10)
    except subprocess.TimeoutExpired:
        lull.kill()
        code = "hung"
    lull = None
    # Its window goes with it.
    g.wait_for(lambda: not lull_pids(), 5)
    return code


def alive():
    return lull is not None and lull.poll() is None


def hide_window():
    for _ in range(5):
        if g.window_pid() is None:
            return True
        activate()
        g.wait_for(lambda: g.window_pid() is None, 1.5)
    return g.window_pid() is None


def glass_pixels():
    """Pixels the glass changes on the bare desktop, with lull's window hidden."""
    import numpy as np
    return int(np.any(g.shot() != bare, axis=2).sum())


def write_private(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_dir() and not path.is_symlink():
        path.rmdir()
    elif path.exists() or path.is_symlink():
        path.unlink()
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode())


def now_ms():
    return int(time.time() * 1000)


# ---- the attacks ----

def start_stop_churn():
    """100 timers started and stopped as fast as lull answers: each opens and closes the glass's own
    Wayland connection and buffers. Nothing may be left behind."""
    sampler.stage = "start-stop churn"
    host = lull.pid
    cycles, stuck = 0, 0
    for index in range(100):
        show_timer(f"{random.randint(1, 999)}/{random.randint(1, 999)}")
        if not (g.wait_for(lambda: COPY.exists(), 3, 0.01) and tray_shows(True)):
            stuck += 1
        # Some stop at once, before the glass has even drawn; some after.
        time.sleep(random.choice([0, 0, 0.05, 0.3]))
        menu(6)
        if not (g.wait_for(lambda: not COPY.exists(), 3, 0.01) and tray_shows(False)):
            stuck += 1
        cycles += 1
        if index == 9:
            time.sleep(1.5)
            anon0, fds0 = anon_kb(host), fds(host)
    time.sleep(2)
    anon1, fds1 = anon_kb(host), fds(host)
    failed = [e for e in g.log_events() if e["event"] == "glass.failed"]
    report("100 timer starts and stops", alive() and stuck == 0 and fds1 <= fds0 and anon1 - anon0 < 512 and not failed,
           f"stuck {stuck}, fds {fds0}->{fds1}, anonymous {anon0}->{anon1} KB, glass failures {len(failed)}")


def pause_spam():
    """400 pauses and resumes from the tray as fast as the bus takes them."""
    sampler.stage = "pause spam"
    show_timer("25/5")
    g.wait_for(lambda: COPY.exists(), 3)
    tray_shows(True, False)
    print(f"  before the spam: tray {menu_ids()}, copy {copy_text()!r}", flush=True)
    t0 = time.monotonic()
    errors = 0
    for _ in range(400):
        try:
            menu(5)
        except GLib.Error:
            errors += 1
    spent = time.monotonic() - t0
    time.sleep(1)
    print(f"  after the spam: tray {menu_ids()}, copy {copy_text()!r}", flush=True)
    # Still answering: two more presses, slowly, flip it each time.
    first = "paused" in copy_text()
    menu(5)
    flipped1 = g.wait_for(lambda: ("paused" in copy_text()) != first, 2)
    print(f"  one press later: tray {menu_ids()}, copy {copy_text()!r}", flush=True)
    menu(5)
    flipped2 = g.wait_for(lambda: ("paused" in copy_text()) == first, 2)
    report("400 pauses and resumes", alive() and flipped1 and flipped2,
           f"in {spent:.1f} s, {errors} refused, still answers: {bool(flipped1 and flipped2)}")
    if "paused" in copy_text():
        menu(5)
    menu(6)
    g.wait_for(lambda: not COPY.exists(), 3)


def theme_flips():
    """300 dark/light switches of the desktop while the glass is up, half of them the way KDE writes
    (a new file renamed over the old)."""
    sampler.stage = "theme flips"
    show_timer("25/5")
    g.wait_for(lambda: COPY.exists(), 3)
    hide_window()
    CONFIG.mkdir(parents=True, exist_ok=True)
    target = CONFIG / "kdeglobals"
    host = lull.pid
    w0 = g.wakeups(host)

    def write(light, atomic):
        text = f"[General]\nName=x\n\n[Colors:Window]\nBackgroundNormal={'#eff0f1' if light else '#202326'}\n"
        if atomic:
            tmp = CONFIG / "kdeglobals.new"
            tmp.write_text(text)
            tmp.rename(target)
        else:
            target.write_text(text)

    for index in range(300):
        write(index % 2 == 0, index % 2 == 1 and index % 4 == 1)
        time.sleep(random.choice([0, 0.005, 0.02]))
    time.sleep(1)
    write(True, True)
    time.sleep(1.5)
    light = g.shot()
    write(False, True)
    time.sleep(1.5)
    dark = g.shot()
    import numpy as np
    differ = int(np.any(light != dark, axis=2).sum())
    g.save_png(light[0:160, 660:1260], OUT / "stress-glass-light.png")
    g.save_png(dark[0:160, 660:1260], OUT / "stress-glass-dark.png")
    report("300 theme switches", alive() and differ > 500,
           f"light and dark glass differ by {differ} pixels; {g.wakeups(host) - w0} wake-ups for 300 writes")
    menu(6)
    g.wait_for(lambda: not COPY.exists(), 3)


def phase_changes():
    """Ends of focus and of break, three of each, by bringing back timers about to change. With the
    sound linked, the end of a focus must pause the sound."""
    sampler.stage = "phase changes"
    notes0 = len(g.desktop_calls("Notify"))
    breaks, overs, paused_ok = 0, 0, 0
    for _ in range(3):
        quit_lull()
        write_private(COPY, f"1/1 {60_000 - 2_500} {now_ms()} running")
        start("--play")
        playing = g.wait_for(lambda: playback() == "Playing", 4)
        if g.wait_for(lambda: done_ms() >= 60_000, 8):
            breaks += 1
        if playing and g.wait_for(lambda: playback() == "Paused", 3):
            paused_ok += 1
        quit_lull()
        write_private(COPY, f"1/1 {120_000 - 2_500} {now_ms()} running")
        start()
        if g.wait_for(lambda: not COPY.exists(), 8):
            overs += 1
        time.sleep(1.5)
    notes = len(g.desktop_calls("Notify")) - notes0
    report("3 focus ends and 3 break ends", alive() and breaks == 3 and overs == 3 and paused_ok == 3 and notes >= 6,
           f"breaks {breaks}/3, ends {overs}/3, sound paused at the break {paused_ok}/3, popups {notes}")


def compositor_crash():
    """KWin dies under a running timer and comes back. The sound plays on, lull lives, and the glass
    returns by itself."""
    sampler.stage = "compositor crash"
    show_timer("25/5")
    g.wait_for(lambda: COPY.exists(), 3)
    g.call(*PLAYER, "org.mpris.MediaPlayer2.Player", "Play")
    g.wait_for(lambda: playback() == "Playing", 3)
    hide_window()
    back0 = g.count("glass.back")
    subprocess.run(["pkill", "-KILL", "-x", "kwin_wayland"])
    time.sleep(4)
    survived = alive() and playback() == "Playing" and COPY.exists()
    env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"}
    subprocess.Popen(["kwin_wayland", "--virtual", "--width", "1920", "--height", "1080", "--socket", "lull-kwin",
                      "--no-lockscreen", "--no-global-shortcuts"], env=env, stdout=open(OUT / "kwin-2.log", "w"),
                     stderr=subprocess.STDOUT)
    g.wait_for(lambda: pathlib.Path("/sandbox/run/lull-kwin").exists(), 10)
    time.sleep(1)
    returned = g.wait_for(lambda: g.count("glass.back") > back0, 12)
    time.sleep(1.5)
    hide_window()
    seen = glass_pixels() if returned else 0
    report("the compositor dies and returns", survived and returned and seen > 2000,
           f"survived {survived}, glass back {bool(returned)}, {seen} glass pixels")
    menu(6)
    g.wait_for(lambda: not COPY.exists(), 3)


def corrupt_files():
    """Damaged or hostile saved files: lull starts every time, and a timer still works after."""
    sampler.stage = "corrupt files"
    cases = {
        "random bytes": (COPY, os.urandom(200)),
        "1 MB copy": (COPY, b"1/1 0 0 running " * 70_000),
        "huge numbers": (COPY, f"999/999 99999999999999999999999 {now_ms()} running"),
        "negative": (COPY, f"1/1 -5 {now_ms()} running"),
        "seen in the far future": (COPY, "30/5 1000 99999999999999 running"),
        "paused, odd state": (COPY, f"30/5 1000 {now_ms()} sleeping"),
        "no newline, NUL": (COPY, b"30/5\x00 1000 1 running"),
        "slots garbage": (STATE / "slots", os.urandom(300)),
        "slots huge": (STATE / "slots", b"999/999," * 100_000),
        "position garbage": (STATE / "glass-position", os.urandom(120)),
        "position off-screen": (STATE / "glass-position", "99999 -99999\n"),
    }
    bad = []
    for name, (path, data) in cases.items():
        quit_lull()
        write_private(path, data)
        if not start():
            bad.append(f"{name}: did not start")
            continue
        if any(e["event"] == "process.panic" for e in g.log_events()):
            bad.append(f"{name}: panic")
    # A directory and a FIFO where files should be: a FIFO would hang a blocking read.
    for name, path in (("copy is a directory", COPY), ("slots is a FIFO", STATE / "slots"), ("copy is a FIFO", COPY)):
        quit_lull()
        if path.exists() or path.is_symlink():
            path.unlink() if not path.is_dir() else path.rmdir()
        path.mkdir() if "directory" in name else os.mkfifo(path, 0o600)
        if not start():
            bad.append(f"{name}: did not start")
        quit_lull()
        # lull may have cleared it away itself.
        path.rmdir() if path.is_dir() else path.unlink(missing_ok=True)
    for path in (COPY, STATE / "slots", STATE / "glass-position"):
        if path.exists():
            path.unlink()
    start()
    show_timer("25/5")
    works = g.wait_for(lambda: COPY.exists(), 3)
    hide_window()
    time.sleep(1)
    seen = glass_pixels()
    report("damaged and hostile saved files", not bad and works and seen > 2000,
           "; ".join(bad) or f"all {len(cases) + 3} started, then a timer ran with its glass ({seen} pixels)")
    menu(6)
    g.wait_for(lambda: not COPY.exists(), 3)


def launch_storm():
    """30 second launches at once, each asking for its own focus."""
    sampler.stage = "launch storm"
    host = lull.pid
    slots = [f"{random.randint(1, 999)}/{random.randint(1, 999)}" for _ in range(30)]
    procs = [subprocess.Popen([LULL, "--focus", s], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) for s in slots]
    codes = []
    for p in procs:
        try:
            codes.append(p.wait(20))
        except subprocess.TimeoutExpired:
            p.kill()
            codes.append("hung")
    time.sleep(1)
    hosts = [pid for pid in lull_pids() if b"--window" not in pathlib.Path(f"/proc/{pid}/cmdline").read_bytes()]
    running = copy_text().split()[0] if COPY.exists() else None
    report("30 launches at once", alive() and hosts == [host] and all(c == 0 for c in codes) and running in slots,
           f"exit codes {sorted(set(map(str, codes)))}, hosts {len(hosts)}, running {running}")
    menu(6)
    g.wait_for(lambda: not COPY.exists(), 3)


def window_churn():
    """The window opened and closed 40 times while the glass floats: it swaps between draggable and
    click-through each time."""
    sampler.stage = "window churn"
    show_timer("25/5")
    g.wait_for(lambda: COPY.exists(), 3)
    for _ in range(40):
        activate()
        time.sleep(random.choice([0.05, 0.25, 0.6]))
    time.sleep(1)
    hide_window()
    time.sleep(1)
    seen = glass_pixels()
    failed = [e for e in g.log_events() if e["event"] == "glass.failed"]
    report("window opened and closed 40 times", alive() and seen > 2000 and not failed,
           f"{seen} glass pixels, glass failures {len(failed)}")
    menu(6)
    g.wait_for(lambda: not COPY.exists(), 3)


def soak():
    """A timer with its glass in the tray, the sound paused, for SOAK seconds: nothing may grow."""
    sampler.stage = "soak"
    show_timer("999/999")
    g.wait_for(lambda: COPY.exists(), 3)
    hide_window()
    try:
        g.call(*PLAYER, "org.mpris.MediaPlayer2.Player", "Pause")
    except GLib.Error:
        pass
    time.sleep(2)
    host = lull.pid
    samples, w0, t0 = [], g.wakeups(host), g.ticks(host)
    end = time.monotonic() + SOAK
    while time.monotonic() < end:
        samples.append(anon_kb(host))
        time.sleep(1)
    rate = (g.wakeups(host) - w0) / SOAK
    cpu = (g.ticks(host) - t0) / g.TICKS / SOAK * 100
    third = max(len(samples) // 3, 1)
    growth = sum(samples[-third:]) / third - sum(samples[:third]) / third
    report(f"{SOAK} s soak in the tray", alive() and growth < 64 and rate < 3,
           f"anonymous growth {growth:+.0f} KB, {rate:.1f} wake-ups/s, CPU {cpu:.2f}%, PSS {pss(host):.1f} MB")
    menu(6)
    g.wait_for(lambda: not COPY.exists(), 3)


TESTS = (start_stop_churn, pause_spam, theme_flips, launch_storm, window_churn, corrupt_files, phase_changes,
         compositor_crash, soak)


def main():
    global bare
    started = time.time()
    fake = subprocess.Popen(["/usr/bin/python3", "/lull/tests/e2e/fake_desktop.py"])
    g.wait_for(lambda: (OUT / "desktop.log").exists(), 5)
    time.sleep(0.5)
    bare = g.shot()
    if not start():
        report("lull starts", False)
    for test in TESTS:
        if ONLY and test.__name__ not in ONLY:
            continue
        if not alive():
            start()
        try:
            test()
        except Exception as error:  # A broken test is a failure, not a stop.
            report(test.__name__, False, f"the test itself broke: {error!r}")
    code = quit_lull()
    sampler.done = True
    events = g.log_events()
    panics = [e for e in events if e["event"] == "process.panic" or e["level"] == "error"]
    warns = {}
    for e in events:
        if e["level"] == "warn":
            warns[e["event"]] = warns.get(e["event"], 0) + 1
    report("no panics or errors", not panics, "; ".join(f"{e['event']}: {e.get('detail')}" for e in panics[:5]))
    report("lull quits cleanly", code == 0, f"exit {code}")
    report("always under 50 MB", sampler.peak < LIMIT_MB, f"peak {sampler.peak:.1f} MB PSS, all lull processes ({sampler.where})")
    print(f"warnings logged (expected after the compositor crash and the damaged files): {warns}")
    fake.terminate()
    passed = sum(1 for _, ok in results if ok)
    print(f"\n{passed}/{len(results)} passed, in {time.time() - started:.0f} s")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    try:
        main()
    finally:
        import shutil
        if g.LOGS.exists():
            shutil.copytree(g.LOGS, OUT / "logs", dirs_exist_ok=True)
