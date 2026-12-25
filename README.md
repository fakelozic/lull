# <img src="packaging/lull.svg" width="64" height="64" align="middle" alt=""> lull

> **Lull lives in [RyOS](https://github.com/fakelozic/ryos/tree/main/apps/lull) now**, with its whole history.
> New versions appear only there; this repository stays as it was on 25 December 2026.

lull loops a focus sound without gaps and remembers your position between sessions.
Play an Opus file from the window, control it with media keys or from the tray,
and keep a floating focus timer above your work.

**First run.** Put an `.opus` file in `~/Music/lull/` or pass a file path directly
with `lull path/to/sound.opus`. Press Space to play and **T** to open the timer.
To start a 30-minute session with a five-minute break, run `lull --focus 30/5`.

The window renders at the display's native resolution, including at fractional
scales. In local measurements, lull opened in about 30 ms and used about 10 MB
with the window open and 7 MB in the tray.

lull was written in Rust first, with Slint for the window. That version is in this repo's history: the last Rust commit is `0f751cd`.
This one uses the same files, state format, log format and command line, so it carries on where that one stopped.

## Needs
Linux with PipeWire and a Wayland desktop, plus the system's `opusfile` and `pulseaudio-libs` (both loaded at run time, no -devel packages). Zig 0.17.1 to build.
The window, the timer glass, the tray and media keys run on [zui](https://github.com/fakelozic/zui), a small Zig UI library for Wayland built from lull's own code. `zig build` fetches it the first time.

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
zig-out/bin/lull                 # opens the window: the last sound, or the first .opus in ~/Music/lull, paused
zig-out/bin/lull --at 47:26      # opens at that time
zig-out/bin/lull --play          # starts playing straight away
zig-out/bin/lull path/to/a.opus  # opens that file
zig-out/bin/lull --no-window     # terminal controls instead of the window
zig-out/bin/lull --timer         # opens the window at the focus timer
zig-out/bin/lull --focus 30/5    # starts a 30 minute focus with a 5 minute break now
```

| Key | Does |
|---|---|
| Space | Play or pause, with a 300 ms fade |
| Left, Right | 30 seconds back or forward |
| Down, Up | Quieter or louder |
| T | Open or close the Timer drawer |
| 0-9, Backspace, Delete, Home, End, Ctrl+A | Edit a timer field (a focused field takes every key but Tab and Escape) |
| Tab | Move between the controls |
| Escape | Close the Sounds list or the Timer drawer, or cancel a drag; with nothing open, put the window away |
| Ctrl+W | Put the window away |
| Ctrl+Q (also q or Ctrl+C in a terminal) | Fade out, remember the place, quit |

lull plays the `.opus` files in `~/Music/lull`, and nothing else in `~/Music`. Click the ring to play or pause (with the Sounds list or the Timer drawer open, a click there closes it instead).

The play button and the seek bar share one row, with the speaker at its end. Point at the speaker and the volume slider opens above it; it stays open while the pointer is on the speaker, the slider, or on its way from one to the other. The mouse wheel over the speaker opens it too and turns the volume up or down, 5% a notch.

The title and the name are Barlow Condensed (bundled). Everything else is Inter from your system, with even-width digits so the times don't shift as they count, and SemiBold for the `~/Music/lull` folder under the Sounds list. Without Inter, lull uses Noto Sans or DejaVu Sans.

The window has no title bar: hold any empty part of it, or the ring, and pull to move it. A click on the ring still plays or pauses.

Putting the window away (Escape, Ctrl+W, or a click on the tray icon) keeps lull in the tray, playing or paused. So does closing the terminal it was started from.
Running `lull` again brings it back (`--play`, `--at`, `--timer`, `--focus` and a file in ~/Music/lull pass through). It always starts paused.

| Tray | Does |
|---|---|
| Click | Hide the window, or bring it to the front |
| Middle-click | Play or pause |
| Scroll | Volume |
| Right-click | Play/Pause, Pause/Resume timer and Stop timer (while a timer runs), Open lull, Quit |

Media keys, Plasma's media widget and `playerctl -p lull` work too.
Where there is no tray, closing the window quits.

## The focus timer
**Timer ▾** at the top right opens the drawer: three slots of focus and break minutes (1 to 999), each with its own Play, saved as you type.
A running timer shows its time in that pill and in a small glass that floats at the top of the screen, over every window. Clicks pass through the glass, except while lull's window is open: then it can be dragged, and it remembers its place on each monitor. The glass and the window follow Plasma's light or dark colours.
When a focus ends, a chime plays and a popup says so for 2 seconds. The break's end does the same, and the timer stops.

**Link sound** (on unless you turn it off): starting a focus plays the sound, pausing or resuming the focus pauses or resumes it, and the break pauses it. What you play or pause by hand counts until the timer's next step. Stop leaves the sound as it is.
With no timer running the glass is closed and the timer costs nothing: no connection, no memory, no wake-ups. A timer that is running when lull quits carries on when it is back.
The slots are kept in `~/.local/state/lull/slots`. On first run lull takes tomat's slots and glass place if it finds them. The glass needs a desktop with layer-shell (Plasma, Sway, Hyprland). Elsewhere the timer still runs in the window and the tray.

## If something breaks
lull keeps the last 7 days of logs in `~/.local/state/lull/logs/`, one file a day. They stay on your computer.

## Check

```sh
scripts/check.sh      # format, unit tests, build, program tests. Silent, about 15 s
scripts/e2e.sh        # the sound, end to end, on a private sound server. Silent, about 3 min
scripts/window-e2e.sh # both processes, the tray and media keys, on a private display, bus and sound server. Silent and invisible, under 1 min
scripts/glass-sandbox.sh # the timer's floating glass on a private KWin, with its memory and wake-ups. Silent and invisible, under 1 min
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
The bundled font, Barlow Condensed, is under the SIL Open Font License 1.1: see [assets/LICENSES.txt](assets/LICENSES.txt).
