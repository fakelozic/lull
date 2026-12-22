//! The entry point. One binary, two jobs: the sound process, or (`--window`) its window.
//!
//! Start order is for speed: config, lock, state, window, bus, then libraries and sound, which can
//! take 10 ms and run while the window starts. Stop is the reverse.

const std = @import("std");
const version = @import("build_options").version;
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const log = @import("zui").os.log;
const config = @import("config.zig");
const signals = @import("zui").os.signals;
const runinfo = @import("runinfo.zig");
const track = @import("track.zig");
const state_mod = @import("state.zig");
const opusfile = @import("ffi/opusfile.zig");
const pulse = @import("ffi/pulse.zig");
const app_mod = @import("app.zig");
const Opened = @import("sounds.zig").Opened;
const Terminal = @import("terminal.zig").Terminal;
const window = @import("window/main.zig");
const front = @import("front.zig");
const remote_mod = @import("remote/mod.zig");
const bus = @import("remote/bus.zig");
const Keeper = @import("timer/keeper.zig").Keeper;

const rate = @import("timecode.zig").rate;

/// Less memory in every thread (see zui's `os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = @import("zui").os.signal_stack_size };

/// A panic is logged first, then reported as usual.
pub const panic = std.debug.FullPanic(struct {
    fn onPanic(msg: []const u8, address: ?usize) noreturn {
        log.panicked(msg, address);
        std.debug.defaultPanic(msg, address);
    }
}.onPanic);

pub fn main(init: std.process.Init.Minimal) u8 {
    config.env = .of(init.environ);
    signals.ignorePipe();
    var arg_buf: [64][]const u8 = undefined;
    var count: usize = 0;
    var args = init.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (count == arg_buf.len) return fail(why.fail(.usage, "Too many arguments. Try lull --help", .{}));
        arg_buf[count] = arg;
        count += 1;
    }
    const request = config.parse(arg_buf[0..count]) catch |e| return fail(e);
    const result = switch (request) {
        .help => say(config.usage),
        .version => say("lull " ++ version ++ "\n"),
        .window => |w| beWindow(w.run[0..w.run_len], w.asked),
        .run => |options| run(options),
    };
    result catch |e| return fail(e);
    log.flush();
    return 0;
}

fn beWindow(run_id: []const u8, asked: ?u64) why.Error!void {
    const paths = try config.Paths.fromEnv();
    // The sound process captures the window's stderr into the log, so echo only when the file fails.
    log.start(.{ .app = "lull", .process = "window", .run = run_id, .folder = paths.logs.slice(), .home = paths.home.slice(), .stderr_logged = true });
    const still = paths.reducedMotion();
    log.notef("window.starting", "reduced_motion={}", .{still});
    window.run(still, asked) catch |err| {
        if (err == error.NotOurs) return why.fail(.usage, "--window is used by lull itself. Run lull without it", .{});
        const detail = if (err == error.Protocol) window.problemText() else sys.describe(err);
        return why.fail(.window, "{s}: {s}", .{ @errorName(err), detail });
    };
}

fn say(text: []const u8) why.Error!void {
    // `lull --help | head` closing the pipe is not an error.
    sys.writeAll(1, text) catch {};
}

fn fail(e: why.Error) u8 {
    log.errf("app.failed", "{f}", .{&why.Why.last});
    log.flush();
    return if (e == error.Usage) 2 else 1;
}

fn run(options: config.Options) why.Error!void {
    // Before any thread starts, so every thread inherits the block.
    const stop = signals.block() catch return why.fail(.usage, "Can't watch for signals: {s}", .{sys.describe(error.Failed)});
    defer sys.close(stop);
    const paths = try config.Paths.fromEnv();
    var run_buf: [16]u8 = undefined;
    const run_id = log.newRun(&run_buf);
    // Important lines also go to stderr, for the terminal and the journal.
    log.start(.{ .app = "lull", .process = "sound", .run = run_id, .folder = paths.logs.slice(), .home = paths.home.slice(), .echo = .always });
    var describe_buf: [512]u8 = undefined;
    log.notef("app.start", "{s} options=Options {{ file: {s}, at: {?d}, play: {}, no_window: {} }}", .{
        runinfo.describe(&describe_buf), options.file orelse "None", options.at, options.play, options.no_window,
    });
    const store = try state_mod.Store.open(paths.state.slice());
    const lock = try lockOrHandOver(options, &paths) orelse return;
    defer sys.close(lock);
    var died_buf: [160]u8 = undefined;
    const marker = runinfo.Running.begin(paths.state.slice(), run_id, &died_buf);
    if (marker.died) |died| log.warnf("app.previous_run_died", "it was cut off without shutting down: {s}", .{died});
    // Returning, even with an error, is a known ending. Only a death leaves the marker behind.
    defer marker.running.end();
    return play(options, &paths, store, stop, run_id);
}

