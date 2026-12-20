//! Arguments and environment, checked once at startup. Nothing else reads the environment.

const std = @import("std");
const sys = @import("zui").os.sys;
const why = @import("why.zig");
const timecode = @import("timecode.zig");
const private_file = @import("zui").os.private_file;
const plan = @import("timer/plan.zig");

/// Shown by `--help`. The app's name is lowercase, as the user asked.
pub const usage =
    \\lull: a small player for focus sounds
    \\
    \\  lull                 open the window with the last sound, or the first .opus in ~/Music/lull, paused
    \\  lull FILE            open this Opus file
    \\  lull --at 47:26      open at this time
    \\  lull --play          start playing straight away
    \\  lull --no-window     control it from the terminal instead
    \\  lull --timer         open the window at the focus timer
    \\  lull --focus 30/5    start a 30 minute focus with a 5 minute break now
    \\
    \\  Closing the window keeps it in the tray. Running lull again brings it back.
    \\  Tray: click shows or hides, middle-click plays or pauses, scroll changes the volume.
    \\
    \\  Space        play or pause
    \\  Left, Right  back or forward 30 seconds
    \\  Down, Up     quieter or louder
    \\  T            the focus timer
    \\  Ctrl+Q       fade out, remember the place and quit (also q in the terminal)
    \\
;

/// What the person asked for.
pub const Request = union(enum) {
    help,
    version,
    run: Options,
    /// Be the window process. Only Lull starts this.
    window: struct {
        /// The launch's id, for the log.
        run: [16]u8 = undefined,
        run_len: usize = 0,
        /// When this window was asked for, in ms since 1970, to log how long opening took.
        asked: ?u64 = null,
    },
};

/// Options for a run.
pub const Options = struct {
    /// A file given on the command line.
    file: ?[]const u8 = null,
    /// A start time in seconds.
    at: ?u64 = null,
    /// Start playing at once.
    play: bool = false,
    /// Use the terminal, not a window.
    no_window: bool = false,
    /// Open the window at the Timer drawer.
    timer: bool = false,
    /// Start this focus and its break now.
    focus: ?plan.Slot = null,
};

/// Parses arguments, not including the program name. Slices point into `args`.
pub fn parse(args: []const []const u8) why.Error!Request {
    var options: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-h") or eq(arg, "--help")) return .help;
        if (eq(arg, "-V") or eq(arg, "--version")) return .version;
        if (eq(arg, "--play")) {
            options.play = true;
        } else if (eq(arg, "--no-window")) {
            options.no_window = true;
        } else if (eq(arg, "--window")) {
            var request: Request = .{ .window = .{} };
            if (i + 1 < args.len) {
                for (args[i + 1]) |c| {
                    if (request.window.run_len == 16) break;
                    if (std.ascii.isAlphanumeric(c)) {
                        request.window.run[request.window.run_len] = c;
                        request.window.run_len += 1;
                    }
                }
            }
            if (i + 2 < args.len) request.window.asked = std.fmt.parseInt(u64, args[i + 2], 10) catch null;
            return request;
        } else if (eq(arg, "--timer")) {
            options.timer = true;
        } else if (eq(arg, "--focus")) {
            i += 1;
            const slot = if (i < args.len) plan.Slot.parse(args[i]) else null;
            options.focus = slot orelse return why.fail(.usage, "--focus needs minutes like 30/5 (focus/break, 1 to 999)", .{});
        } else if (eq(arg, "--at")) {
            i += 1;
            const seconds = if (i < args.len) timecode.parse(args[i]) else null;
            options.at = seconds orelse return why.fail(.usage, "--at needs a time like 47:26", .{});
        } else if (arg.len > 0 and arg[0] == '-') {
            return why.fail(.usage, "Unknown option {s}. Try lull --help", .{arg});
        } else if (options.file != null) {
            return why.fail(.usage, "Give one file at a time", .{});
        } else {
            options.file = arg;
        }
    }
    return .{ .run = options };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The environment, set once by `main` before anything else runs. Only read after that.
pub var env: sys.Environ = .empty;

fn getenv(name: []const u8) ?[]const u8 {
    return env.get(name);
}

