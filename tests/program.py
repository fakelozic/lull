"""The real program as a child process: signals, saving, the lock and failure paths.

    python3 -I tests/program.py BINARY

The Rust Lull's tests/program.rs, case for case, so it can run against either version.
Every child gets a private runtime folder and a dead PULSE_SERVER, so none can reach the speakers.
Standard library only.
"""
import json
import os
import pathlib
import queue
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time

BINARY = os.path.abspath(sys.argv[1])
FIXTURE = pathlib.Path(__file__).resolve().parent / "fixtures" / "noise.opus"
WORK = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else pathlib.Path(BINARY).parent.parent / "program-tests").resolve()
RATE = 48000
results = []


class Sandbox:
    def __init__(self, name, with_track=True):
        self.root = WORK / name
        shutil.rmtree(self.root, ignore_errors=True)
        for folder in ("home/Music/lull", "run", "state"):
            (self.root / folder).mkdir(parents=True)
        (self.root / "run").chmod(0o700)
        if with_track:
            shutil.copy(FIXTURE, self.root / "home/Music/lull/noise.opus")

    def env(self):
        return {
            "PATH": "/usr/bin",
            "HOME": str(self.root / "home"),
            "XDG_STATE_HOME": str(self.root / "state"),
            "XDG_RUNTIME_DIR": str(self.root / "run"),
            "PULSE_SERVER": "unix:/nonexistent/pulse",
            "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent",
        }

    def start(self, *args, env=None):
        return Running(self, args, env)

    def saved(self):
        text = (self.root / "state/lull/state").read_bytes()
        position = int(re.search(rb"position=(\d+)", text)[1])
        volume = int(re.search(rb"volume=(\d+)", text)[1])
        return position, volume

    def log(self):
        lines = []
        for path in (self.root / "state/lull/logs").iterdir():
            assert path.stat().st_mode & 0o777 == 0o600, f"{path.name} is not private"
            for line in path.read_text().splitlines():
                lines.append(json.loads(line))
        return lines


