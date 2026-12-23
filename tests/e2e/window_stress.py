"""Stress test of both processes with the window open. The rule: always under 50 MB, no matter what.

The window half of the Rust version's stress.py, on the private servers of scripts/window-sandbox.sh
(headless Mutter, PipeWire, a session bus). Both processes are sampled every 100 ms and a run fails
if their total ever reaches 50 MB of PSS. Real clicks and keys go through Mutter's remote desktop.
    scripts/window-stress.sh [SOAK_SECONDS] [test,names]
"""
import collections
import contextlib
import json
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
import desk  # noqa: E402  (refuses to run outside the sandbox)
from desk import GLib  # noqa: E402

LIMIT_MB = 50
LULL = "/lull/zig-out/bin/lull"
OUT = pathlib.Path("/out")
WORK = pathlib.Path("/tmp/stress")
FIXTURE = pathlib.Path("/lull/tests/fixtures/noise.opus")
RAIN = next(pathlib.Path("/sandbox/home/Music/lull").glob("*.opus"))
SOAK = int(sys.argv[1]) if len(sys.argv) > 1 else 120
ONLY = sys.argv[2].split(",") if len(sys.argv) > 2 else None
BASE = dict(os.environ)
random.seed(5)
results = []
WORK.mkdir()
d = desk.Desk()
scale = 1.0


def memory(pid):
    try:
        text = pathlib.Path(f"/proc/{pid}/smaps_rollup").read_text()
        size = lambda name: int(re.search(rf"^{name}:\s+(\d+)", text, re.M)[1]) / 1024  # noqa: E731
        return size("Pss"), size("Rss"), size("Private_Clean") + size("Private_Dirty")
    except (OSError, TypeError):
        return 0.0, 0.0, 0.0


def children(pid):
    found = []
    try:
        for task in pathlib.Path(f"/proc/{pid}/task").iterdir():
            found += [int(child) for child in (task / "children").read_text().split()]
    except OSError:
        pass
    return found


