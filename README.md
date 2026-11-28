# lull

A small player for focus sounds on Linux. It plays one long Opus file, loops it with no gap, and resumes where you left off. Written in Zig.

lull was written in Rust first. That version, with its window, tray and media keys, is in this repo's history: the last Rust commit is `0f751cd`. The Zig port goes step by step.
**Step 1 of 4 is done: the audio core and terminal controls (`--no-window`).** The window, the tray and media keys come next.
Until then, `lull` without `--no-window` says so and exits, and the menu entry opens it in a terminal.

It uses the same files, state format, log format and command line as the Rust version, so it carries on where that one stopped.

## Needs
Linux with PipeWire, plus the system's `opusfile` and `pulseaudio-libs` (both loaded at run time, no -devel packages). Zig 0.17.1 to build.

## Build and run

```sh
zig build -Doptimize=safe
zig-out/bin/lull --no-window                 # the last sound, or the first .opus in ~/Music, paused
zig-out/bin/lull --no-window --at 47:26      # opens at that time
zig-out/bin/lull --no-window --play          # starts playing straight away
zig-out/bin/lull --no-window path/to/a.opus  # opens that file
scripts/install.sh                           # after scripts/check.sh: puts lull in ~/.local/bin and the app menu
```

| Key | Does |
|---|---|
| Space | Play or pause, with a 300 ms fade |
| Left, Right | 30 seconds back or forward |
| Down, Up | Quieter or louder |
| q, Ctrl+C | Fade out, remember the place, quit |

## If something breaks
lull keeps the last 7 days of logs in `~/.local/state/lull/logs/`, one file a day. They stay on your computer.

## Check

```sh
scripts/check.sh  # format, unit tests, build, program tests. Silent, about 15 s
scripts/e2e.sh    # the end-to-end suite from the Rust version, on a private sound server. Silent, about 3 min
scripts/stress.sh # 25 attacks, fails at 50 MB. Silent, about 15 min
scripts/bench.sh zig=zig-out/bin/lull  # memory, CPU, wakeups, start and quit, side by side. Silent
```

The scripts run against any build, including the Rust version from this repo's history, so both are held to the same checks. The Rust build passes the end-to-end suite and every program test but two: a failed last save, and a terminal that stops reading. Both are bugs found in review and fixed here.

## License
Free software: [GPL-3.0-only](LICENSE). Copyright (C) 2026 fakelozic. It comes with no warranty.
