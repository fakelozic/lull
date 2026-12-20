"""Memory checking of both processes, the way C and C++ programs are checked: the same scenario runs
under Valgrind's memcheck (use after free, reads of uninitialised memory, bad frees, leaks), under
ThreadSanitizer (races between the main, audio and bus threads), or plain with glibc's malloc
checks on. It walks every path that frees or hands over memory: windows opened, hidden, replaced,
killed and frozen, sounds switched, second launches, and the bus attacked with malformed calls.

Run it with scripts/memory-check.sh, which builds the binaries and reads the reports.
"""
import os
import pathlib
import random
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402  (refuses to run outside the sandbox)
from desk import GLib, Gio, bus  # noqa: E402
import window_e2e as t  # noqa: E402

MODE = sys.argv[1]  # memcheck, tsan or malloc
BIN = sys.argv[2]
OUT = pathlib.Path("/out")
SLOW = 25 if MODE == "memcheck" else 4  # How much longer everything takes under the tool.
random.seed(7)


def command(*args):
    if MODE == "memcheck":
        return ["valgrind", "--tool=memcheck", "--trace-children=yes", "--track-origins=yes", "--leak-check=full",
                "--show-leak-kinds=definite,indirect", "--errors-for-leak-kinds=definite", "--num-callers=40",
                "--track-fds=bad", "--child-silent-after-fork=yes", "--log-file=/out/valgrind-%p.log", BIN, *args]
    return [BIN, *args]


def environment():
    env = dict(os.environ)
    if MODE == "tsan":
        env["TSAN_OPTIONS"] = "log_path=/out/tsan halt_on_error=0 second_deadlock_stack=1 history_size=4"
    if MODE == "malloc":
        # Freed memory is filled with garbage and the heap is checked on every call.
        env["GLIBC_TUNABLES"] = "glibc.malloc.check=3:glibc.malloc.perturb=165:glibc.malloc.tcache_count=0"
    return env


def launch(*args):
    return subprocess.Popen(command(*args), env=environment(), stdin=subprocess.DEVNULL,
                            stdout=open(OUT / "lull.out", "a"), stderr=subprocess.STDOUT)


def note(text):
    print(f"[{MODE}] {text}", flush=True)


def safe(fn, *args):
    try:
        return fn(*args)
    except GLib.Error as error:
        return error


def window_pid():
    return t.window_pid()


def item():
    calls = t.desktop_calls("RegisterStatusNotifierItem")
    return calls[0]["sender"] if calls else None


def activate():
    name = item()
    if name:
        safe(t.method, "Activate", GLib.Variant("(ii)", (0, 0)), "org.kde.StatusNotifierItem", "/StatusNotifierItem", name)


