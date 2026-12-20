"""The tray, media keys and single instance, against real KDE parts on private, invisible servers:
kded's tray watcher, Plasma's system tray widget (with its notifications), playerctl, and real clicks
through Mutter's remote desktop. Then floods and oversized messages on the bus. Ported from the Rust
version's desktop_e2e.py. Run it with scripts/desktop-e2e.sh.
"""
import os
import pathlib
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
import desk  # noqa: E402  (refuses to run outside the sandbox)
from desk import GLib, Gio, bus, np  # noqa: E402
from window_e2e import (LULL, NAME, OBJECT, OUT, PLAYER, RAIN, RATE, STATE, check, count, focused, fresh, log_events,  # noqa: E402
                        method, pss_mb, prop, results, set_prop, ticks, wait_for, window_pid, TICKS, LOGS)

KDE_ENV = {**os.environ, "QT_QUICK_BACKEND": "software", "LIBGL_ALWAYS_SOFTWARE": "1", "QT_QPA_PLATFORM": "wayland"}
WATCHER = "org.kde.StatusNotifierWatcher"
PAUSED_RING = (129, 139, 121)


def children(pid):
    found = []
    try:
        for task in pathlib.Path(f"/proc/{pid}/task").iterdir():
            found += [int(child) for child in (task / "children").read_text().split()]
    except OSError:
        pass
    return found


def lulls():
    return sorted(int(p.name) for p in pathlib.Path("/proc").iterdir() if p.name.isdigit()
                  and _cmd(p).startswith(b"/lull/zig-out/bin/lull") and b"--window" not in _cmd(p))


def _cmd(p):
    try:
        return (p / "cmdline").read_bytes()
    except OSError:
        return b""


def owned(name=NAME):
    return bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner",
                         GLib.Variant("(s)", (name,)), GLib.VariantType("(b)"), Gio.DBusCallFlags.NONE, 3000, None).unpack()[0]


def family(pid):
    total = 0.0
    for p in (pid, *children(pid)):
        try:
            total += pss_mb(p)
        except OSError:
            pass
    return total


def cpu(pid, seconds):
    a = ticks(pid)
    time.sleep(seconds)
    return (ticks(pid) - a) / TICKS / seconds * 100


def start_kded():
    return subprocess.Popen(["kded6"], env=KDE_ENV, stdout=subprocess.DEVNULL, stderr=open(OUT / "kded.log", "a"))


