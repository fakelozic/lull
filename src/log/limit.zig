//! Stops one repeated event from filling the day's log and pushing out the line that explains a crash.
//! Any program can make Lull log, just by calling it over D-Bus, so this matters. Pure.

const std = @import("std");

/// Lines of one event allowed in one window.
const burst: u32 = 30;
/// The window, in ms (one minute).
const window_ms: u64 = 60_000;
/// Event names tracked. There are fewer than this in the code.
const events = 96;
/// Event names are short constants in the code; longer ones are tracked by their start.
const name_len = 40;

const Seen = struct {
    name: [name_len]u8,
    len: u8,
    since: u64,
    count: u32,
};

/// Counts recent lines by event. Fixed size: it never allocates.
pub const Limit = struct {
    seen: [events]Seen = undefined,
    used: usize = 0,

    /// null to drop this line. A number to write it, after saying that many like it were dropped before it.
    pub fn check(self: *Limit, event: []const u8, now_ms: u64) ?u32 {
        const key = event[0..@min(event.len, name_len)];
        for (self.seen[0..self.used]) |*one| {
            if (!std.mem.eql(u8, one.name[0..one.len], key)) continue;
            if (now_ms -| one.since >= window_ms or now_ms < one.since) {
                const dropped = one.count -| burst;
                one.since = now_ms;
                one.count = 1;
                return dropped;
            }
            one.count +|= 1;
            return if (one.count <= burst) 0 else null;
        }
        if (self.used < events) {
            var one: Seen = .{ .name = undefined, .len = @intCast(key.len), .since = now_ms, .count = 1 };
            @memcpy(one.name[0..key.len], key);
            self.seen[self.used] = one;
            self.used += 1;
        }
        return 0;
    }
};

test "a flood of one event leaves room for the others" {
    var limit: Limit = .{};
    var written: usize = 0;
    var at: u64 = 0;
    while (at < 10_000) : (at += 1) {
        if (limit.check("glass.failed", at) != null) written += 1;
    }
    try std.testing.expectEqual(@as(usize, 30), written);
    try std.testing.expectEqual(@as(?u32, 0), limit.check("window.crashed", 10_000));
    try std.testing.expectEqual(@as(?u32, 10_000 - burst), limit.check("glass.failed", 60_000));
    try std.testing.expectEqual(@as(?u32, 0), limit.check("glass.failed", 60_001));
}