/// Longer than a running lull needs to start or to shut down.
const hand_over_time: u64 = 3 * std.time.ns_per_s;

/// Takes the lock, or gives this launch to the lull that has it and returns null.
/// It retries, because that one may still be starting or on its way out.
fn lockOrHandOver(options: config.Options, paths: *const config.Paths) why.Error!?sys.fd_t {
    var file_buf: [4096]u8 = undefined;
    const file: ?[]const u8 = if (options.file) |f| (@import("media.zig").realPath(f, &file_buf) catch f) else null;
    const deadline = sys.monoNs() + hand_over_time;
    while (true) {
        const busy = if (state_mod.lock(paths.runtime.slice())) |fd| return fd else |e| e;
        if (busy != error.Usage) return busy;
        const saved = why.Why.last;
        switch (bus.handOver(paths.token, options.play, options.at, file, .{ .open = options.timer, .focus = options.focus })) {
            .done => {
                log.note("app.handed_over", "lull was running, so it took this launch");
                return null;
            },
            .refused => return why.fail(.usage, "lull is running, and from outside it only opens sounds inside ~/Music/lull. Quit it first", .{}),
            .not_ready => {
                if (sys.monoNs() >= deadline) {
                    why.Why.last = saved;
                    return busy;
                }
                sys.sleepNs(50 * std.time.ns_per_ms);
            },
        }
    }
}

fn play(options: config.Options, paths: *const config.Paths, store: state_mod.Store, stop: sys.fd_t, run_id: []const u8) why.Error!void {
    const saved = store.load() catch blk: {
        log.warnf("state.reset", "{f}", .{&why.Why.last});
        break :blk state_mod.State{};
    };
    // A file named on the command line is checked before any window appears. Otherwise the window
    // starts first, because it is the slow part and a bad file only changes what it says.
    var first: ?First = null;
    if (options.file != null) first = try openFirst(options, paths, &saved);

    // Until the app runs, nothing else holds what is made here, so a failure gives it all back.
    // From then on it is shared with the threads, and freed once they are done (below).
    var running = false;
    const inbox = std.heap.c_allocator.create(app_mod.Inbox) catch return why.fail(.usage, "out of memory", .{});
    inbox.* = .{};
    errdefer if (!running) {
        if (inbox.queue.wake_fd >= 0) sys.close(inbox.queue.wake_fd);
        std.heap.c_allocator.destroy(inbox);
    };
    inbox.queue.wake_fd = sys.eventFd() catch return why.fail(.usage, "Can't make a wake-up: {s}", .{sys.describe(error.Failed)});

    var windowed: ?*front.Windowed = null;
    var terminal = Terminal.none();
    if (options.no_window) {
        terminal = Terminal.open();
    } else {
        const w = std.heap.c_allocator.create(front.Windowed) catch return why.fail(.usage, "out of memory", .{});
        w.start(run_id, paths.token) catch |err| {
            std.heap.c_allocator.destroy(w);
            return why.fail(.window, "{s}", .{sys.describe(err)});
        };
        windowed = w;
    }
    errdefer if (!running) if (windowed) |w| {
        w.putAway();
        w.finish();
        std.heap.c_allocator.destroy(w);
    };
    defer terminal.close();
    const remote: ?*remote_mod.Remote = if (options.no_window) null else remote_mod.Remote.start(paths.music.slice());
    // Second launches are told this lull is going, so they start afresh instead of handing over.
    errdefer if (!running) if (remote) |r| r.stopping();
    if (first == null) first = try openFirst(options, paths, &saved);

    var app = app_mod.App.init(terminal, inbox, store, saved);
    app.windowed = windowed;
    app.remote = remote;
    app.setFolders(paths.music.slice(), paths.state.slice());
    app.setProblem(first.?.problem);
    app.keeper = Keeper.load(.{
        .slots = paths.slots(),
        .copy = paths.timerCopy(),
        .glass = .{ .config = paths.config, .position = paths.glassPosition() },
        .tomat_slots = paths.tomatFile("slots"),
        .tomat_position = paths.tomatFile("glass-position"),
    }, sys.wallNs());
    if (first.?.opened) |opened| try app.load(opened);
    // After the sound is loaded, so a focus that leads it can play it.
    if (options.focus) |slot| app.startFocus(slot);
    if (options.timer) app.openTimerAtStart();
    app.showNow();
    running = true;
    const result = app.run(stop, options.play);
    terminal = app.terminal;
    // Freed, so a leak checker sees only real leaks. Every window is gone by now.
    if (windowed) |w| std.heap.c_allocator.destroy(w);
    if (app.audio_stopped) {
        sys.close(inbox.queue.wake_fd);
        std.heap.c_allocator.destroy(inbox);
    }
    return result;
}

