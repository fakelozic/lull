# What porting Lull from Rust to Zig taught me

Written while porting, newest at the bottom of each section. Versions: Zig 0.17.1 and the Rust Lull's pinned toolchain.

## Before writing a line

- **The Rust Lull has two kinds of dependencies.** The system C libraries (libopusfile, libpulse) are loaded at run time in both versions, so the audio path is the same code underneath. The Rust crates (Slint, zbus, ksni, anyhow, the mpsc channels) have no Zig version, so I write those parts myself: queues now, the window and D-Bus later.
- **Unlike tomat, this port links glibc.** `dlopen` needs the system's dynamic loader, so a static build without libc can't load libpulse. The binary depends only on `libc.so.6`. Everything else is opened by name at run time, and a missing library gets a plain message instead of a loader error.
- **The Rust tests became the spec.** The end-to-end suite (`tests/e2e/e2e.py`) drives the binary from outside, so it ran unchanged apart from the binary's path. The 13 program tests were Rust (`tests/program.rs`) and became a Python script that runs against either build.

## Step 1: audio core and terminal mode

- **Every check passes on both versions:** 65 unit tests (the 20 engine tests and every decoder test ported case for case), 13 program tests and 30 end-to-end checks. The end-to-end checks cover bit-exact output against a reference decode, a gapless loop, following the default device, a sound server restart and freeze, unplugging, and no device at all.
- **Same suite, side by side** (step 1 only. The Rust numbers include a binary that also carries the window and tray, so wait for step 4 before reading much into size):

  | | Rust | Zig |
  |---|---|---|
  | Memory, paused (PSS) | 6.4 MB | 3.9 MB |
  | Memory, playing (PSS) | 6.9 MB | 4.4 MB |
  | CPU, playing | 1.40% | 1.12% |
  | Quit while paused | 0.22 s | 0.02 s |
  | Quit with a frozen sound server | 3.27 s | 0.03 s |
  | Binary | 20.7 MB | 0.75 MB |
  | Source lines (Rust includes the window and tray) | ~8,000 | ~4,900 |

- **Zig 0.17 has no `std.Thread.Mutex`.** Locks moved into `std.Io`, which wants an `Io` instance threaded through every call. For a program that doesn't otherwise use `std.Io`, a 40-line futex mutex (the classic three-state one) was simpler. Rust's `std::sync::Mutex` just works.
- **No channels either.** Rust's `mpsc` became a fixed ring buffer behind that mutex, plus an `eventfd` the reader can `poll`. Main now sleeps in one `poll` on a signalfd, its inbox and stdin. The Rust version reads keys on their own thread and sets a flag from the signal handler (`signal-hook`) that main checks between events. One fewer thread, and a signal wakes main at once.
- **Errors carry no words, and there are threads now.** tomat kept the last failure's text in a global, which was fine single-threaded. Here each thread has its own (`threadlocal var last` in `why.zig`), and the error set names the kind (usage, library, track, no device, output, state) so the exit code and wording match Rust's `Display`.
- **A thread stack smaller than 256 KB fails to start, and the failure looks like a crash.** Zig 0.17 puts each thread's crash-handler signal stack (`std.options.signal_stack_size`, 256 KB) in thread-local storage, and glibc carves TLS out of the thread's own stack. A 128 KB stack made `pthread_create` return `EINVAL`, which `std.Thread.spawn` reports as `unreachable`: a panic at startup with no hint about the stack. Every thread now gets 512 KB or more, with a comment saying why.
- **`@min` narrows its result type.** `@min(wanted, 1920)` with a runtime `usize` gives a `u11`, since that's all the result can hold. Then `count * 2` is a `u11` multiply, which overflowed in the audio thread. Safe builds caught it, as an "integer overflow" panic the first time the sandbox played audio. The fix is to type the result: `const count: usize = @min(wanted, chunk);`. Rust's `min` keeps the operand type.
- **`dlsym` by field name.** One generic `Library(Api, "libpulse.so.0")` walks the struct's fields at compile time and looks up a symbol for each, so a C API binding is just a struct of function pointer types. Rust does it with `libloading` plus a `macro_rules!` that writes the struct and the loader. Zig needs no macro, because the struct is the declaration.
- **Bugs the tests caught on the first runs:** the two above, a relative test path that made every program test fail against both builds (the script's fault, not the app's), and a few renamed Zig 0.17 APIs (`O.PATH` is now a flag rather than an access mode, and `LOCK` lives in `std.posix`). None of the 30 end-to-end checks needed a change to the logic itself.

## Step 1b: review, pressure test and optimisation