class Run:
    """One lull, watched for its whole life, with its window found on screen."""

    def __init__(self, name, *args, music=None, env=None):
        self.name = name
        home = WORK / f"home-{name}"
        (home / "state").mkdir(parents=True, exist_ok=True)
        if music:
            (home / "Music").mkdir()
            (home / "Music" / "lull").symlink_to(music)
        else:
            (home / "Music" / "lull").mkdir(parents=True)
            # A copy: a link out of the music folder is refused, and then nothing would play.
            (home / "Music" / "lull" / "Rain on Window with Thunder (8h).opus").write_bytes(FIXTURE.read_bytes())
        self.env = {**BASE, "HOME": str(home), "XDG_STATE_HOME": str(home / "state"), **(env or {})}
        self.log = OUT / f"stress-{name}.log"
        self.peak = [0.0, 0.0, 0.0]
        self.samples = []
        self.done = False
        self.home = home
        self.at = (0, 0)
        self.back = 0
        self.proc = subprocess.Popen([LULL, *args], env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     stderr=open(self.log, "w"))
        self.watcher = threading.Thread(target=self.watch, daemon=True)
        self.watcher.start()

    def watch(self):
        while not self.done:
            pids = [self.proc.pid, *children(self.proc.pid)]
            total = [sum(values) for values in zip(*(memory(pid) for pid in pids))]
            self.peak = [max(old, new) for old, new in zip(self.peak, total)]
            self.samples.append(total[0])
            time.sleep(0.1)

    def did(self):
        """Counts of logged events: the proof that an attack really landed."""
        counts = collections.Counter()
        for path in (self.home / "state/lull/logs").glob("*.log"):
            for line in path.read_text(errors="replace").splitlines():
                try:
                    counts[json.loads(line)["event"]] += 1
                except ValueError:
                    pass
        return counts

    def wait_for(self, event, seconds=12):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline and not self.did()[event]:
            time.sleep(0.05)
        return self.did()[event] > 0

    def find(self):
        """Waits for the window to be drawn and remembers where it is."""
        for _ in range(60):
            found = desk.find_window(d.shot())
            if found:
                self.at = found
                return True
            time.sleep(0.1)
        return False

    def escape(self):
        """Escape. With nothing open it puts the window away; lull started again brings it back."""
        d.key(1)
        time.sleep(0.15)
        if not desk.find_window(d.shot()):
            subprocess.run([LULL], env=self.env, capture_output=True, timeout=10)
            self.find()
            self.back += 1

    def xy(self, x, y):
        return self.at[0] + x * scale, self.at[1] + y * scale

    def click(self, x, y, pause=0.02):
        d.move(*self.xy(x, y))
        d.button(True)
        d.button(False)
        time.sleep(pause)

    def open_files(self):
        try:
            return len(os.listdir(f"/proc/{self.proc.pid}/fd"))
        except OSError:
            return 0

    def threads(self):
        try:
            return len(os.listdir(f"/proc/{self.proc.pid}/task"))
        except OSError:
            return 0

    def events(self, name):
        found = []
        for path in sorted((self.home / "state/lull/logs").glob("*.log")):
            for line in path.read_text(errors="replace").splitlines():
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if event["event"] == name:
                    found.append(event)
        return sorted(found, key=lambda e: e["time"])

    def finish(self, expect=(0,), clean=True, note="", need=None, playing=True, fail=None):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
        try:
            code = self.proc.wait(15)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            code = "hung"
        self.done = True
        self.watcher.join()
        text = self.log.read_text(errors="replace")
        did = self.did()
        bad = [word for word in ("process.panic", "audio.underrun", "shutdown.forced") if did[word]] if clean else []
        if clean and playing:
            need = {"audio.connected": 1, **(need or {})}
        missed = [f"{event} {did[event]}<{count}" for event, count in (need or {}).items() if did[event] < count]
        if missed:
            bad.append("attack didn't land: " + ", ".join(missed))
        if "panic" in text:
            bad.append("panic on stderr")
        if fail:
            bad.append(fail)
        ok = self.peak[0] < LIMIT_MB and code in expect and not bad
        results.append((self.name, ok, *self.peak))
        print(f"{'PASS' if ok else 'FAIL'}  {self.name:<24} peak PSS {self.peak[0]:6.1f}  private {self.peak[2]:6.1f}  "
              f"RSS sum {self.peak[1]:6.1f} MB  exit {code} {' '.join(bad)} {note}", flush=True)


@contextlib.contextmanager
def tray():
    """A stand-in tray, so that a window put away doesn't end lull."""
    fake = subprocess.Popen(["/usr/bin/python3", "/lull/tests/e2e/fake_desktop.py"])
    time.sleep(0.5)
    try:
        yield
    finally:
        fake.kill()
        fake.wait()


