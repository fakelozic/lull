//! Where the glass sits: snapping, staying on screen, and remembering it.

const std = @import("std");
const shape = @import("shape.zig");
const private_file = @import("../../private_file.zig");
const sys = @import("../../sys.zig");

/// The gap it keeps from an edge it snapped to, and its gap from the top at first.
pub const gap: i32 = 12;
/// How close it must come before it snaps.
const snap: i32 = 10;

/// A monitor's size, or a point on it, in logical pixels.
pub const Pair = [2]i32;

fn room(screen: Pair) Pair {
    return .{ @max(screen[0] - shape.width, 0), @max(screen[1] - shape.height, 0) };
}

/// Top centre, where it starts.
pub fn home(screen: Pair) Pair {
    const r = room(screen);
    return .{ @divTrunc(r[0], 2), @min(gap, r[1]) };
}

/// Keeps a point on screen and pulls it gently to the edges and the centre.
pub fn settle(point: Pair, screen: Pair) Pair {
    const r = room(screen);
    return .{ settleOne(point[0], r[0]), settleOne(point[1], r[1]) };
}

fn settleOne(at_in: i32, r: i32) i32 {
    const at = std.math.clamp(at_in, 0, r);
    for ([_]i32{ @divTrunc(r, 2), gap, r - gap }) |line| {
        if (@abs(at - line) <= snap and line >= 0 and line <= r) return line;
    }
    return at;
}

/// A saved place, as fractions of the room it has to move in, so it holds when the resolution changes.
pub const Spot = struct {
    x: f64,
    y: f64,
    /// The monitor's name, like `DP-1`.
    monitor: [64]u8 = undefined,
    monitor_len: usize = 0,

    pub fn init(at: Pair, screen: Pair, monitor_name: []const u8) Spot {
        const r = room(screen);
        var spot: Spot = .{ .x = part(at[0], r[0]), .y = part(at[1], r[1]) };
        spot.setMonitor(monitor_name);
        return spot;
    }

    fn part(at: i32, r: i32) f64 {
        return std.math.clamp(@as(f64, @floatFromInt(at)) / @as(f64, @floatFromInt(@max(r, 1))), 0, 1);
    }

    fn setMonitor(self: *Spot, name: []const u8) void {
        const n = @min(name.len, self.monitor.len);
        @memcpy(self.monitor[0..n], name[0..n]);
        self.monitor_len = n;
    }

    pub fn monitorName(self: *const Spot) []const u8 {
        return self.monitor[0..self.monitor_len];
    }

    pub fn point(self: *const Spot, screen: Pair) Pair {
        const r = room(screen);
        return .{
            @intFromFloat(@round(self.x * @as(f64, @floatFromInt(r[0])))),
            @intFromFloat(@round(self.y * @as(f64, @floatFromInt(r[1])))),
        };
    }

    pub fn parse(text: []const u8) ?Spot {
        const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
        var words = std.mem.splitScalar(u8, line, ' ');
        const x = fraction(words.next() orelse return null) orelse return null;
        const y = fraction(words.next() orelse return null) orelse return null;
        var spot: Spot = .{ .x = x, .y = y };
        spot.setMonitor(words.rest());
        return spot;
    }

    fn fraction(text: []const u8) ?f64 {
        const n = std.fmt.parseFloat(f64, text) catch return null;
        return if (n >= 0 and n <= 1) n else null;
    }

    /// Reads the saved place. A bad or missing file means top centre.
    pub fn load(path: [*:0]const u8) ?Spot {
        var buf: [256]u8 = undefined;
        return parse(private_file.read(path, &buf) catch return null);
    }

    /// Saves the place, readable only by its owner. A crash midway leaves the old one.
    pub fn save(self: *const Spot, path: []const u8) !void {
        var buf: [160]u8 = undefined;
        // `{d}` prints the shortest text that reads back the same, as Rust's `{}` does.
        const text = try std.fmt.bufPrint(&buf, "{d} {d} {s}\n", .{ self.x, self.y, self.monitorName() });
        try private_file.replace(path, text);
    }

    pub fn eql(a: Spot, b: Spot) bool {
        return a.x == b.x and a.y == b.y and std.mem.eql(u8, a.monitorName(), b.monitorName());
    }
};

const testing = std.testing;
const full_hd: Pair = .{ 1920, 1080 };

test "starts top centre" {
    try testing.expectEqual(Pair{ 906, 12 }, home(full_hd));
}

test "snaps only when close" {
    try testing.expectEqual(Pair{ 906, 519 }, settle(.{ 913, 525 }, full_hd));
    try testing.expectEqual(Pair{ 12, 1026 }, settle(.{ 5, 1030 }, full_hd));
    try testing.expectEqual(Pair{ 300, 300 }, settle(.{ 300, 300 }, full_hd));
}

test "stays on full_hd" {
    try testing.expectEqual(Pair{ 0, 1038 }, settle(.{ -500, 9000 }, full_hd));
    try testing.expectEqual(Pair{ 0, 0 }, settle(.{ 50, 50 }, .{ 100, 30 }));
}

test "a spot survives saving and a new resolution" {
    const spot = Spot.init(home(full_hd), full_hd, "DP-1");
    var buf: [128]u8 = undefined;
    const read = Spot.parse(try std.fmt.bufPrint(&buf, "{d} {d} DP-1\n", .{ spot.x, spot.y })).?;
    try testing.expect(read.eql(spot));
    try testing.expectEqual(Pair{ 906, 12 }, read.point(full_hd));
    try testing.expectEqual(@as(i32, 1226), read.point(.{ 2560, 1440 })[0]);
}

test "a bad file is ignored" {
    for ([_][]const u8{ "", "x y z", "2 0 DP-1", "NaN 0 DP-1", "0.5" }) |text| {
        try testing.expect(Spot.parse(text) == null);
    }
}

test "fractions print as Rust prints them" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("0.5 1 0.011320754716981131", try std.fmt.bufPrint(&buf, "{d} {d} {d}", .{ @as(f64, 0.5), @as(f64, 1.0), @as(f64, 12.0 / 1060.0) }));
}
