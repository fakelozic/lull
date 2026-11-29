# lull

A small, calm player for focus sounds on Linux. It plays one long Opus file, loops it with no gap, and resumes where you left off. Written in Zig.
It has a window with a ring that moves with the sound, a tray icon, and media keys.
Costs about 10 MB with the window and 7 MB in the tray. Opens in about 30 ms. Everything, the ring included, is drawn at your display's real resolution, so it stays sharp at 125%, 150% or 200%.

lull was written in Rust first, with Slint for the window. That version is in this repo's history: the last Rust commit is `0f751cd`.
This one uses the same files, state format, log format and command line, so it carries on where that one stopped.

## Needs
Linux with PipeWire and a Wayland desktop, plus the system's `opusfile` and `pulseaudio-libs` (both loaded at run time, no -devel packages). Zig 0.17.1 to build.
No toolkit: the window, its fonts and the D-Bus parts are drawn and spoken by lull itself.

## Install
Build and check it first (below), then install. Open **lull** from the app menu, or type `lull` in a terminal.

```sh
scripts/install.sh              # program, menu entry and icon, for this user. No sudo, no autostart
scripts/install.sh --uninstall  # removes those three. Keeps music, saved place and logs
```

A rebuild does not update the installed copy: run the installer again, then quit and reopen lull.

## Build and run

```sh
zig build -Doptimize=safe
zig-out/bin/lull                 # opens the window: the last sound, or the first .opus in ~/Music, paused
zig-out/bin/lull --at 47:26      # opens at that time
zig-out/bin/lull --play          # starts playing straight away
zig-out/bin/lull path/to/a.opus  # opens that file
zig-out/bin/lull --no-window     # terminal controls instead of the window
```

| Key | Does |
|---|---|
| Space | Play or pause, with a 300 ms fade |
| Left, Right | 30 seconds back or forward |
| Down, Up | Quieter or louder |
| Tab | Move between the controls |
| Escape | Close the Sounds list, or cancel a drag |
| Ctrl+Q (also q or Ctrl+C in a terminal) | Fade out, remember the place, quit |

Closing the window keeps it in the tray, playing or paused. So does closing the terminal it was started from.
Running `lull` again brings it back (`--play`, `--at` and a file in ~/Music pass through). It always starts paused.

| Tray | Does |
|---|---|
| Click | Hide the window, or bring it to the front |
| Middle-click | Play or pause |
| Scroll | Volume |
| Right-click | Play/Pause, Open lull, Quit |

Media keys, Plasma's media widget and `playerctl -p lull` work too.
Where there is no tray, closing the window quits.

## If something breaks
lull keeps the last 7 days of logs in `~/.local/state/lull/logs/`, one file a day. They stay on your computer.

## Check

```sh
scripts/check.sh      # format, unit tests, build, program tests. Silent, about 15 s
scripts/e2e.sh        # the sound, end to end, on a private sound server. Silent, about 3 min
scripts/window-e2e.sh # both processes, the tray and media keys, on a private display, bus and sound server. Silent and invisible, under 1 min
scripts/desktop-e2e.sh # the tray, media keys and second launches against real KDE parts (kded, Plasma's tray), plus D-Bus floods. Silent and invisible, about 4 min
scripts/stress.sh     # 25 attacks in terminal mode, fails at 50 MB. Silent, about 15 min
scripts/window-stress.sh # 14 attacks with the window open, fails at 50 MB. Silent and invisible, about 12 min
scripts/bench.sh zig=zig-out/bin/lull  # memory, CPU, wakeups, start and quit, side by side. Silent
scripts/memory-check.sh # Valgrind memcheck, ThreadSanitizer and glibc malloc checks on both processes. Silent and invisible, about 45 min
zig build test -Doptimize=ReleaseSafe -Dfuzz-rounds=100000 # the fuzz tests in earnest (-Dtest-filter=... picks tests)
LULL_SCREEN=3840x2160 scripts/window-stress.sh 60 scale_3 # the window at 3x on a 4K screen, within the 50 MB budget
```

`window-e2e.sh` uses a headless Mutter: it really draws, so the frame rate and CPU it measures are real. Pointer and keys go in through its remote desktop and pictures come out of its screen cast, so the window is used the way a person uses it. A stand-in tray and notification server on a private bus log every call lull makes. [LEARNINGS.md](LEARNINGS.md) has the side by side numbers against the Rust version.

## License
Free software: [GPL-3.0-only](LICENSE). Copyright (C) 2026 fakelozic. It comes with no warranty.