- **An outside review (another model, reading both versions) found three real bugs, each now a test in `tests/program.py`.** Each test fails on the earlier Zig build and passes now. A terminal that stops reading (a frozen window, a hung ssh link) blocked main on its status line, so signals and the last save waited forever; writes now go out only when the terminal has room. A last save that failed (a full disk) still exited 0; now it exits 1 and says why. A file name with bytes that are not UTF-8 made the JSON log unreadable; they become U+FFFD now. The Rust version has the first two as well, but Rust's `&str` rules out the third: a type that must be valid UTF-8 is a guarantee Zig's `[]const u8` doesn't give.
- **The pressure test (`scripts/stress.sh`, 25 attacks in terminal mode) passes on Zig, and peaked at 4.6 MB** against the 50 MB limit. The attacks: a two-minute soak, 1.8 million keys in 20 s, 50 MB of random bytes on stdin, a 1.2 s loop, 30 freezes, 6 server restarts, a frozen server, cover art up to 120 MB, up to 50,000 chained streams, 255 channels, random bytes, a 3 GB sparse file, a cut-off file, a file rewritten and deleted while playing, 150,000 files, 1 GB state files, stuck stderr, a signal storm and 100 restarts. Rust passes 24: a SIGTERM in its first milliseconds, before `signal-hook` is installed, kills it outright (no harm: nothing has played yet). Zig blocks signals as the first thing `main` does.
- **Most wakeups were timers checking for work.** The audio thread slept at most 40 ms so it would notice commands, which made 25 wakeups a second while playing even when the server needed nothing. Now the command queue's eventfd sits in the same `poll` as the sound server (`pa_mainloop_set_poll_func`), so a command wakes it at once and the cap can be 500 ms. Asking the server for 100 ms at a time (`minreq`) instead of its default halves the rest. Main used to tick 4 times a second even while paused; now it sleeps until its next deadline. Both versions got the audio change; only Zig got the main-loop one, since Rust's main loop also drives the window.
- **Same suite, four builds** (`scripts/bench.sh`, private sound server, median of 3 rounds, the 8 hour file):

  | | Zig before | Zig after | Rust before | Rust after |
  |---|---|---|---|---|
  | Memory, playing (PSS) | 4.5 MB | 4.5 MB | 6.9 MB | 7.1 MB |
  | Memory, paused (PSS) | 4.4 MB | 4.4 MB | 6.9 MB | 6.9 MB |
  | CPU, playing | 1.77% | 1.37% | 1.73% | 1.37% |
  | Wakeups/s, playing | 52 | 8 | 51 | 12 |
  | Wakeups/s, paused | 5.0 | 0.0 | 4.0 | 4.0 |
  | Start to first sound | 30 ms | 41 ms | 39 ms | 46 ms |
  | Quit while paused | 0.02 s | 0.02 s | 0.03 s | 0.03 s |
  | Quit while playing (fade + tail) | 0.83 s | 0.83 s | 0.83 s | 0.83 s |

  Start times vary by 10 to 30 ms from round to round, so the start rows are within noise. After decoding, the CPU that's left is mostly libopus, which both versions share.
- **Two bugs were in my own test scripts, and both looked like app bugs at first:** `ESC [ q` is a complete escape code, so a `q` sent after a half-finished one is rightly swallowed; and `pgrep` returned a zombie left over from an earlier test, so "freezing the server" froze nothing.

## Steps 2 to 4: the window, the tray and media keys, then measuring

