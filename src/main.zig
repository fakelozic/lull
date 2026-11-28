//! The entry point. One binary, two jobs: the sound process, or (`--window`) its window.
//! Step 1 of the Zig port: the sound process with the terminal front end (`--no-window`).

const std = @import("std");
const version = @import("build_options").version;
const sys = @import("sys.zig");
const why = @import("why.zig");
const log = @import("log.zig");
const config = @import("config.zig");
const signals = @import("signals.zig");
const runinfo = @import("runinfo.zig");
const track = @import("track.zig");
const state_mod = @import("state.zig");
const opusfile = @import("ffi/opusfile.zig");
const pulse = @import("ffi/pulse.zig");
const app_mod = @import("app.zig");
const Opened = @import("sounds.zig").Opened;
const Terminal = @import("terminal.zig").Terminal;

const rate = @import("timecode.zig").rate;

/// A panic is logged first, then reported as usual.
pub const panic = std.debug.FullPanic(struct {
    fn onPanic(msg: []const u8, address: ?usize) noreturn {
        log.panicked(msg, address);
        std.debug.defaultPanic(msg, address);
    }
}.onPanic);

pub fn main(init: std.process.Init.Minimal) u8 {
    sys.environ = init.environ.block.slice;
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
        .window => why.fail(.window, "the window comes in step 2 of the Zig port: use lull --no-window", .{}),
        .run => |options| run(options),
    };
    result catch |e| return fail(e);
    log.flush();
    return 0;
}

fn say(text: []const u8) why.Error!void {
    // `lull --help | head` closing the pipe is not an error.
    sys.writeAll(1, text) catch {};
}

fn fail(e: why.Error) u8 {
    log.errf("app.failed", "{f}", .{&why.last});
    log.flush();
    return if (e == error.Usage) 2 else 1;
}

fn run(options: config.Options) why.Error!void {
    // Before any thread starts, so every thread inherits the block.
    const stop = signals.block() catch return why.fail(.usage, "Can't watch for signals: {s}", .{sys.describe(error.Failed)});
    const paths = try config.Paths.fromEnv();
    var run_buf: [16]u8 = undefined;
    const run_id = log.newRun(&run_buf);
    log.start(.sound, run_id, paths.logs.slice(), paths.home.slice());
    var describe_buf: [512]u8 = undefined;
    log.notef("app.start", "{s} options=Options {{ file: {s}, at: {?d}, play: {}, no_window: {} }}", .{
        runinfo.describe(&describe_buf), options.file orelse "None", options.at, options.play, options.no_window,
    });
    const store = try state_mod.Store.open(paths.state.slice());
    // Handing over to a running Lull over D-Bus comes with the tray in step 3.
    const lock = try state_mod.lock(paths.runtime.slice());
    defer sys.close(lock);
    var died_buf: [160]u8 = undefined;
    const marker = runinfo.Running.begin(paths.state.slice(), run_id, &died_buf);
    if (marker.died) |died| log.warnf("app.previous_run_died", "it was cut off without shutting down: {s}", .{died});
    // Returning, even with an error, is a known ending. Only a death leaves the marker behind.
    defer marker.running.end();
    return play(options, &paths, store, stop);
}

fn play(options: config.Options, paths: *const config.Paths, store: state_mod.Store, stop: sys.fd_t) why.Error!void {
    if (!options.no_window) return why.fail(.window, "the window comes in step 2 of the Zig port: use lull --no-window", .{});
    const saved = store.load() catch blk: {
        log.warnf("state.reset", "{f}", .{&why.last});
        break :blk state_mod.State{};
    };
    try opusfile.check();
    try pulse.check();
    // The terminal can't open with nothing, so every problem finding a sound stops here.
    var chosen: sys.Path = .{};
    try track.choose(&chosen, options.file, saved.trackPath(), paths.music.slice());
    const same = saved.hasTrack() and std.mem.eql(u8, saved.track.slice(), chosen.slice());
    const start = if (options.at) |seconds| seconds * rate else if (same) saved.position else 0;
    // A path given on the command line, then or last time, may be anywhere. One we found must really be in ~/Music.
    const chosen_by_person = options.file != null or same;
    const opened = try Opened.open(chosen.slice(), start, saved.volume, if (chosen_by_person) null else paths.music.slice());

    const inbox = std.heap.c_allocator.create(app_mod.Inbox) catch return why.fail(.usage, "out of memory", .{});
    inbox.* = .{};
    inbox.queue.wake_fd = sys.eventFd() catch return why.fail(.usage, "Can't make a wake-up: {s}", .{sys.describe(error.Failed)});
    var terminal = Terminal.open();
    defer terminal.close();
    var app = app_mod.App.init(terminal, inbox, store, saved);
    try app.load(opened);
    const result = app.run(stop, options.play);
    terminal = app.terminal;
    return result;
}

test {
    _ = @import("why.zig");
    _ = @import("sync.zig");
    _ = @import("sys.zig");
    _ = @import("log.zig");
    _ = @import("log/record.zig");
    _ = @import("log/files.zig");
    _ = @import("log/limit.zig");
    _ = @import("private_file.zig");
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
}
