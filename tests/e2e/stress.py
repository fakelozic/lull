"""Stress test of terminal mode. The rule: always under 50 MB. Private sound server only.

Samples the process every 100 ms and fails if it ever reaches 50 MB of PSS. Works on either build:
    scripts/stress.sh [BINARY] [SOAK_SECONDS] [test,names]
The window cases of the Rust Lull's stress.py wait for the window (step 2).
"""
import collections
import json
import os
import pathlib
import random
import re
import signal
import struct
import subprocess
import sys
import threading
import time

if not os.path.isdir("/sandbox/run") or os.path.exists("/dev/snd"):
    sys.exit("refusing to run outside the sandbox")

LIMIT_MB = 50
LULL = sys.argv[1]
SOAK = int(sys.argv[2]) if len(sys.argv) > 2 else 120
ONLY = sys.argv[3].split(",") if len(sys.argv) > 3 else None
OUT = pathlib.Path("/out")
# On disk: the sandbox's /tmp is RAM, and some of these files are big.
WORK = OUT / "work"
FIXTURE = pathlib.Path("/lull/tests/fixtures/noise.opus")
RAIN = next(pathlib.Path("/sandbox/home/Music/lull").glob("*.opus"))
BASE = dict(os.environ)
random.seed(5)
results = []
WORK.mkdir()


def memory(pid):
    """(PSS, RSS) in MB."""
    try:
        text = pathlib.Path(f"/proc/{pid}/smaps_rollup").read_text()
        size = lambda name: int(re.search(rf"^{name}:\s+(\d+)", text, re.M)[1]) / 1024
        return size("Pss"), size("Rss")
    except (OSError, TypeError):
        return 0.0, 0.0


def cpu_seconds(pid):
    try:
        fields = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")
    except OSError:
        return 0.0


def switches(pid):
    """Context switches of every thread: how often the process wakes."""
    total = 0
    try:
        for task in pathlib.Path(f"/proc/{pid}/task").iterdir():
            text = (task / "status").read_text()
            total += sum(int(n) for n in re.findall(r"ctxt_switches:\s+(\d+)", text))
    except OSError:
        pass
    return total


class Run:
    """One lull, watched for its whole life."""

    def __init__(self, name, *args, music=None, env=None, track=None):
        self.name = name
        home = WORK / f"home-{name}"
        (home / "state").mkdir(parents=True, exist_ok=True)
        if music:
            (home / "Music").mkdir()
            (home / "Music" / "lull").symlink_to(music)
        else:
            (home / "Music" / "lull").mkdir(parents=True)
            (home / "Music" / "lull" / "rain.opus").write_bytes((track or FIXTURE).read_bytes())
        self.env = {**BASE, "HOME": str(home), "XDG_STATE_HOME": str(home / "state"), **(env or {})}
        self.log = OUT / f"stress-{name}.log"
        self.peak = [0.0, 0.0]
        self.samples = []
        self.done = False
        self.home = home
        self.proc = subprocess.Popen([LULL, "--no-window", *args], env=self.env, stdin=subprocess.PIPE,
                                     stdout=subprocess.DEVNULL, stderr=open(self.log, "w"))
        self.watcher = threading.Thread(target=self.watch)
        self.watcher.start()

    def watch(self):
        while not self.done:
            now = memory(self.proc.pid)
            self.peak = [max(old, new) for old, new in zip(self.peak, now)]
            self.samples.append(now[0])
            time.sleep(0.1)

    def wait_for(self, text, seconds=12):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline and text not in self.log.read_text():
            time.sleep(0.05)
        return text in self.log.read_text()

    def press(self, data):
        try:
            self.proc.stdin.write(data)
            self.proc.stdin.flush()
        except (BrokenPipeError, OSError):
            pass

    def did(self):
        """Counts of logged events: the proof that an attack really landed."""
        counts = collections.Counter()
        for path in (self.home / "state/lull/logs").glob("*.log"):
            for line in path.read_text().splitlines():
                try:
                    counts[json.loads(line)["event"]] += 1
                except ValueError:
                    counts["bad-line"] += 1
        return counts

    def finish(self, expect=(0,), clean=True, note="", need=None, playing=True):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
        try:
            code = self.proc.wait(15)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            code = "hung"
        self.done = True
        self.watcher.join()
        text = self.log.read_text()
        words = ("process.panic", "audio.underrun", "shutdown.forced") if clean else ("process.panic",)
        bad = [word for word in words if word in text]
        did = self.did()
        if did["bad-line"]:
            bad.append(f"{did['bad-line']} broken log lines")
        if clean and playing:
            need = {"audio.connected": 1, **(need or {})}
        missed = [f"{event} {did[event]}<{count}" for event, count in (need or {}).items() if did[event] < count]
        if missed:
            bad.append("attack didn't land: " + ", ".join(missed))
        ok = self.peak[0] < LIMIT_MB and code in expect and not bad
        results.append((self.name, ok, *self.peak))
        print(f"{'PASS' if ok else 'FAIL'}  {self.name:<26} peak PSS {self.peak[0]:5.1f}  RSS {self.peak[1]:5.1f} MB  "
              f"exit {code} {' '.join(bad)} {note}", flush=True)
        return did