/// What to open first, and what to tell the person about it.
const First = struct { opened: ?Opened, problem: app_mod.Problem };

fn openFirst(options: config.Options, paths: *const config.Paths, saved: *const state_mod.State) why.Error!First {
    try opusfile.check();
    try pulse.check();
    // A window can open with nothing, the terminal can't.
    const can_be_empty = !options.no_window and options.file == null;
    var chosen: sys.Path = .{};
    track.choose(&chosen, options.file, saved.trackPath(), paths.music.slice()) catch |e| {
        if (!can_be_empty) return e;
        log.warnf("app.no_sounds", "{f}", .{&why.Why.last});
        return .{ .opened = null, .problem = .no_sounds };
    };
    const same = saved.hasTrack() and std.mem.eql(u8, saved.track.slice(), chosen.slice());
    const went_missing = options.file == null and saved.hasTrack() and !same;
    const start = if (options.at) |seconds| seconds * rate else if (same) saved.position else 0;
    // A path given on the command line, then or last time, may be anywhere. One we found must really be in ~/Music/lull.
    const chosen_by_person = options.file != null or same;
    const opened = Opened.open(chosen.slice(), start, saved.volume, if (chosen_by_person) null else paths.music.slice()) catch |e| {
        if (!can_be_empty) return e;
        log.errf("audio.failed", "{f}", .{&why.Why.last});
        return .{ .opened = null, .problem = .unreadable };
    };
    return .{ .opened = opened, .problem = if (went_missing) .missing else .none };
}

test {
    _ = @import("why.zig");
    _ = @import("timecode.zig");
    _ = @import("audio/level.zig");
    _ = @import("audio/engine.zig");
    _ = @import("media.zig");
    _ = @import("ffi/opusfile.zig");
    _ = @import("track.zig");
    _ = @import("state.zig");
    _ = @import("config.zig");
    _ = @import("keys.zig");
    _ = @import("app.zig");
    _ = @import("link.zig");
    _ = @import("visual/colour.zig");
    _ = @import("visual/ripples.zig");
    _ = @import("audio/spectrum.zig");
    _ = @import("window/canvas.zig");
    _ = @import("window/view.zig");
    _ = @import("window/ui.zig");
    _ = @import("window/fonts.zig");
    _ = @import("window/main.zig");
    _ = @import("remote/icon.zig");
    _ = @import("remote/mod.zig");
    _ = @import("remote/bus.zig");
    _ = @import("host.zig");
    _ = @import("front.zig");
    _ = @import("sounds.zig");
    _ = @import("timer/plan.zig");
    _ = @import("timer/timer.zig");
    _ = @import("timer/fields.zig");
    _ = @import("timer/theme.zig");
    _ = @import("timer/cue.zig");
    _ = @import("timer/glass.zig");
    _ = @import("timer/glass/shape.zig");
    _ = @import("timer/glass/place.zig");
    _ = @import("timer/glass/palette.zig");
    _ = @import("timer/glass/paint.zig");
    _ = @import("timer/keeper.zig");
}
