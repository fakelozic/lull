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
