//! The chime that says a phase ended, and the words for the popup the bus shows with it.
//!
//! The chime is the system's own player, run as its own process, so lull never waits for it and
//! main reaps it. One that fails is never logged: the line's time would tell when a phase ended.
//! Taken from the Zig tomat, whose popup was `notify-send`; lull's bus thread sends it instead.

const std = @import("std");
const sys = @import("zui").os.sys;
const log = @import("zui").os.log;
const spawn = @import("zui").os.spawn;
const config = @import("../config.zig");

/// KDE's own short "done" sound, then the freedesktop one.
const sounds = [_][]const u8{ "/usr/share/sounds/ocean/stereo/completion-success.oga", "/usr/share/sounds/freedesktop/stereo/complete.oga" };
/// PipeWire's player, then PulseAudio's, which PipeWire also serves.
const players = [_][]const u8{ "pw-play", "paplay" };
/// With this many still running, something is stuck: stay quiet.
pub const most_running = 4;
/// Library paths another program (a terminal inside an AppImage, say) may have left behind.
const foreign = [_][]const u8{ "LD_LIBRARY_PATH", "LD_PRELOAD" };

pub const Ending = union(enum) {
    /// The focus ended; the break has this many ns left.
    focus: u64,
    /// The break ended: the timer stopped.
    round,
};

/// The popup's two lines.
pub const Popup = struct {
    title: []const u8,
    body: []const u8,
};

/// What the popup says. `buf` holds the body when it has a number in it.
pub fn popup(ending: Ending, buf: *[32]u8) Popup {
    return switch (ending) {
        .focus => |rest| blk: {
            // Whole seconds first, then minutes rounded up, as the Rust tomat does.
            const minutes = @max((rest / std.time.ns_per_s + 59) / 60, 1);
            const text = std.fmt.bufPrint(buf, "{d} min break", .{minutes}) catch "break";
            break :blk .{ .title = "Focus done", .body = text };
        },
        .round => .{ .title = "Break over", .body = "lull timer stopped" },
    };
}

pub const Cue = struct {
    player: ?sys.Path = null,
    sound: ?sys.Path = null,
    running: [most_running]spawn.pid_t = undefined,
    count: usize = 0,

    /// Finds a player and a sound. Whatever is missing is said once.
    pub fn find() Cue {
        var cue: Cue = .{};
        for (sounds) |sound| {
            const path = sys.Path.from(sound) catch continue;
            const s = sys.stat(path.z(), true) catch continue;
            if (s.kind == .file) {
                cue.sound = path;
                break;
            }
        }
        for (players) |name| if (spawn.onPath(config.env, name)) |path| {
            cue.player = path;
            break;
        };
        if (cue.player == null) {
            log.note("chime.missing", "no pw-play or paplay");
        } else if (cue.sound == null) {
            log.note("chime.missing", "no completion sound in /usr/share/sounds");
        }
        if (cue.player == null or cue.sound == null) {
            cue.player = null;
            cue.sound = null;
        }
        return cue;
    }

    /// Chimes, without waiting.
    pub fn ring(self: *Cue) void {
        self.reap();
        if (self.count >= most_running) return;
        const player = if (self.player) |*one| one else return;
        const pid = spawn.spawn(player.z(), &.{ player.z(), self.sound.?.z() }, .{ .environ = config.env, .remove = &foreign, .own_group = true }) catch return;
        self.running[self.count] = pid;
        self.count += 1;
    }

    /// Lets finished ones go, so none is left a zombie.
    pub fn reap(self: *Cue) void {
        var i: usize = 0;
        while (i < self.count) {
            const still = (spawn.tryWait(self.running[i]) catch @as(?spawn.Exit, .{ .code = 0 })) == null;
            if (still) {
                i += 1;
            } else {
                self.count -= 1;
                self.running[i] = self.running[self.count];
            }
        }
    }
};

test "the popup says what ended" {
    var buf: [32]u8 = undefined;
    const focus = popup(.{ .focus = 299_400 * std.time.ns_per_ms }, &buf);
    try std.testing.expectEqualStrings("Focus done", focus.title);
    try std.testing.expectEqualStrings("5 min break", focus.body);
    try std.testing.expectEqualStrings("1 min break", popup(.{ .focus = 10 * std.time.ns_per_s }, &buf).body);
    // 60.5 s left: whole seconds first, as Rust does, so it says 1 minute, not 2.
    try std.testing.expectEqualStrings("1 min break", popup(.{ .focus = 60_500 * std.time.ns_per_ms }, &buf).body);
    const round = popup(.round, &buf);
    try std.testing.expectEqualStrings("Break over", round.title);
    try std.testing.expectEqualStrings("lull timer stopped", round.body);
}

test "it chimes and lets go" {
    var cue: Cue = .{ .player = try sys.Path.from("/usr/bin/true"), .sound = try sys.Path.from("sound") };
    cue.ring();
    try std.testing.expectEqual(@as(usize, 1), cue.count);
    const deadline = sys.monoNs() + 5 * std.time.ns_per_s;
    while (cue.count > 0 and sys.monoNs() < deadline) {
        sys.sleepNs(10 * std.time.ns_per_ms);
        cue.reap();
    }
    try std.testing.expectEqual(@as(usize, 0), cue.count);
}

test "stuck ones are not joined by more" {
    var cue: Cue = .{ .player = try sys.Path.from("/usr/bin/sleep"), .sound = try sys.Path.from("30") };
    for (0..9) |_| cue.ring();
    try std.testing.expectEqual(@as(usize, most_running), cue.count);
    for (cue.running[0..cue.count]) |pid| {
        spawn.kill(pid);
        _ = try spawn.wait(pid);
    }
}

test "without a player it is quiet" {
    var cue: Cue = .{};
    cue.ring();
    try std.testing.expectEqual(@as(usize, 0), cue.count);
}