def pump(seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        while GLib.MainContext.default().iteration(False):
            pass
        time.sleep(0.02)


def launch(*args, log="lull.out"):
    return subprocess.Popen([LULL, *args], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=open(OUT / log, "a"))


def ended(proc, seconds=8):
    try:
        return proc.wait(seconds)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        return "hung"


def item_of(pid):
    return f"org.kde.StatusNotifierItem-{pid}-1"


def activate(pid):
    method("Activate", GLib.Variant("(ii)", (0, 0)), "org.kde.StatusNotifierItem", "/StatusNotifierItem", item_of(pid))


def focus_window(d):
    """Clicks the window and waits until lull knows it has focus: a busy machine can take a moment."""
    found = desk.find_window(d.shot())
    if found:
        d.click(found[0] + 120, found[1] + 340)  # on nothing (the ring plays or pauses)
        wait_for(focused, 5)
    return found


def main():
    config = pathlib.Path("/sandbox/home/.config")
    config.mkdir(parents=True, exist_ok=True)
    # Only the tray watcher: the other modules start things like Plasma's welcome screen.
    modules = [path.stem for path in pathlib.Path("/usr/lib64/qt6/plugins/kf6/kded").glob("*.so")]
    (config / "kded6rc").write_text("".join(f"[Module-{m}]\nautoload=false\n" for m in modules if m != "statusnotifierwatcher"))
    kded = start_kded()
    wait_for(lambda: owned(WATCHER), 8)
    widget = subprocess.Popen(["plasmawindowed", "org.kde.plasma.systemtray"], env=KDE_ENV, stdout=subprocess.DEVNULL,
                              stderr=open(OUT / "plasmawindowed.log", "w"))
    wait_for(lambda: owned("org.freedesktop.Notifications"), 10)
    time.sleep(3)
    subprocess.run(["pkill", "-f", "plasma-welcome"])
    d = desk.Desk()
    empty = d.shot()

    fresh()
    proc = launch()
    check("starts, with a bus name and a tray icon", wait_for(lambda: owned() and count("window.opened") >= 1, 6)
          and wait_for(lambda: any("online=true" in e["detail"] for e in log_events() if e["event"] == "tray.started"), 3))
    items = bus.call_sync(WATCHER, "/StatusNotifierWatcher", "org.freedesktop.DBus.Properties", "Get",
                          GLib.Variant("(ss)", (WATCHER, "RegisteredStatusNotifierItems")), GLib.VariantType("(v)"),
                          Gio.DBusCallFlags.NONE, 3000, None).unpack()[0]
    check("registered with KDE's real tray service", len(items) == 1, str(items))

    # Hide it, so Plasma's tray (under the window) can be seen and clicked.
    time.sleep(1)
    focus_window(d)
    activate(proc.pid)
    check("a tray click hides a focused window", wait_for(lambda: not children(proc.pid), 3) and proc.poll() is None)
    check("the first hide says so", wait_for(lambda: (STATE.parent / "tray-notice-shown").exists(), 3)
          and not count("tray.notice_failed"))
    time.sleep(1.5)
    shot = d.shot()
    desk.save_png(shot[260:820, 700:1220], OUT / "plasma-tray-notice.png")
    ours = np.argwhere(np.abs(shot.astype(int) - PAUSED_RING).max(2) <= 4)
    check("the paused ring shows in Plasma's own tray widget", len(ours) > 8, f"{len(ours)} px")
    icon = (int(ours[:, 1].mean()), int(ours[:, 0].mean())) if len(ours) else (854, 367)
    picture = shot[icon[1] - 16:icon[1] + 16, icon[0] - 16:icon[0] + 16]
    desk.save_png(picture.repeat(8, 0).repeat(8, 1), OUT / "plasma-tray-icon-x8.png")

    # Real clicks on Plasma's icon.
    d.move(*icon)
    time.sleep(0.2)
    d.button(True, 0x112)
    d.button(False, 0x112)
    check("middle-click plays", wait_for(lambda: prop("PlaybackStatus") == "Playing", 4))
    time.sleep(1.5)
    playing_icon = d.shot()[icon[1] - 16:icon[1] + 16, icon[0] - 16:icon[0] + 16]
    desk.save_png(playing_icon.repeat(8, 0).repeat(8, 1), OUT / "plasma-tray-icon-playing-x8.png")
    check("the icon changes while playing", not np.array_equal(picture, playing_icon))
    d.button(True, 0x112)
    d.button(False, 0x112)
    check("middle-click again pauses", wait_for(lambda: prop("PlaybackStatus") == "Paused", 4))
    before = prop("Volume")
    d.wheel(-1)
    check("scroll up is louder", wait_for(lambda: prop("Volume") > before + 0.001, 3), f"{before:.2f} to {prop('Volume'):.2f}")
    up = prop("Volume")
    d.wheel(1)
    check("scroll down is quieter", wait_for(lambda: prop("Volume") < up - 0.001, 3), f"{up:.2f} to {prop('Volume'):.2f}")
    opened = count("window.opened")
    time.sleep(0.4)
    d.click(*icon)
    check("a click on Plasma's icon brings the window back", wait_for(lambda: count("window.opened") > opened
                                                                       and len(children(proc.pid)) == 1, 4))
    check("the clicks really reached lull", count("tray.clicked") >= 2, str(count("tray.clicked")))

    # Media controls.
    check("playerctl sees it", "with thunder" in subprocess.run(["playerctl", "-p", "lull", "metadata"],
                                                                capture_output=True, text=True, timeout=5).stdout)
    subprocess.run(["playerctl", "-p", "lull", "play"], timeout=5)
    check("media key: play", wait_for(lambda: prop("PlaybackStatus") == "Playing", 4))
    time.sleep(1.5)
    seeked, changes = [], []
    bus.signal_subscribe(None, PLAYER, "Seeked", OBJECT, None, 0, lambda *a: seeked.append(a[5].unpack()[0]))
    bus.signal_subscribe(None, "org.freedesktop.DBus.Properties", "PropertiesChanged", OBJECT, None, 0,
                         lambda *a: changes.append(a[5].unpack()[1]))
    before = prop("Position")
    method("Seek", GLib.Variant("(x)", (60_000_000,)))
    pump(1.2)
    moved = prop("Position") - before
    check("Seek moves 60 s", abs(moved - 61_200_000) < 2_000_000, f"{moved / 1e6:.1f} s")
    check("and says so with Seeked", len(seeked) >= 1, str(len(seeked)))
    track = prop("Metadata")["mpris:trackid"]
    method("SetPosition", GLib.Variant("(ox)", (track, 1_000_000_000)))
    pump(0.8)
    check("SetPosition goes there", abs(prop("Position") - 1_000_800_000) < 2_000_000, f"{prop('Position') / 1e6:.1f} s")
    method("SetPosition", GLib.Variant("(ox)", ("/local/lull/track/99", 5_000_000)))
    time.sleep(0.6)
    check("SetPosition for a stale track is ignored", prop("Position") > 999_000_000)
    seeked.clear()
    pump(4)
    check("no Seeked during ordinary playing", not seeked, str(seeked))
    set_prop("Volume", GLib.Variant("d", 7.0))
    pump(1)
    check("Volume clamps at 100%", prop("Volume") == 1.0)
    check("and announces the change", any("Volume" in change for change in changes))
    set_prop("Volume", GLib.Variant("d", 0.45))
    for uri in ("file:///etc/passwd", "file:///sandbox/home/Music/lull/../../../../etc/passwd", "http://example.invalid/a.opus"):
        try:
            method("OpenUri", GLib.Variant("(s)", (uri,)))
            refused = False
        except GLib.Error as error:
            refused = "AccessDenied" in str(error)
        check("OpenUri refuses anything outside ~/Music/lull", refused, uri)
    check("still playing after all that", prop("PlaybackStatus") == "Playing")

    # Closing to the tray leaves the sound alone.
    paused_before, connected_before = count("audio.paused"), count("audio.connected")
    time.sleep(0.5)
    focus_window(d)
    activate(proc.pid)
    check("hiding leaves it in the tray", wait_for(lambda: not children(proc.pid), 3) and proc.poll() is None)
    time.sleep(1.5)
    check("hiding doesn't touch the sound", prop("PlaybackStatus") == "Playing"
          and (count("audio.paused"), count("audio.connected")) == (paused_before, connected_before))
    playing_cpu, playing_mb = cpu(proc.pid, 20), pss_mb(proc.pid)
    check("hidden and playing: 15 MB or less, under 3% CPU", playing_mb <= 15 and playing_cpu < 3,
          f"{playing_mb:.1f} MB, {playing_cpu:.2f}%")
    method("Pause")
    time.sleep(2.5)
    paused_cpu, paused_mb = cpu(proc.pid, 20), pss_mb(proc.pid)
    check("hidden and paused: 15 MB or less, under 0.3% CPU", paused_mb <= 15 and paused_cpu < 0.3,
          f"{paused_mb:.1f} MB, {paused_cpu:.2f}%")

    # A second launch.
    opened = count("window.opened")
    started = time.monotonic()
    second = subprocess.run([LULL], capture_output=True, text=True, timeout=8)
    took = (time.monotonic() - started) * 1000
    check("a second launch exits at once", second.returncode == 0 and took < 100, f"{took:.0f} ms")
    check("and brings the window back", wait_for(lambda: count("window.opened") > opened, 4) and len(lulls()) == 1)
    subprocess.run([LULL, "--play", "--at", "1:00:00"], capture_output=True, timeout=8)
    check("a second launch passes --play and --at",
          wait_for(lambda: prop("PlaybackStatus") == "Playing" and abs(prop("Position") - 3_601_000_000) < 4_000_000, 5))
    refused = subprocess.run([LULL, "/lull/tests/fixtures/noise.opus"], capture_output=True, text=True, timeout=8)
    check("a second launch can't open files outside ~/Music/lull", refused.returncode == 2 and "~/Music/lull" in refused.stderr,
          f"exit {refused.returncode}: {refused.stderr.strip()[:80]}")

    # A flood from another program.
    flood = [subprocess.Popen(["/usr/bin/python3", "-c",
                               "import sys\nsys.path.insert(0, '/usr/lib64/python3/site-packages')\n"
                               "from gi.repository import Gio, GLib\n"
                               "b = Gio.bus_get_sync(Gio.BusType.SESSION, None)\n"
                               f"for i in range(6000):\n    b.call('{NAME}', '{OBJECT}', '{PLAYER}', 'Seek', "
                               "GLib.Variant('(x)', (1000000,)), None, 0, -1, None, None)\n"
                               "b.flush_sync(None)\nimport time\ntime.sleep(3)\n"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for _ in range(4)]
    peak, deadline = 0.0, time.monotonic() + 25
    while time.monotonic() < deadline and any(p.poll() is None for p in flood):
        peak = max(peak, family(proc.pid))
        time.sleep(0.1)
    for p in flood:
        p.kill()
    check("24,000 calls at once stay under 50 MB", 0 < peak < 50, f"peak {peak:.1f} MB")
    check("and it still answers", wait_for(lambda: prop("PlaybackStatus") == "Playing", 8) and proc.poll() is None)

    # Big messages, at both of lull's names.
    targets = ((NAME, OBJECT, "local.lull.Control1"), (item_of(proc.pid), "/StatusNotifierItem", "org.kde.StatusNotifierItem"))
    (OUT / "big.py").write_text(
        "import sys, time\nsys.path.insert(0, '/usr/lib64/python3/site-packages')\nfrom gi.repository import Gio, GLib\n"
        "name, path, interface, size, many = sys.argv[1:6]\n"
        "bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)\n"
        "blob = GLib.Variant('(s)', ('x' * int(size),))\n"
        "for i in range(int(many)):\n"
        "    bus.call(name, path, interface, 'ProvideXdgActivationToken', blob, None, 0, 2000, None, None)\n"
        "    bus.flush_sync(None)\n"
        "time.sleep(1)\n")
    for name, path, interface in targets:
        for size, many in ((16 << 20, 3), (120_000, 800), (30_000, 4000), (300, 30_000)):
            sender = subprocess.Popen(["/usr/bin/python3", str(OUT / "big.py"), name, path, interface, str(size), str(many)],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            peak, deadline = 0.0, time.monotonic() + 25
            while time.monotonic() < deadline and sender.poll() is None:
                peak = max(peak, family(proc.pid))
                time.sleep(0.02)
            sender.kill()
            check(f"{many} messages of {size} bytes at {interface.split('.')[-1]} stay under 50 MB", 0 < peak < 50,
                  f"peak {peak:.1f} MB")
    check("the bus connection outlives oversized messages", wait_for(lambda: prop("PlaybackStatus") == "Playing", 8)
          and prop("Id", "org.kde.StatusNotifierItem", "/StatusNotifierItem", item_of(proc.pid)) == "lull")

    # Every kind of call, flat out, including the ones that start window processes.
    (OUT / "every.py").write_text(
        "import sys, time\nsys.path.insert(0, '/usr/lib64/python3/site-packages')\nfrom gi.repository import Gio, GLib\n"
        "which, name = sys.argv[1], sys.argv[2]\n"
        "bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)\n"
        "V = GLib.Variant\n"
        "calls = {\n"
        " 'Raise': ('/org/mpris/MediaPlayer2', 'org.mpris.MediaPlayer2', lambda: None),\n"
        " 'Show': ('/org/mpris/MediaPlayer2', 'local.lull.Control1', lambda: V('(sbxs)', ('t' * 256, False, -1, ''))),\n"
        " 'Activate': ('/StatusNotifierItem', 'org.kde.StatusNotifierItem', lambda: V('(ii)', (0, 0))),\n"
        " 'Scroll': ('/StatusNotifierItem', 'org.kde.StatusNotifierItem', lambda: V('(is)', (2147483647, 'vertical'))),\n"
        " 'GetLayout': ('/MenuBar', 'com.canonical.dbusmenu', lambda: V('(iias)', (0, -1, ['p' * 50] * 100))),\n"
        " 'GetAll': ('/org/mpris/MediaPlayer2', 'org.freedesktop.DBus.Properties', lambda: V('(s)', ('org.mpris.MediaPlayer2.Player',))),\n"
        " 'OpenUri': ('/org/mpris/MediaPlayer2', 'org.mpris.MediaPlayer2.Player', lambda: V('(s)', ('file:///' + 'a/' * 6000,)))}\n"
        "path, interface, body = calls[which]\n"
        "end = time.monotonic() + 8\n"
        "while time.monotonic() < end:\n"
        "    bus.call(name, path, interface, which, body(), None, 0, 2000, None, None)\n"
        "    bus.flush_sync(None)\n"
        "    time.sleep(0.0005)\n")
    for which in ("Raise", "Show", "Activate", "Scroll", "GetLayout", "GetAll", "OpenUri"):
        name = item_of(proc.pid) if which in ("Activate", "Scroll", "GetLayout") else NAME
        sender = subprocess.Popen(["/usr/bin/python3", str(OUT / "every.py"), which, name],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        peak, deadline = 0.0, time.monotonic() + 20
        while time.monotonic() < deadline and sender.poll() is None:
            peak = max(peak, family(proc.pid))
            time.sleep(0.01)
        sender.kill()
        time.sleep(2)
        check(f"a flood of {which} stays under 50 MB", 0 < peak < 50 and proc.poll() is None,
              f"peak {peak:.1f} MB, {len(children(proc.pid))} window processes after")
    check("and it still answers after every flood", wait_for(lambda: prop("PlaybackStatus") in ("Playing", "Paused"), 8))

    # The terminal it was started from closing.
    proc.send_signal(signal.SIGHUP)
    time.sleep(2)
    check("closing the terminal doesn't quit a tray app", proc.poll() is None and owned())
    size = sum(path.stat().st_size for path in LOGS.glob("*.log"))
    check("floods can't fill the log", size < 250_000, f"{size // 1024} KB")

    # Plasma restarting.
    kded.terminate()
    kded.wait(8)
    check("notices when the tray goes away", wait_for(lambda: count("tray.offline") > 0, 8))
    kded = start_kded()
    check("and comes back with it", wait_for(lambda: count("tray.online") > 0, 15))
    time.sleep(2)

    # Quitting, and launching again during the fade.
    method("Quit", None, "org.mpris.MediaPlayer2")
    again = launch(log="lull-again.out")
    code = ended(proc)
    check("Quit fades out and exits cleanly", code == 0 and count("shutdown.done") >= 1, str(code))
    check("launching during the fade starts a fresh one",
          wait_for(lambda: again.poll() is None and owned() and lulls() == [again.pid], 8), f"{lulls()} vs {again.pid}")
    again.send_signal(signal.SIGTERM)
    ended(again)
    time.sleep(1)

    # Five launches at the same moment.
    racers = [launch(log="racers.out") for _ in range(5)]
    time.sleep(5)
    running = [r for r in racers if r.poll() is None]
    check("five launches at once make one lull", len(running) == 1 and all(r.returncode == 0 for r in racers if r not in running),
          str([r.returncode for r in racers]))
    for r in running:
        r.send_signal(signal.SIGTERM)
        ended(r)
    time.sleep(1)

    # The tray menu's Quit.
    menu_run = launch()
    wait_for(lambda: owned() and owned(item_of(menu_run.pid)), 6)
    time.sleep(1.5)
    layout = method("GetLayout", GLib.Variant("(iias)", (0, -1, [])), "com.canonical.dbusmenu", "/MenuBar",
                    item_of(menu_run.pid), "(u(ia{sv}av))")[1][2]
    labels = {entry[1].get("label"): entry[0] for entry in layout}
    check("the menu has Play, Open lull and Quit", {"Play", "Open lull", "Quit"} <= set(labels), str(list(labels)))
    method("Event", GLib.Variant("(isvu)", (labels.get("Quit", 4), "clicked", GLib.Variant("s", ""), 0)),
           "com.canonical.dbusmenu", "/MenuBar", item_of(menu_run.pid))
    check("Quit in the menu works", ended(menu_run) == 0)
    errors = [e for e in log_events() if e["level"] == "error" and "~/Music/lull" not in e["detail"]]
    check("nothing went wrong in the log", not errors, str([(e["event"], e["detail"]) for e in errors][:4]))
    widget.terminate()
    kded.terminate()
    print(f"\n{sum(results)}/{len(results)} passed")
    sys.exit(0 if all(results) else 1)


if __name__ == "__main__":
    try:
        main()
    finally:
        import shutil
        shutil.copytree(LOGS, OUT / "logs", dirs_exist_ok=True)