def ogg_crc_table():
    table = []
    for value in range(256):
        value <<= 24
        for _ in range(8):
            value = (value << 1) ^ (0x04C11DB7 if value & 0x80000000 else 0)
        table.append(value & 0xFFFFFFFF)
    return table


CRC = ogg_crc_table()


def seal(page):
    page[22:26] = b"\0\0\0\0"
    crc, table = 0, CRC
    for byte in page:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ table[(crc >> 24) ^ byte]
    page[22:26] = struct.pack("<I", crc)
    return bytes(page)


def pages(data):
    at = 0
    while data[at : at + 4] == b"OggS":
        count = data[at + 26]
        size = 27 + count + sum(data[at + 27 : at + 27 + count])
        yield bytearray(data[at : at + size])
        at += size


def with_big_tags(path, megabytes):
    """A valid Opus file whose comment header is huge, as embedded cover art makes it."""
    original = list(pages(FIXTURE.read_bytes()))
    comment = b"METADATA_BLOCK_PICTURE=" + b"A" * (megabytes * 1024 * 1024)
    packet = b"OpusTags" + struct.pack("<I", 4) + b"lull" + struct.pack("<II", 1, len(comment)) + comment
    serial = original[0][14:18]
    lacing = [255] * (len(packet) // 255) + [len(packet) % 255]
    with open(path, "wb") as out:
        out.write(original[0])
        at, sequence = 0, 1
        for first in range(0, len(lacing), 255):
            part = lacing[first : first + 255]
            last = first + 255 >= len(lacing)
            header = bytearray(b"OggS\0" + bytes([1 if first else 0]))
            header += struct.pack("<q", 0 if last else -1) + serial + struct.pack("<I", sequence) + b"\0\0\0\0"
            header += bytes([len(part)]) + bytes(part) + packet[at : at + sum(part)]
            out.write(seal(header))
            at += sum(part)
            sequence += 1
        for page in original[2:]:
            page[18:22] = struct.pack("<I", sequence)
            out.write(seal(page))
            sequence += 1


def with_channels(path):
    """255 channels: a multistream decoder for each would cost tens of MB."""
    original = list(pages(FIXTURE.read_bytes()))
    head = original[0]
    start = 27 + head[26]
    body = bytes(head[start:start + 9]) + bytes([255]) + bytes(head[start + 10:start + 18]) + bytes([255, 255, 0]) + bytes(range(255))
    page = bytearray(head[:26]) + bytes([2, 255, len(body) - 255]) + body
    with open(path, "wb") as out:
        out.write(seal(page))
        for page in original[1:]:
            out.write(seal(page))


def ffmpeg_noise(path, seconds, bitrate=None):
    command = ["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", f"anoisesrc=r=48000:a=0.05:d={seconds}",
               "-ac", "2", "-c:a", "libopus"]
    if bitrate:
        command += ["-b:a", bitrate]
    subprocess.run(command + [str(path)], check=True, timeout=20)


def with_links(path, links):
    """A chained file: many short Opus streams end to end, each with its own headers."""
    short = WORK / "short.opus"
    ffmpeg_noise(short, 0.1, "6k")
    template = list(pages(short.read_bytes()))
    with open(path, "wb") as out:
        for link in range(links):
            for page in template:
                page[14:18] = struct.pack("<I", 1000 + link)
                out.write(seal(page))


# ---- the attacks ----

def soak():
    """The long one: the 8 hour file, playing. Memory must stay flat."""
    run = Run("soak", "--play", track=RAIN)
    run.wait_for("audio.connected")
    time.sleep(5)
    c0, s0, t0 = cpu_seconds(run.proc.pid), switches(run.proc.pid), time.monotonic()
    time.sleep(SOAK)
    c1, s1, t1 = cpu_seconds(run.proc.pid), switches(run.proc.pid), time.monotonic()
    first = sum(run.samples[50:100]) / 50
    last = sum(run.samples[-50:]) / 50
    note = f"cpu {100 * (c1 - c0) / (t1 - t0):.2f}%  wakeups {(s1 - s0) / (t1 - t0):.0f}/s  PSS {first:.1f} -> {last:.1f} MB"
    run.press(b" ")
    run.wait_for("audio.paused")
    time.sleep(2)
    c0, s0, t0 = cpu_seconds(run.proc.pid), switches(run.proc.pid), time.monotonic()
    time.sleep(20)
    c1, s1, t1 = cpu_seconds(run.proc.pid), switches(run.proc.pid), time.monotonic()
    note += f"  paused: cpu {100 * (c1 - c0) / (t1 - t0):.2f}% wakeups {(s1 - s0) / (t1 - t0):.1f}/s"
    grew = last - first > 1.0
    run.finish(note=note + ("  GREW" if grew else ""))
    if grew:
        results[-1] = (run.name, False, *run.peak)


def key_storm():
    """20 s of every key as fast as the pipe takes it: seeks, fades, volume and pause on top of each other."""
    run = Run("key-storm", "--play", track=RAIN)
    run.wait_for("audio.connected")
    keys = [b" ", b"\x1b[A", b"\x1b[B", b"\x1b[C", b"\x1b[D"]
    end = time.monotonic() + 20
    sent = 0
    while time.monotonic() < end:
        run.press(b"".join(random.choice(keys) for _ in range(200)))
        sent += 200
        time.sleep(0.002)
    run.press(b" ")
    time.sleep(1)
    did = run.finish(clean=False, note=f"{sent} keys")
    if did["audio.underrun"]:
        print(f"      note: {did['audio.underrun']} underruns under the storm")


def garbage_input():
    """50 MB of random bytes on stdin, broken escape codes included. Quit keys left out."""
    run = Run("garbage-on-stdin", "--play")
    run.wait_for("audio.connected")
    blob = bytes(b for b in os.urandom(60_000_000) if b not in b"qQ\x11")[:50_000_000]
    for at in range(0, len(blob), 1 << 20):
        run.press(blob[at : at + (1 << 20)])
    time.sleep(2)
    # "ESC [ q" is a whole escape code, so the q needs a finished one before it.
    run.press(b"\x1b[" * 1000 + b"A q")
    try:
        code = run.proc.wait(10)
    except subprocess.TimeoutExpired:
        code = None
    run.finish(clean=False, note="quit by key" if code == 0 else "did not quit by key")
    if code != 0:
        results[-1] = (run.name, False, *run.peak)


def tiny_loop():
    tiny = WORK / "tiny.opus"
    ffmpeg_noise(tiny, 1.2)
    run = Run("looping-every-second", "--play", str(tiny))
    time.sleep(45)
    run.finish()


def freeze_thaw():
    """Stopped and continued 30 times, as a debugger or a suspended laptop does."""
    run = Run("freeze-thaw", "--play")
    run.wait_for("audio.connected")
    for _ in range(30):
        run.proc.send_signal(signal.SIGSTOP)
        time.sleep(random.uniform(0.05, 1.5))
        run.proc.send_signal(signal.SIGCONT)
        time.sleep(random.uniform(0.05, 0.8))
    time.sleep(3)
    run.finish(clean=False)


def server_storm():
    run = Run("sound-server-restarts", "--play")
    run.wait_for("audio.connected")
    for index in range(6):
        subprocess.run(["pkill", "-x", "pipewire-pulse"])
        time.sleep(1.5)
        log = open(OUT / f"stress-pulse-{index}.log", "w")
        subprocess.Popen(["pipewire-pulse"], stdout=log, stderr=log)
        time.sleep(4)
    run.finish(clean=False, need={"audio.restored": 6})


def server_frozen():
    """The sound server stopped (not dead) for 20 s, then continued."""
    run = Run("sound-server-frozen", "--play")
    run.wait_for("audio.connected")
    # The newest: an earlier test leaves killed servers behind as zombies, and stopping one does nothing.
    pid = int(subprocess.run(["pgrep", "-n", "-x", "pipewire-pulse"], capture_output=True, text=True).stdout.split()[0])
    os.kill(pid, signal.SIGSTOP)
    time.sleep(20)
    os.kill(pid, signal.SIGCONT)
    time.sleep(6)
    run.finish(clean=False, need={"audio.restored": 1})


def hostile_files():
    cases = []
    for megabytes in (1, 8, 30, 120):
        path = WORK / f"tags-{megabytes}.opus"
        with_big_tags(path, megabytes)
        cases.append((f"cover-art-{megabytes}MB", path))
    for links in (500, 5000, 50000):
        path = WORK / f"links-{links}.opus"
        with_links(path, links)
        cases.append((f"chained-{links}-links", path))
    wide = WORK / "channels.opus"
    with_channels(wide)
    cases.append(("255-channels", wide))
    garbage = WORK / "garbage.opus"
    garbage.write_bytes(os.urandom(5_000_000))
    cases.append(("random-bytes", garbage))
    sparse = WORK / "sparse.opus"
    with open(sparse, "wb") as out:
        out.write(FIXTURE.read_bytes())
        out.truncate(3 << 30)
    cases.append(("3GB-sparse", sparse))
    truncated = WORK / "truncated.opus"
    truncated.write_bytes(RAIN.read_bytes()[:3_000_000])
    cases.append(("cut-off-mid-page", truncated))
    for name, path in cases:
        run = Run(name, "--play", str(path))
        time.sleep(7)
        run.finish(expect=(0, 1), clean=False)
    music = WORK / "hostile-folder"
    music.mkdir()
    for name, path in cases:
        os.link(path, music / f"{name}.opus")
    (music / "0 good.opus").write_bytes(FIXTURE.read_bytes())
    run = Run("hostile-folder", "--play", music=music)
    time.sleep(5)
    run.finish(expect=(0, 1), clean=False)


def file_swapped_while_playing():
    """The track is replaced, then cut short, then deleted under the player."""
    run = Run("file-changes-underneath", "--play", track=RAIN)
    run.wait_for("audio.connected")
    track = run.home / "Music/lull/rain.opus"
    time.sleep(2)
    track.write_bytes(os.urandom(4_000_000))  # Rewritten in place, through the same inode.
    run.press(b"\x1b[C" * 20)
    time.sleep(3)
    os.truncate(track, 1000)
    run.press(b"\x1b[D" * 20)
    time.sleep(3)
    track.unlink()
    run.press(b"\x1b[C" * 20)
    time.sleep(3)
    run.finish(expect=(0, 1), clean=False)


def enormous_folder():
    music = WORK / "enormous"
    music.mkdir()
    (music / "real.opus").write_bytes(FIXTURE.read_bytes())
    padding = "long name " * 18
    for index in range(150_000):
        os.symlink("real.opus", music / f"{index:06d} {padding}.opus")
    run = Run("150000-sounds", music=music)
    ready = run.wait_for("app.ready", 40)
    time.sleep(2)
    run.finish(playing=False, note="" if ready else "never ready")
    if not ready:
        results[-1] = (run.name, False, *run.peak)


def huge_state():
    run_home = WORK / "home-huge-state"
    (run_home / "prepared").mkdir(parents=True)
    state = run_home / "prepared" / "lull"
    state.mkdir()
    for name in ("state", "running"):
        with open(state / name, "wb") as out:
            out.truncate(1 << 30)
    run = Run("1GB-state-files", env={"XDG_STATE_HOME": str(run_home / "prepared")})
    time.sleep(6)
    run.finish(playing=False)


def stuck_terminal():
    """A terminal paused with Ctrl+S: nobody reads stderr."""
    home = WORK / "home-stuck-terminal"
    (home / "state").mkdir(parents=True)
    (home / "Music" / "lull").mkdir(parents=True)
    (home / "Music" / "lull" / "rain.opus").write_bytes(FIXTURE.read_bytes())
    read_end, write_end = os.pipe()
    os.set_blocking(write_end, False)
    try:
        while True:
            os.write(write_end, b"x" * 4096)
    except BlockingIOError:
        os.set_blocking(write_end, True)
    proc = subprocess.Popen([LULL, "--no-window", "--play"], env={**BASE, "HOME": str(home), "XDG_STATE_HOME": str(home / "state")},
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=write_end)
    time.sleep(3)
    began = time.monotonic()
    proc.send_signal(signal.SIGTERM)
    try:
        code = proc.wait(6)
    except subprocess.TimeoutExpired:
        proc.kill()
        code = "hung"
    took = time.monotonic() - began
    os.close(read_end)
    os.close(write_end)
    ok = code == 0 and (home / "state/lull/state").exists()
    results.append(("stuck-terminal", ok, 0.0, 0.0))
    print(f"{'PASS' if ok else 'FAIL'}  {'stuck-terminal':<26} exit {code}, saved and quit in {took:.2f} s with stderr blocked", flush=True)


def signal_storm():
    """Every stop signal at once, many times, while the fade-out is under way."""
    run = Run("signal-storm", "--play")
    run.wait_for("audio.connected")
    for _ in range(200):
        for name in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            try:
                run.proc.send_signal(name)
            except ProcessLookupError:
                break
    run.finish(need={"shutdown.done": 1})


def restart_loop():
    """Started and stopped 100 times in a row: the lock, the marker and the save must hold."""
    run_home = WORK / "home-restarts"
    (run_home / "state").mkdir(parents=True)
    (run_home / "Music" / "lull").mkdir(parents=True)
    (run_home / "Music" / "lull" / "rain.opus").write_bytes(FIXTURE.read_bytes())
    env = {**BASE, "HOME": str(run_home), "XDG_STATE_HOME": str(run_home / "state")}
    bad = []
    killed = 0
    began = time.monotonic()
    for index in range(100):
        proc = subprocess.Popen([LULL, "--no-window", "--play"], env=env, stdin=subprocess.PIPE,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(random.uniform(0.0, 0.3))
        if index % 10 == 9:
            proc.kill()
        else:
            proc.send_signal(signal.SIGTERM)
        code = proc.wait(10)
        # -15: the signal came in the first moments, before lull took SIGTERM over, as it would for
        # any program. Nothing is written before that, which the marker count below holds it to.
        if code not in (0, -9, -15):
            bad.append(f"run {index} exit {code}")
        killed += code == -9
    took = time.monotonic() - began
    state = (run_home / "state/lull/state").read_bytes()
    if not state.startswith(b"lull-state 1\n"):
        bad.append("state damaged")
    # Only a SIGKILL can leave a run's marker behind: one SIGTERM did would be a real gap.
    died = 0
    for path in (run_home / "state/lull/logs").glob("*.log"):
        died += path.read_text(errors="replace").count('"event":"app.previous_run_died"')
    if died > killed:
        bad.append(f"{died} runs left their marker, but only {killed} were killed")
    ok = not bad
    results.append(("100-restarts", ok, 0.0, 0.0))
    print(f"{'PASS' if ok else 'FAIL'}  {'100-restarts':<26} {took:.1f} s total {' '.join(bad)}", flush=True)


TESTS = (soak, key_storm, garbage_input, tiny_loop, freeze_thaw, server_storm, server_frozen, hostile_files,
         file_swapped_while_playing, enormous_folder, huge_state, stuck_terminal, signal_storm, restart_loop)
for test in TESTS:
    if ONLY and test.__name__ not in ONLY:
        continue
    try:
        test()
    except Exception as error:
        results.append((test.__name__, False, 0, 0))
        print(f"FAIL  {test.__name__}  {type(error).__name__}: {error}", flush=True)
        subprocess.run(["pkill", "-9", "-f", LULL])
        time.sleep(1)

worst = max(results, key=lambda row: row[2])
print(f"{sum(row[1] for row in results)}/{len(results)} passed. Worst peak: {worst[2]:.1f} MB PSS ({worst[0]})")
sys.exit(0 if all(row[1] for row in results) else 1)