class Running:
    def __init__(self, sandbox, args, env):
        environment = sandbox.env()
        environment.update(env or {})
        self.proc = subprocess.Popen(
            ["prlimit", "--core=1:1", "--", BINARY, "--no-window", *args],
            env=environment, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.lines = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stderr:
            self.lines.put(line.decode(errors="replace"))

    def expect(self, text):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                line = self.lines.get(timeout=max(0.01, deadline - time.monotonic()))
            except queue.Empty:
                break
            if text in line:
                return
        raise AssertionError(f"never logged {text}")

    def press(self, keys):
        self.proc.stdin.write(keys)
        self.proc.stdin.flush()

    def signal(self, name):
        self.proc.send_signal(getattr(signal, f"SIG{name}"))

    def exit_code(self):
        return self.proc.wait(7)

    def kill(self):
        self.proc.kill()
        self.proc.wait()


def test(function):
    try:
        function()
        results.append(True)
        print(f"PASS  {function.__name__}", flush=True)
    except Exception as error:
        results.append(False)
        print(f"FAIL  {function.__name__}  {type(error).__name__}: {error}", flush=True)
    return function


@test
def each_stop_signal_saves_and_exits_cleanly():
    for name in ("TERM", "INT", "HUP"):
        sandbox = Sandbox(f"signal-{name}")
        app = sandbox.start("--at", "0:07")
        app.expect("app.ready")
        app.signal(name)
        app.expect("shutdown.start")
        app.expect("shutdown.done")
        assert app.exit_code() == 0
        assert sandbox.saved()[0] == 7 * RATE


@test
def restores_the_place_and_volume():
    sandbox = Sandbox("restore")
    app = sandbox.start("--at", "0:03")
    app.expect("app.ready")
    app.press(b"\x1b[A\x1b[A\x1b[Bq")
    assert app.exit_code() == 0
    again = sandbox.start()
    again.expect("app.ready at=0:03")
    again.press(b"q")
    assert again.exit_code() == 0
    assert sandbox.saved() == (3 * RATE, 25)


@test
def kill_9_leaves_the_last_save_intact():
    sandbox = Sandbox("kill")
    first = sandbox.start("--at", "0:05")
    first.expect("app.ready")
    first.press(b"q")
    assert first.exit_code() == 0
    second = sandbox.start()
    second.expect("app.ready at=0:05")
    second.kill()
    third = sandbox.start()
    third.expect("app.ready at=0:05")
    third.kill()


@test
def without_a_sound_server_it_retries_and_still_quits_fast():
    sandbox = Sandbox("no-server")
    app = sandbox.start("--play", "--at", "0:04")
    app.expect("Trying again in 250 ms")
    app.expect("Trying again in 1000 ms")
    before = time.monotonic()
    app.press(b"q")
    assert app.exit_code() == 0
    took = time.monotonic() - before
    assert took < 0.7, f"took {took:.2f} s"
    assert sandbox.saved()[0] == 4 * RATE, "must not advance when nothing is heard"


@test
def pause_stops_the_retries():
    sandbox = Sandbox("pause-retry")
    # A sound server that hangs up at once. Counting its callers is the only honest proof: main hides
    # "lost" lines while paused, so their absence would prove nothing.
    path = sandbox.root / "run/hangup"
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(str(path))
    server.listen(16)
    calls = [0]

    def serve():
        while True:
            try:
                caller, _ = server.accept()
            except OSError:
                return
            calls[0] += 1
            caller.close()

    threading.Thread(target=serve, daemon=True).start()
    app = sandbox.start("--play", env={"PULSE_SERVER": f"unix:{path}"})
    app.expect("Trying again in 500 ms")
    app.press(b" ")
    app.expect("audio.paused")
    time.sleep(0.3)  # An attempt already under way may still land.
    paused = calls[0]
    assert paused >= 1, "never reached the fake server, so this would prove nothing"
    time.sleep(2.5)
    assert calls[0] == paused, "kept connecting while paused"
    app.kill()
    server.close()


@test
def a_pipe_in_place_of_the_state_cannot_hang_startup():
    sandbox = Sandbox("pipe-state")
    (sandbox.root / "state/lull").mkdir(parents=True)
    for name in ("state", "running"):
        os.mkfifo(sandbox.root / "state/lull" / name)
    app = sandbox.start()
    app.expect("app.ready")
    app.press(b"q")
    assert app.exit_code() == 0


@test
def the_log_says_what_ran_and_what_stopped_it():
    sandbox = Sandbox("log")
    app = sandbox.start("--at", "0:06")
    app.expect("app.ready")
    app.signal("TERM")
    assert app.exit_code() == 0
    log = sandbox.log()

    def detail(event):
        for line in log:
            if line["event"] == event:
                return line["detail"]
        raise AssertionError(f"no {event}")

    assert "version=" in detail("app.start")
    assert detail("track.loaded").startswith("path=~/Music/lull/"), "the home folder must be hidden"
    assert "SIGTERM" in detail("shutdown.start")
    detail("shutdown.done")


@test
def a_killed_run_is_reported_by_the_next_one():
    sandbox = Sandbox("died")
    first = sandbox.start()
    first.expect("app.ready")
    first.kill()
    second = sandbox.start()
    second.expect("app.previous_run_died")
    second.press(b"q")
    assert second.exit_code() == 0
    third = sandbox.start()
    third.expect("app.ready")
    third.press(b"q")
    assert third.exit_code() == 0
    died = sum(1 for line in sandbox.log() if line["event"] == "app.previous_run_died")
    assert died == 1, "a clean run must not look like a death"


@test
def old_logs_are_deleted_at_start():
    sandbox = Sandbox("old-logs")
    logs = sandbox.root / "state/lull/logs"
    logs.mkdir(parents=True)
    (logs / "lull-2020-01-01.log").write_text("{}\n")
    (logs / "notes.txt").write_text("keep")
    app = sandbox.start()
    app.expect("app.ready")
    app.kill()
    assert not (logs / "lull-2020-01-01.log").exists()
    assert (logs / "notes.txt").exists()


@test
def an_unwritable_log_never_stops_the_app():
    sandbox = Sandbox("no-log")
    (sandbox.root / "state/lull").mkdir(parents=True)
    (sandbox.root / "state/lull/logs").write_text("a file where the folder goes")
    app = sandbox.start()
    app.expect("app.ready")
    app.press(b"q")
    assert app.exit_code() == 0


@test
def only_one_copy_runs():
    sandbox = Sandbox("lock")
    first = sandbox.start()
    first.expect("app.ready")
    second = sandbox.start()
    second.expect("already running")
    assert second.exit_code() == 2
    first.kill()


@test
def an_empty_music_folder_gets_a_plain_message():
    sandbox = Sandbox("empty", with_track=False)
    app = sandbox.start()
    app.expect("there are no .opus files in")
    assert app.exit_code() == 1


@test
def a_damaged_state_file_starts_fresh():
    sandbox = Sandbox("damaged")
    (sandbox.root / "state/lull").mkdir(parents=True)
    (sandbox.root / "state/lull/state").write_bytes(b"garbage")
    app = sandbox.start()
    app.expect("state.reset")
    app.expect("app.ready at=0:00")
    app.kill()


# ---- Beyond the Rust version: found in review, so the Rust build is expected to fail these. ----

@test
def a_failed_last_save_is_an_error():
    sandbox = Sandbox("save-fails")
    app = sandbox.start("--at", "0:02")
    app.expect("app.ready")
    folder = sandbox.root / "state/lull"
    folder.chmod(0o500)
    try:
        app.press(b"q")
        app.expect("Can't save where you left off")
        assert app.exit_code() == 1, "a lost save must not look like a clean quit"
    finally:
        folder.chmod(0o700)


@test
def any_file_name_keeps_the_log_valid():
    sandbox = Sandbox("odd-name", with_track=False)
    odd = os.path.join(os.fsencode(sandbox.root / "home/Music/lull"), b"\xff rain \xe2\x82.opus")
    shutil.copy(FIXTURE, odd)
    app = sandbox.start()
    app.expect("app.ready")
    app.press(b"q")
    assert app.exit_code() == 0
    for path in (sandbox.root / "state/lull/logs").iterdir():
        for line in path.read_bytes().decode("utf-8").splitlines():
            json.loads(line)


@test
def a_terminal_that_stops_reading_cannot_block_quit():
    import pty
    sandbox = Sandbox("stuck-tty")
    leader, follower = pty.openpty()
    # Fill the terminal's buffer, then never read it again: a frozen terminal window.
    os.set_blocking(follower, False)
    try:
        while True:
            os.write(follower, b"x" * 1024)
    except BlockingIOError:
        pass
    os.set_blocking(follower, True)
    environment = sandbox.env()
    proc = subprocess.Popen(["prlimit", "--core=1:1", "--", BINARY, "--no-window", "--play", "--at", "0:09"],
                            env=environment, stdin=follower, stdout=follower, stderr=subprocess.DEVNULL)
    time.sleep(1.5)
    proc.send_signal(signal.SIGTERM)
    try:
        code = proc.wait(7)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        code = "hung"
    os.close(leader)
    os.close(follower)
    assert code == 0, f"exit {code}"
    assert sandbox.saved()[0] == 9 * RATE


shutil.rmtree(WORK, ignore_errors=True)
print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
