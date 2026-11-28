//! Lull's only writes: where you left off, plus the single-instance lock.
//! The file is replaced atomically, so a crash leaves the old or the new one, never half of one.
//! The format is the Rust Lull's, so either version reads what the other saved.

const std = @import("std");
const sys = @import("sys.zig");
const why = @import("why.zig");
const private_file = @import("private_file.zig");

/// The volume on first launch (docs/decisions.md#volume).
pub const default_volume: u8 = 20;
const header = "lull-state 1";
/// A path is at most 4 KiB, so a real state file is well under this.
const most = 8 * 1024;

/// What is remembered between runs. Never whether it was playing: it always restores paused.
pub const State = struct {
    /// The last sound, or empty for none.
    track: sys.Path = .{},
    /// The position in frames at 48 kHz.
    position: u64 = 0,
    /// The volume, 0-100.
    volume: u8 = default_volume,

    pub fn hasTrack(self: *const State) bool {
        return self.track.len > 0;
    }

    pub fn trackPath(self: *const State) ?[]const u8 {
        return if (self.track.len > 0) self.track.slice() else null;
    }

    pub fn eql(a: *const State, b: *const State) bool {
        return a.position == b.position and a.volume == b.volume and std.mem.eql(u8, a.track.slice(), b.track.slice());
    }

    /// Encodes the file. The track comes last, as raw bytes, because names may hold newlines.
    pub fn encode(self: *const State, buf: *[most]u8) []const u8 {
        return std.fmt.bufPrint(buf, header ++ "\nposition={d}\nvolume={d}\ntrack={s}", .{ self.position, self.volume, self.track.slice() }) catch unreachable;
    }

    /// Decodes the file, or returns null if it is damaged or from another version.
    pub fn decode(bytes: []const u8) ?State {
        var fields = std.mem.splitScalar(u8, bytes, '\n');
        if (!std.mem.eql(u8, fields.next() orelse return null, header)) return null;
        const position = number(u64, fields.next() orelse return null, "position=") orelse return null;
        const volume = number(u8, fields.next() orelse return null, "volume=") orelse return null;
        // Everything after "track=" is the path, newlines included.
        const rest = fields.rest();
        if (!std.mem.startsWith(u8, rest, "track=")) return null;
        const track = rest["track=".len..];
        // A saved path is always absolute. Anything else was edited or damaged.
        if (volume > 100) return null;
        if (track.len > 0 and (track[0] != '/' or std.mem.findScalar(u8, track, 0) != null)) return null;
        var state: State = .{ .position = position, .volume = volume };
        state.track = sys.Path.from(track) catch return null;
        return state;
    }
};

fn number(comptime T: type, field: []const u8, prefix: []const u8) ?T {
    if (!std.mem.startsWith(u8, field, prefix)) return null;
    const digits = field[prefix.len..];
    // Rust's parse takes an optional plus sign and nothing else.
    if (digits.len == 0) return null;
    for (digits, 0..) |c, i| {
        if (c == '+' and i == 0 and digits.len > 1) continue;
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(T, digits, 10) catch null;
}

/// Reads and writes the state in one folder.
pub const Store = struct {
    file: sys.Path,

    /// Creates the folder (private to the user) if needed.
    pub fn open(folder: []const u8) why.Error!Store {
        sys.makePath(folder, 0o700) catch |e| return why.fail(.state, "{s}: {s}", .{ folder, sys.describe(e) });
        return .{ .file = sys.Path.join(&.{ folder, "state" }) catch return why.fail(.state, "{s}: the name is too long", .{folder}) };
    }

    /// Loads the state. No file means defaults. A damaged file is an error the caller can log.
    pub fn load(self: *const Store) why.Error!State {
        var buf: [most + 1]u8 = undefined;
        const bytes = private_file.read(self.file.z(), buf[0..most]) catch |e| switch (e) {
            error.NotFound => return .{},
            error.TooLarge => return why.fail(.state, "it is far too large", .{}),
            error.NotAFile => return why.fail(.state, "it is not a file", .{}),
            else => return why.fail(.state, "{s}", .{sys.describe(e)}),
        };
        return State.decode(bytes) orelse why.fail(.state, "the saved file is damaged", .{});
    }

    /// Saves atomically: a new temporary file, synced, renamed over the old one, folder synced.
    pub fn save(self: *const Store, state: *const State) why.Error!void {
        var buf: [most]u8 = undefined;
        private_file.replace(self.file.slice(), state.encode(&buf)) catch |e| return why.fail(.state, "{s}", .{sys.describe(e)});
    }
};

/// Takes the single-instance lock, held until the returned descriptor is closed or the process dies.
/// `error.Usage` means another Lull holds it.
pub fn lock(folder: []const u8) why.Error!sys.fd_t {
    const path = sys.Path.join(&.{ folder, "lull.lock" }) catch return why.fail(.state, "{s}: the name is too long", .{folder});
    const fd = private_file.forLock(path.z()) catch |e| return why.fail(.state, "{s}: {s}", .{ path.slice(), sys.describe(e) });
    const got = sys.tryLock(fd) catch |e| {
        sys.close(fd);
        return why.fail(.state, "{s}", .{sys.describe(e)});
    };
    if (!got) {
        sys.close(fd);
        return why.fail(.usage, "lull is already running", .{});
    }
    return fd;
}

const testing = std.testing;

test "state survives odd file names" {
    var state: State = .{ .position = 1_383_000_000, .volume = 35 };
    state.track = try sys.Path.from("/m/rain\nand \xff thunder.opus");
    var buf: [most]u8 = undefined;
    const back = State.decode(state.encode(&buf)).?;
    try testing.expect(back.eql(&state));
}

test "the Rust Lull's file reads the same" {
    const back = State.decode("lull-state 1\nposition=5\nvolume=20\ntrack=").?;
    try testing.expectEqual(@as(u64, 5), back.position);
    try testing.expect(!back.hasTrack());
}

test "damaged state is refused" {
    for ([_][]const u8{
        "",
        "lull-state 1\nposition=5",
        "lull-state 2\nposition=5\nvolume=20\ntrack=",
        "lull-state 1\nposition=-5\nvolume=20\ntrack=",
        "lull-state 1\nposition=5\nvolume=101\ntrack=",
        "lull-state 1\nposition=5\nvolume=20\ntrack=relative.opus",
        "lull-state 1\nposition=5\nvolume=20\ntrack=/a\x00b",
    }) |bad| try testing.expect(State.decode(bad) == null);
}

test "first launch is 20 percent" {
    const state: State = .{};
    try testing.expectEqual(@as(u8, 20), state.volume);
}