def soak():
    run = Run("soak-with-window", "--play", "--at", "47:20", str(RAIN))
    run.wait_for("window.opened")
    time.sleep(SOAK)
    settled = run.samples[len(run.samples) // 5:]
    third = len(settled) // 3
    growth = sum(settled[-third:]) / third - sum(settled[:third]) / third if third else 0
    run.finish(note=f"growth {growth:+.2f} MB over {SOAK} s")


def input_storm():
    run = Run("input-storm", "--play")
    run.wait_for("window.opened")
    run.find()
    run.click(120, 340)  # focus, on nothing (the ring plays or pauses)
    time.sleep(1)
    fds, threads = run.open_files(), run.threads()
    end = time.monotonic() + 60
    while time.monotonic() < end:
        choice = random.random()
        if choice < 0.2:
            run.click(52, 414)
        elif choice < 0.35:
            run.click(random.randint(98, 300), 414)
        elif choice < 0.5:
            # The speaker opens the volume panel: a drag along its slider, or the wheel on the speaker.
            d.move(*run.xy(326, 414))
            time.sleep(0.05)
            if random.random() < 0.5:
                d.move(*run.xy(196, 369))
                d.button(True)
                for x in range(196, 300, 12):
                    d.move(*run.xy(x, 369))
                d.button(False)
            else:
                d.wheel(random.choice([-3, -1, 1, 2]))
        elif choice < 0.6:
            run.click(300, 327)
            run.escape()
        else:
            d.move(*run.xy(180, 160))
            key = random.choice([57, 105, 106, 103, 108, 15, 1])
            run.escape() if key == 1 else d.key(key)
    time.sleep(3)
    run.finish(note=f"fds {fds}->{run.open_files()} threads {threads}->{run.threads()} put away {run.back} times",
               need={"user.play": 20, "user.pause": 20, "user.seek": 1, "user.volume": 1})


def timer_storm():
    """A minute of clicks and keys at the Timer pill and drawer: slots typed into, saved, started,
    paused and stopped at random, the link switched, the drawer opened and shut, with the sound playing."""
    copy = pathlib.Path("/sandbox/run/lull-timer")
    if copy.exists():
        copy.unlink()
    run = Run("timer-storm", "--play")
    run.wait_for("window.opened")
    run.find()
    starts, stops = [0], [0]

    def watch():
        was = False
        while not run.done:
            now = copy.exists()
            if now and not was:
                starts[0] += 1
            elif was and not now:
                stops[0] += 1
            was = now
            time.sleep(0.01)
    threading.Thread(target=watch, daemon=True).start()
    time.sleep(1)
    fds, threads = run.open_files(), run.threads()
    keys = [20, 20, 15, 15, 28, 57, 14, 111, 102, 107, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
    end = time.monotonic() + 60
    while time.monotonic() < end:
        choice = random.random()
        if choice < 0.15:
            run.click(random.randint(330, 420), 25)
        elif choice < 0.55:
            run.click(random.randint(24, 416), random.randint(60, 300))
        elif choice < 0.6:
            run.click(52, 414)
        else:
            key = random.choice(keys)
            run.escape() if key == 1 else d.key(key)
    time.sleep(2)
    if copy.exists():
        copy.unlink()
    run.finish(note=f"timer starts {starts[0]}, stops {stops[0]}, fds {fds}->{run.open_files()} threads {threads}->{run.threads()}",
               fail=None if starts[0] >= 3 else f"the timer started only {starts[0]} times")


def huge_folder():
    music = WORK / "huge-folder"
    music.mkdir()
    (music / "real.opus").write_bytes(FIXTURE.read_bytes())
    for index in range(5000):
        (music / f"{index:05d} {'Very long focus sound name ' * 8}.opus").symlink_to(music / "real.opus")
    run = Run("5000-sounds", "--play", music=music)
    run.wait_for("window.opened")
    run.find()
    for _ in range(12):
        run.click(300, 327, 2.0)
        d.key(108)
        d.key(1)
        time.sleep(0.3)
    run.finish()


def sound_switches():
    music = WORK / "switches"
    music.mkdir()
    for name in ("A", "B", "C"):
        (music / f"{name}.opus").write_bytes(FIXTURE.read_bytes())
    run = Run("60-sound-switches", "--play", music=music)
    run.wait_for("window.opened")
    run.find()
    fds = run.open_files()
    current = 0
    for index in range(60):
        run.click(300, 327, 0.3)
        # The list opens with the first row in focus, as in the Rust version: step down to the next sound.
        current = (current + 1) % 3
        for _ in range(current):
            d.key(108)
        d.key(28)
        time.sleep(0.4)
    time.sleep(2)
    run.finish(note=f"fds {fds}->{run.open_files()}", need={"user.open": 30, "track.switched": 30})


def many_scripts():
    """Names in every writing system, which the window's fonts mostly can't draw."""
    music = WORK / "scripts"
    music.mkdir()
    samples = ["雨の音 集中", "빗소리 집중", "雨声 专注", "صوت المطر", "גשם", "बारिश की आवाज़", "বৃষ্টি", "மழை", "వర్షం", "ಮಳೆ", "മഴ",
               "વરસાદ", "ਮੀਂਹ", "ବର୍ଷା", "ฝน", "ຝົນ", "ភ្លៀង", "မိုး", "ዝናብ", "წვიმა", "անձրև", "ᚱᚨᛁᚾ", "ཆར་པ", "වැස්ස",
               "🌧️⛈️🌊🔥", "𝕽𝖆𝖎𝖓", "Дождь", "Βροχή"]
    for index, sample in enumerate(samples):
        (music / f"{index:02d} {sample} with {sample}.opus").write_bytes(FIXTURE.read_bytes())
    run = Run("every-writing-system", music=music)
    run.wait_for("window.opened")
    run.find()
    run.click(300, 327, 2)
    desk.save_png(d.shot()[run.at[1]:run.at[1] + 470, run.at[0]:run.at[0] + 360], OUT / "every-writing-system.png")
    for _ in range(len(samples)):
        d.key(108)
        time.sleep(0.2)
    d.key(28)
    time.sleep(2)
    desk.save_png(d.shot()[run.at[1]:run.at[1] + 470, run.at[0]:run.at[0] + 360], OUT / "every-writing-system-chosen.png")
    run.finish(playing=False)


def enormous_folder():
    music = WORK / "enormous"
    music.mkdir()
    (music / "real.opus").write_bytes(FIXTURE.read_bytes())
    padding = "long name " * 18
    for index in range(150_000):
        os.symlink("real.opus", music / f"{index:06d} {padding}.opus")
    run = Run("150000-sounds", music=music)
    run.wait_for("app.ready", 40)
    run.find()
    run.click(300, 327, 8)
    run.finish(playing=False)


def hostile_list():
    """A Sounds list of broken files: none may take the window or the sound process over the limit."""
    music = WORK / "hostile-list"
    music.mkdir()
    (music / "0 good.opus").write_bytes(FIXTURE.read_bytes())
    (music / "garbage.opus").write_bytes(os.urandom(5_000_000))
    with open(music / "sparse.opus", "wb") as out:
        out.write(FIXTURE.read_bytes())
        out.truncate(3 << 30)
    (music / "empty.opus").write_bytes(b"")
    (music / ("x" * 240 + ".opus")).write_bytes(FIXTURE.read_bytes()[:3000])
    (music / "\udcff\udcfe bad bytes.opus").write_bytes(FIXTURE.read_bytes())
    run = Run("hostile-sounds-list", "--play", music=music)
    run.wait_for("window.opened")
    run.find()
    for _ in range(len(list(music.iterdir()))):
        run.click(300, 327, 0.5)
        d.key(108)
        d.key(28)
        time.sleep(1.5)
    run.finish(expect=(0, 1), clean=False)


def crash_storm():
    run = Run("window-crash-storm", "--play")
    run.wait_for("window.opened")
    for _ in range(5):
        for child in children(run.proc.pid):
            os.kill(child, signal.SIGKILL)
        time.sleep(2)
    run.finish(need={"window.restarted": 1})


def frozen_window():
    run = Run("frozen-window", "--play")
    run.wait_for("window.opened")
    time.sleep(1)
    for child in children(run.proc.pid):
        os.kill(child, signal.SIGSTOP)
    time.sleep(30)
    run.finish()


def apply_scale(value):
    global scale
    state = desk.call("org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig",
                      "GetCurrentState", None, "(ua((ssss)a(siiddada{sv})a{sv})a(iiduba(ssss)a{sv})a{sv})").unpack()
    serial, monitors = state[0], state[1]
    connector, mode = monitors[0][0][0], monitors[0][1][0][0]
    desk.call("org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig",
              "ApplyMonitorsConfig", GLib.Variant("(uua(iiduba(ssa{sv}))a{sv})",
                                                  (serial, 1, [(0, 0, value, 0, True, [(connector, mode, {})])], {})))
    scale = value
    time.sleep(1)
    # A new monitor setup ends the screen cast, so start a new session.
    global d
    d = desk.Desk()


def scales():
    for value in (1.25, 1.5, 1.6666666269302368, 2.0):
        apply_scale(value)
        label = f"{value:.2f}".rstrip("0").rstrip(".")
        run = Run(f"display-scale-{label}", "--play")
        run.wait_for("window.opened")
        found = run.find()
        time.sleep(2)
        if found:
            w, h = round(360 * scale), round(470 * scale)
            desk.save_png(d.shot()[run.at[1]:run.at[1] + h, run.at[0]:run.at[0] + w], OUT / f"scale-{label}.png")
        run.click(300, 327, 2)
        run.click(52, 414, 2)
        run.click(52, 414, 3)
        # Drawn at the display's own scale, not at 1x and stretched.
        drawn = [int(e["detail"].split()[0].split("=")[1]) for e in run.events("window.buffers")]
        last, want = drawn[-1] if drawn else None, round(value * 120)
        run.finish(need={"user.pause": 1}, note=f"drawn at {last}",
                   fail=None if last == want else f"the window drew at {last}, not {want}")
    apply_scale(1.0)


def scale_3():
    """3x, with the window replaced over and over, once while the old one is frozen and still holds
    all its memory. Each window draws within the grant the sound process gives it, so the total stays
    under the limit, and the last one is sharp again once the others have gone."""
    if desk.SCREEN_W < 3840:
        print("SKIP  display-scale-3          needs LULL_SCREEN=3840x2160", flush=True)
        return
    apply_scale(3.0)
    run = Run("display-scale-3", "--play")
    run.wait_for("window.opened")
    found = run.find()
    time.sleep(2)
    if found:
        desk.save_png(d.shot()[run.at[1]:run.at[1] + 1410, run.at[0]:run.at[0] + 1080], OUT / "scale-3.png")

    def lift():
        try:
            desk.call("org.mpris.MediaPlayer2.lull", "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2", "Raise")
        except GLib.Error:
            pass
    for _ in range(12):
        lift()
        time.sleep(random.choice([0.05, 0.4, 1.5]))
    time.sleep(2)
    for child in children(run.proc.pid):
        os.kill(child, signal.SIGSTOP)
    lift()
    time.sleep(5)
    lift()
    time.sleep(4)
    drawn = [int(e["detail"].split()[0].split("=")[1]) for e in run.events("window.buffers")]
    last = drawn[-1] if drawn else None
    run.finish(need={"window.killed": 1}, note=f"drawn at {sorted(set(drawn))}, last {last}",
               fail=None if last == 360 else f"the last window drew at {last}, not 3x")
    apply_scale(1.0)


def no_display():
    run = Run("no-display-while-playing", "--play", env={"WAYLAND_DISPLAY": "nowhere"})
    time.sleep(8)
    alive = run.proc.poll() is None
    run.finish(expect=(0,) if alive else (), need={"window.gave_up": 1, "audio.connected": 1})


TESTS = (soak, input_storm, timer_storm, huge_folder, sound_switches, many_scripts, enormous_folder, hostile_list, crash_storm,
         frozen_window, scales, scale_3, no_display)
if __name__ == "__main__":
    for test in TESTS:
        if ONLY and test.__name__ not in ONLY:
            continue
        try:
            with tray() if test in (input_storm, timer_storm) else contextlib.nullcontext():
                test()
        except Exception as error:  # A broken test is a failure, not a stop.
            results.append((test.__name__, False, 0, 0, 0))
            print(f"FAIL  {test.__name__:<24} the test itself broke: {error!r}", flush=True)
            # Leave no lull behind, or the next test's launch would hand over to it.
            subprocess.run(["pkill", "-KILL", "-f", LULL])
            time.sleep(1)
    passed = sum(1 for result in results if result[1])
    worst = max(results, key=lambda result: result[2]) if results else ("none", True, 0)
    print(f"\n{passed}/{len(results)} passed. Worst peak: {worst[2]:.1f} MB PSS ({worst[0]})")
    sys.exit(0 if passed == len(results) else 1)