def raw_calls(count):
    """Malformed and edge-case calls, sent without waiting for answers."""
    V = GLib.Variant
    calls = [
        ("/org/mpris/MediaPlayer2", t.PLAYER, "Seek", V("(x)", (-(2 ** 63),))),
        ("/org/mpris/MediaPlayer2", t.PLAYER, "Seek", V("(x)", (2 ** 63 - 1,))),
        ("/org/mpris/MediaPlayer2", t.PLAYER, "SetPosition", V("(ox)", ("/local/lull/track/1", 2 ** 62))),
        ("/org/mpris/MediaPlayer2", t.PLAYER, "OpenUri", V("(s)", ("file:///" + "a/" * 2000,))),
        ("/org/mpris/MediaPlayer2", t.PLAYER, "OpenUri", V("(s)", ("file:///sandbox/home/Music/lull/%00x.opus",))),
        ("/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "Set",
         V("(ssv)", (t.PLAYER, "Volume", V("d", float("nan"))))),
        ("/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "Set",
         V("(ssv)", (t.PLAYER, "Volume", V("s", "loud")))),
        ("/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "Get", V("(ss)", ("x" * 300, "y" * 300))),
        ("/org/mpris/MediaPlayer2", "local.lull.Control1", "Show", V("(sbxs)", ("t" * 300, True, -5, "/etc/passwd"))),
        ("/org/mpris/MediaPlayer2", "local.lull.Control1", "Show", V("(sbxs)", ("", False, 2 ** 62, ""))),
        ("/MenuBar", "com.canonical.dbusmenu", "GetLayout", V("(iias)", (-7, 2 ** 31 - 1, ["label"] * 300))),
        ("/MenuBar", "com.canonical.dbusmenu", "GetGroupProperties", V("(aias)", ([], []))),
        ("/MenuBar", "com.canonical.dbusmenu", "EventGroup",
         # Every item but 4, which is Quit: quitting is the last step, not part of the flood.
         V("(a(isvu))", ([(i, "clicked", V("as", ["x"] * 10), 0) for i in range(-2, 9) if i != 4],))),
        ("/MenuBar", "com.canonical.dbusmenu", "AboutToShowGroup", V("(ai)", (list(range(-50, 50)),))),
        ("/StatusNotifierItem", "org.kde.StatusNotifierItem", "Scroll", V("(is)", (-(2 ** 31), "vertical"))),
        ("/StatusNotifierItem", "org.kde.StatusNotifierItem", "ProvideXdgActivationToken", V("(s)", ("k" * 4000,))),
        ("/StatusNotifierItem", "org.freedesktop.DBus.Properties", "GetAll", V("(s)", ("org.kde.StatusNotifierItem",))),
    ]
    name = item()
    for i in range(count):
        path, interface, member, args = random.choice(calls)
        dest = name if path in ("/MenuBar", "/StatusNotifierItem") else t.NAME
        if dest:
            bus.call(dest, path, interface, member, args, None, Gio.DBusCallFlags.NONE, 30_000, None, None, None)
    bus.flush_sync(None)


def main():
    fake = subprocess.Popen(["/usr/bin/python3", "/lull/tests/e2e/fake_desktop.py"])
    t.wait_for(lambda: (OUT / "desktop.log").exists(), 5)
    time.sleep(0.5)
    music = pathlib.Path("/sandbox/home/Music/lull")
    t.fresh()
    d = desk.Desk()
    lull = launch()
    note("starting")
    if not t.wait_for(lambda: t.count("window.first_frame") >= 1, 6 * SLOW):
        # Without a window most of the scenario tests nothing.
        (OUT / "exit-code").write_text("the window never drew")
        sys.exit(1)
    t.wait_for(item, 3 * SLOW)

    note("playing with the window open")
    safe(t.method, "Play")
    time.sleep(SLOW)

    note("clicks and keys: Sounds list, switches, drags")
    for _ in range(4):
        found = desk.find_window(d.shot())
        if not found:
            time.sleep(SLOW / 4)
            continue
        x0, y0 = found
        d.click(x0 + 300, y0 + 327)
        time.sleep(SLOW / 5)
        d.key(108)
        d.key(28)
        time.sleep(SLOW / 5)
        d.drag(x0 + 110, y0 + 414, x0 + 190, y0 + 414)
        # The speaker opens the volume panel; a drag along it, then the wheel on the speaker.
        d.move(x0 + 326, y0 + 414)
        time.sleep(SLOW / 10)
        d.drag(x0 + 200, y0 + 369, x0 + 280, y0 + 369)
        d.move(x0 + 326, y0 + 414)
        d.wheel(-2)
        d.key(57)
        time.sleep(SLOW / 10)
        d.key(57)

    note("hide and show from the tray, fast, while the window talks")
    for i in range(30):
        found = desk.find_window(d.shot()) if i % 5 == 0 else None
        if found:
            d.click(found[0] + 120, found[1] + 340)  # on nothing (the ring plays or pauses)
        activate()
        time.sleep(random.choice([0.0, 0.05, 0.3, SLOW / 10]))
        activate()
        time.sleep(random.choice([0.0, 0.05, 0.3]))

    note("second launches")
    for _ in range(3):
        subprocess.run(command("--play"), env=environment(), capture_output=True, timeout=30 * SLOW)
        time.sleep(SLOW / 5)

    note("a crashed window, twice")
    for _ in range(2):
        victim = t.wait_for(window_pid, 6 * SLOW)
        if victim:
            os.kill(victim, signal.SIGKILL)
        time.sleep(SLOW / 2)

    note("a frozen window")
    victim = t.wait_for(window_pid, 6 * SLOW)
    if victim:
        os.kill(victim, signal.SIGSTOP)
        time.sleep(4 + SLOW / 4)
        try:
            os.kill(victim, signal.SIGCONT)
        except ProcessLookupError:
            pass
    time.sleep(SLOW / 2)

    note("malformed and edge-case bus calls")
    raw_calls(400 if MODE == "memcheck" else 3000)
    time.sleep(SLOW)
    # The flood must not have ended it: it is still running and still answers.
    def answers():
        reply = safe(t.method, "Get", GLib.Variant("(ss)", (t.PLAYER, "PlaybackStatus")), "org.freedesktop.DBus.Properties")
        return lull.poll() is None and not isinstance(reply, GLib.Error)
    alive = bool(t.wait_for(answers, 4 * SLOW))
    note(f"alive after the flood: {alive}")
    if not alive:
        (OUT / "exit-code").write_text("died during the flood")
        sys.exit(1)

    note("quitting")
    safe(t.method, "Quit", None, "org.mpris.MediaPlayer2")
    try:
        code = lull.wait(30 * SLOW)
    except subprocess.TimeoutExpired:
        lull.kill()
        code = "hung"
    note(f"lull exited: {code}")
    time.sleep(2)
    fake.terminate()
    (OUT / "exit-code").write_text(str(code))
    import shutil
    shutil.copytree(t.LOGS, OUT / "logs", dirs_exist_ok=True)
    print(f"events: restarted={t.count('window.restarted')} opened={t.count('window.opened')} "
          f"stuck={t.count('window.stuck')} switched={t.count('track.switched')} panics={t.count('process.panic')}")


if __name__ == "__main__":
    main()