- **No toolkit at all.** The Rust window was Slint (winit plus its software renderer). The Zig one is a hand-written Wayland client: the protocol scanner and wire code from tomat, xdg-shell, fractional scale with a viewport, cursor shapes, xdg-activation, and two shared-memory buffers that get only the damaged rectangle copied in. Text uses the font rasteriser from tomat. Inter comes from the system and Barlow and Plex Mono are embedded. Everything is drawn at the device scale, so text and shapes stay sharp at 125% or 150%. Baselines snap to whole pixels.
- **The ring is drawn at the real resolution too, up to 2x.** It is a port of the prototype's renderer, and its tables were built for 300 px. At first it was drawn at 300 px and stretched at other scales. At 200% its bright line then showed the 1x stair-steps, softened. Now its tables are in logical pixels, at twice the precision from 1.5x up, with a pixel map for each size. The line's edge is smoothed over one device pixel. At 1x it is still the same picture, pixel for pixel (the prototype test). At 2x it matches the 1x picture once averaged down (a new test). Above 2x it is drawn at 600 px and resampled. Sharpness costs CPU: four times the pixels at 2x. The window used 5.3% of a core at 1x, 10% at 1.5x and 16% at 2x, at 31 fps every time. The Rust version stretched its ring at every scale but 1x.
- **D-Bus by hand: one connection instead of two.** The Rust version had zbus for MPRIS and the single-instance call, and ksni opened a second connection for the tray. Both crates had to be vendored and patched (`LULL-PATCH.md`): zbus to put a cap on message size, because one 16 MB message took Rust lull to 38.6 MB for good, and ksni to put a cap on its token queue. The Zig client is about 750 lines: little-endian marshalling, EXTERNAL sign-in (the uid as hex of its decimal digits), and a reader that throws away anything over 32 KB without keeping it. MPRIS, the tray item, its menu and `local.lull.Control1` take another 1,100 lines and share that one connection, on a thread of their own. Every call is asynchronous, matched to its reply through a small table of pending serials. The same floods that took Rust to 144 MB before its patches leave Zig under 10 MB.
- **The tray icon is drawn at 8 sizes** (16 to 96 px) from the shapes, not scaled from one bitmap. Whatever size the panel asks for exists exactly, so it is never blurred by resampling. In Plasma's real tray widget the 22 px icon has clean edges in both states.
- **Keys come by position, not by letter.** The window never loads the xkb keymap. It maps Linux key codes directly, so Ctrl+Q is the key where Q sits on a US keyboard. On AZERTY that is the A key. Space, the arrows, Tab, Enter and Escape are the same on every layout.
- **GNOME has no title bar for lull.** Mutter doesn't do server-side decorations, and lull doesn't draw its own, so on GNOME the window can't be moved with the mouse. KDE, the target, draws them. winit drew its own on GNOME, so this is a step back there.
- **Spawning `/proc/self/exe` names the process `exe`.** Process lists, `pkill -x lull` and the sound mixer then show `exe` for the window. The window is now started from the path that `/proc/self/exe` points to, but only if that file is still the same inode. After a rebuild it is a newer lull that may speak another protocol, and then `/proc/self/exe` is used after all.
- **A refactor deleted every test, and the build stayed green.** A script that rewrote `play()` in `main.zig` cut the file short and took the `test` block with it. `zig build test` then compiled the modules and ran nothing: zero tests is a pass. Looking at the count, not just the exit code, caught it.
- **Headless Mutter in a sandbox is a good stand-in for a desktop, with three traps.** (1) Its remote desktop drops the first event of each virtual device while it creates the device. So the first click of a session landed nowhere, and the first key too. The test now spends one move and one Shift first. (2) Its screen cast only sends a frame when something changed, so a still screen made the capture wait forever. `pipewiresrc keepalive-time=100` fixes that. (3) Converting full-HD frames in software can't keep up with 30 fps, so the cast showed 22 fps while lull really drew 31. The window now logs the rate its frames reached the compositor whenever the ring stops (`window.ring_stopped`). The test reads that instead.
- **Real KDE parts run in the same sandbox:** kded6 with only its tray watcher, and `plasmawindowed org.kde.plasma.systemtray` as a Wayland client of the headless Mutter. That covers Plasma's own tray widget and its notifications. The desktop test clicks lull's icon in Plasma's widget for real: middle-click, scroll, and a left click to bring the window back. kded also starts Plasma's welcome screen, which the test closes.
- **Every Rust check passes on the Zig build.** It also passes the new ones. Window end-to-end: 34/34. Desktop end-to-end against kded and Plasma: 62/62. Sound end-to-end: 30/30. Program tests: 16/16. Terminal stress: 25/25. Window stress (`scripts/window-stress.sh`): 14/14. That covers a 2 minute soak, 60 s of random clicks and keys, 5,000 and 150,000 sounds, 60 sound switches, names in every writing system, broken files in the list, 5 window kills, a window frozen for 30 s, display scales from 1.25 to 2, and no display at all. Its first run found only test bugs: the list's cursor starts on row 0, as in Rust, and a display change ends Mutter's screen cast.
- **Side by side.** The Rust numbers come from its own docs, measured on the same PC and the same kind of headless Mutter on 2026-11-22. The Rust build was deleted along with its clone when the Zig one took over, so they are its own published figures, not a fresh run beside Zig's. Both were measured the same way: PSS from `smaps_rollup`, CPU from `/proc/PID/stat` over 10 to 20 s.

  | | Rust (Slint, zbus, ksni) | Zig |
  |---|---|---|
  | Memory, window open and playing (PSS, both processes) | 17.2 MB on a real screen, "about 20 MB" | 10.5 MB (window 3.8, sound 6.7) |
  | Memory, in the tray only | about 10 MB | 5.5 to 7.0 MB |
  | CPU, window open, ring at 30 fps | 7.6 to 7.9% of a core (window 5.3, sound 2.3) | 6.7% (window 4.9, sound 1.8) |
  | CPU, hidden and playing | 1.7% | 1.35% |
  | CPU, hidden and paused | 0% | 0% |
  | Ring frame rate | 30.00 fps | 31.2 fps |
  | Launch to a complete first frame | about 50 ms | 25 to 41 ms |
  | Tray click to window | 42 ms | 28 ms |
  | Second launch hands over and exits | 12 ms | 6 to 7 ms |
  | Worst peak under the stress suites (limit 50 MB) | 23.1 MB | 16.2 MB (the window at 2x, ring drawn at 600 px). 13.7 MB at 1x (a frozen window) |
  | Binary | 20.7 MB | 1.7 MB |
  | Source | 7,959 lines of Rust and 4,323 of Slint, plus patches to two crates | 13,162 lines of Zig, including the Wayland client, the D-Bus client and the font rasteriser |

  The window half of Rust's CPU target (5%) is now met: 4.9%. The total is still over 5%, because the sound process decodes and analyses the levels for the ring (1.8%).