/// Folders taken from the environment.
pub const Paths = struct {
    home: sys.Path,
    /// Where the log files go.
    logs: sys.Path,
    /// Where focus sounds live. Only ever read.
    music: sys.Path,
    /// Lull's own folder for its state file.
    state: sys.Path,
    /// Where the single-instance lock goes.
    runtime: sys.Path,
    /// Wayland's permission to take focus, from whatever launched us.
    token: ?[]const u8,
    /// KDE's settings, read for reduced motion.
    desktop: sys.Path,
    /// The desktop's config folder, watched for KDE's colours. Only read.
    config: sys.Path,

    /// Reads the real environment.
    pub fn fromEnv() why.Error!Paths {
        return fromLookup(getenv);
    }

    /// Builds the paths from any lookup. Relative values are ignored, as the XDG spec says.
    pub fn fromLookup(get: *const fn ([]const u8) ?[]const u8) why.Error!Paths {
        const home = folder(get, "HOME") orelse return why.fail(.usage, "HOME is not set to a folder", .{});
        const state_home = folder(get, "XDG_STATE_HOME");
        const state = (if (state_home) |s| sys.Path.join(&.{ s, "lull" }) else sys.Path.join(&.{ home, ".local/state/lull" })) catch return tooLong();
        const runtime = if (folder(get, "XDG_RUNTIME_DIR")) |r| sys.Path.from(r) catch return tooLong() else state;
        const config_home = folder(get, "XDG_CONFIG_HOME");
        const config = (if (config_home) |c| sys.Path.from(c) else sys.Path.join(&.{ home, ".config" })) catch return tooLong();
        const desktop = sys.Path.join(&.{ config.slice(), "kdeglobals" }) catch return tooLong();
        var token: ?[]const u8 = null;
        for ([_][]const u8{ "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID" }) |name| {
            if (get(name)) |value| {
                if (cleanToken(value)) |clean| {
                    token = clean;
                    break;
                }
            }
        }
        return .{
            .home = sys.Path.from(home) catch return tooLong(),
            .logs = sys.Path.join(&.{ state.slice(), "logs" }) catch return tooLong(),
            .music = sys.Path.join(&.{ home, "Music", "lull" }) catch return tooLong(),
            .state = state,
            .runtime = runtime,
            .token = token,
            .desktop = desktop,
            .config = config,
        };
    }

    /// The timer's slots.
    pub fn slots(self: *const Paths) sys.Path {
        return sys.Path.join(&.{ self.state.slice(), "slots" }) catch .{};
    }

    /// Where the glass was left.
    pub fn glassPosition(self: *const Paths) sys.Path {
        return sys.Path.join(&.{ self.state.slice(), "glass-position" }) catch .{};
    }

    /// The running timer's copy, for coming back after a crash. Gone at a restart of the PC.
    pub fn timerCopy(self: *const Paths) sys.Path {
        return sys.Path.join(&.{ self.runtime.slice(), "lull-timer" }) catch .{};
    }

    /// tomat's file of the same name, next to lull's folder, to start from on lull's first run.
    pub fn tomatFile(self: *const Paths, leaf: []const u8) ?sys.Path {
        const parent = self.state.parent() orelse return null;
        return sys.Path.join(&.{ parent, "tomat", leaf }) catch null;
    }

    /// True if animations are turned off in KDE's settings. No file means animations are on.
    pub fn reducedMotion(self: *const Paths) bool {
        // kdeglobals is normally about 10 KB.
        var buf: [512 * 1024]u8 = undefined;
        const text = private_file.read(self.desktop.z(), &buf) catch return false;
        return animationsOff(text);
    }
};

fn tooLong() why.Error {
    return why.fail(.usage, "HOME is too long", .{});
}

fn folder(get: *const fn ([]const u8) ?[]const u8, name: []const u8) ?[]const u8 {
    const value = get(name) orelse return null;
    return if (value.len > 0 and value[0] == '/') value else null;
}

/// An activation token as it may be passed on: printable ASCII, no spaces, at most 256 bytes.
pub fn cleanToken(value: []const u8) ?[]const u8 {
    if (value.len == 0 or value.len > 256) return null;
    for (value) |c| if (c <= ' ' or c > '~') return null;
    return value;
}

/// KDE's "Animation speed: instant" is `AnimationDurationFactor=0` under `[KDE]`.
fn animationsOff(settings: []const u8) bool {
    var in_kde = false;
    var lines = std.mem.splitScalar(u8, settings, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "[")) {
            in_kde = std.mem.eql(u8, line, "[KDE]");
        } else if (in_kde and std.mem.startsWith(u8, line, "AnimationDurationFactor=")) {
            const value = std.fmt.parseFloat(f32, line["AnimationDurationFactor=".len..]) catch return false;
            return value == 0;
        }
    }
    return false;
}

const testing = std.testing;

test "reads a file, a time and play" {
    const got = try parse(&.{ "rain.opus", "--at", "47:26", "--play" });
    try testing.expectEqualStrings("rain.opus", got.run.file.?);
    try testing.expectEqual(@as(?u64, 2846), got.run.at);
    try testing.expect(got.run.play and !got.run.no_window);
}

test "reads the timer's options" {
    const got = try parse(&.{ "--timer", "--focus", "30/5" });
    try testing.expect(got.run.timer and got.run.focus.?.eql(.{ .focus = 30, .rest = 5 }));
    const plain = try parse(&.{});
    try testing.expect(!plain.run.timer and plain.run.focus == null);
}

test "refuses bad arguments" {
    const bad = [_][]const []const u8{ &.{"--at"}, &.{ "--at", "x" }, &.{"--nope"}, &.{ "a", "b" }, &.{"--focus"}, &.{ "--focus", "0/5" }, &.{ "--focus", "30" }, &.{ "--focus", "1000/5" } };
    for (bad) |args| try testing.expect(std.meta.isError(parse(args)));
}

test "honours KDE animations off" {
    try testing.expect(animationsOff("[KDE]\nAnimationDurationFactor=0\n"));
    try testing.expect(!animationsOff("[KDE]\nAnimationDurationFactor=0.5\n"));
    try testing.expect(!animationsOff("[Other]\nAnimationDurationFactor=0\n"));
}

fn fakeEnv(name: []const u8) ?[]const u8 {
    if (eq(name, "HOME")) return "/home/a";
    if (eq(name, "XDG_STATE_HOME")) return "relative";
    return null;
}

test "ignores relative XDG folders" {
    const paths = try Paths.fromLookup(fakeEnv);
    try testing.expectEqualStrings("/home/a/.local/state/lull", paths.state.slice());
}

test "the timer's files sit beside lull's state, and tomat's beside that" {
    const paths = try Paths.fromLookup(fakeEnv);
    try testing.expectEqualStrings("/home/a/.local/state/lull/slots", paths.slots().slice());
    try testing.expectEqualStrings("/home/a/.local/state/lull/glass-position", paths.glassPosition().slice());
    try testing.expectEqualStrings("/home/a/.local/state/tomat/slots", paths.tomatFile("slots").?.slice());
    try testing.expectEqualStrings("/home/a/.config", paths.config.slice());
    try testing.expectEqualStrings("/home/a/.config/kdeglobals", paths.desktop.slice());
}
