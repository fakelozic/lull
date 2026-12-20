"""Measures builds side by side on the private sound server: memory, CPU, wakeups, start and quit.

    scripts/bench.sh NAME=BINARY [NAME=BINARY ...]

Each build plays the 8 hour file in terminal mode, taking turns, so both get the same machine state.
"""
import os
import pathlib
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time

if not os.path.isdir("/sandbox/run") or os.path.exists("/dev/snd"):
    sys.exit("refusing to run outside the sandbox")

BUILDS = [arg.split("=", 1) for arg in sys.argv[1:]]
WORK = pathlib.Path("/out/work")
RAIN = next(pathlib.Path("/sandbox/home/Music/lull").glob("*.opus"))
ROUNDS = 3
PLAY_SECONDS = 30
PAUSE_SECONDS = 15


def pss(pid):
    text = pathlib.Path(f"/proc/{pid}/smaps_rollup").read_text()
    return int(re.search(r"^Pss:\s+(\d+)", text, re.M)[1]) / 1024


def cpu(pid):
    fields = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def wakeups(pid):
    total = 0
    for task in pathlib.Path(f"/proc/{pid}/task").iterdir():
        total += sum(int(n) for n in re.findall(r"ctxt_switches:\s+(\d+)", (task / "status").read_text()))
    return total


def window(pid, seconds):
    c0, w0, t0 = cpu(pid), wakeups(pid), time.monotonic()
    time.sleep(seconds)
    c1, w1, t1 = cpu(pid), wakeups(pid), time.monotonic()
    return 100 * (c1 - c0) / (t1 - t0), (w1 - w0) / (t1 - t0), pss(pid)


def wait_for(log, text, seconds=10):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if text in log.read_text():
            return time.monotonic()
        time.sleep(0.002)
    raise RuntimeError(f"never logged {text}")


def one(name, binary, index):
    home = WORK / f"{name}-{index}"
    (home / "state").mkdir(parents=True)
    (home / "Music" / "lull").mkdir(parents=True)
    os.link(LOCAL_RAIN, home / "Music/lull/rain.opus")
    log = WORK / f"{name}-{index}.log"
    env = {**os.environ, "HOME": str(home), "XDG_STATE_HOME": str(home / "state")}
    began = time.monotonic()
    proc = subprocess.Popen([binary, "--no-window", "--play", "--at", "2:00:00"], env=env, stdin=subprocess.PIPE,
                            stdout=subprocess.DEVNULL, stderr=open(log, "w"))
    ready = wait_for(log, "app.ready") - began
    connected = wait_for(log, "audio.connected") - began
    time.sleep(3)
    playing = window(proc.pid, PLAY_SECONDS)
    proc.stdin.write(b" ")
    proc.stdin.flush()
    wait_for(log, "audio.paused")
    time.sleep(2)
    paused = window(proc.pid, PAUSE_SECONDS)
    began = time.monotonic()
    proc.send_signal(signal.SIGTERM)
    proc.wait(10)
    quit_paused = time.monotonic() - began
    # Quit while playing: the fade and the tail are heard before it exits.
    proc = subprocess.Popen([binary, "--no-window", "--play"], env=env, stdin=subprocess.PIPE,
                            stdout=subprocess.DEVNULL, stderr=open(log, "w"))
    wait_for(log, "audio.connected")
    time.sleep(2)
    began = time.monotonic()
    proc.send_signal(signal.SIGTERM)
    proc.wait(10)
    quit_playing = time.monotonic() - began
    return dict(ready=ready, connected=connected, cpu_play=playing[0], wake_play=playing[1], pss_play=playing[2],
                cpu_pause=paused[0], wake_pause=paused[1], pss_pause=paused[2], quit_paused=quit_paused,
                quit_playing=quit_playing)


WORK.mkdir(parents=True, exist_ok=True)
# One copy on the same disk as the homes, so each gets a hard link: the music folder is another mount.
LOCAL_RAIN = WORK / "rain.opus"
shutil.copy(RAIN, LOCAL_RAIN)
runs = {name: [] for name, _ in BUILDS}
for index in range(ROUNDS):
    for name, binary in BUILDS:
        runs[name].append(one(name, binary, index))
        print(f"round {index + 1} {name}: {runs[name][-1]}", flush=True)

rows = [
    ("Memory, playing (PSS MB)", "pss_play", "{:.1f}"),
    ("Memory, paused (PSS MB)", "pss_pause", "{:.1f}"),
    ("CPU, playing (%)", "cpu_play", "{:.2f}"),
    ("CPU, paused (%)", "cpu_pause", "{:.2f}"),
    ("Wakeups/s, playing", "wake_play", "{:.0f}"),
    ("Wakeups/s, paused", "wake_pause", "{:.1f}"),
    ("Start to ready (ms)", "ready", "{:.0f}"),
    ("Start to sound (ms)", "connected", "{:.0f}"),
    ("Quit while paused (s)", "quit_paused", "{:.2f}"),
    ("Quit while playing (s)", "quit_playing", "{:.2f}"),
]
print()
print("| | " + " | ".join(name for name, _ in BUILDS) + " |")
print("|---|" + "---|" * len(BUILDS))
for label, key, fmt in rows:
    scale = 1000 if key in ("ready", "connected") else 1
    cells = [fmt.format(statistics.median(r[key] for r in runs[name]) * scale) for name, _ in BUILDS]
    print(f"| {label} | " + " | ".join(cells) + " |")
