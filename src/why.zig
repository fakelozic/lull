//! Lull's failures, with their words. Zig errors carry no data, so the words of a failure travel
//! beside it in a `Why`: fixed size, so it can be copied into a queue without allocating.
//! The kinds and wording are the Rust Lull's `Error`, so logs and stderr read the same.

const std = @import("std");

/// Everything that can go wrong, grouped by what the person can do about it.
pub const Kind = enum {
    /// Bad arguments or environment. Lull does not start.
    usage,
    /// A system library is missing or too old. Lull does not start.
    library,
    /// The sound file is missing, unreadable or not usable.
    track,
    /// No sound device is connected. Always worth retrying.
    no_device,
    /// The window can't open.
    window,
    /// The sound server failed. Always worth retrying.
    output,
    /// Reading or writing Lull's own state failed.
    state,
};

/// The Zig error for each kind, so `try` works and callers can switch on it.
pub const Error = error{ Usage, Library, Track, NoDevice, Window, Output, State };

/// A failure and its words.
pub const Why = struct {
    kind: Kind = .output,
    buf: [480]u8 = undefined,
    len: usize = 0,

    pub fn make(kind: Kind, comptime fmt: []const u8, args: anytype) Why {
        var why: Why = .{ .kind = kind };
        const text = std.fmt.bufPrint(&why.buf, fmt, args) catch blk: {
            // Too long: keep what fits, cut on a character boundary.
            var cut = why.buf.len - 3;
            while (cut > 0 and (why.buf[cut] & 0xc0) == 0x80) cut -= 1;
            @memcpy(why.buf[cut..][0..3], "...");
            break :blk why.buf[0 .. cut + 3];
        };
        why.len = text.len;
        return why;
    }

    /// The words alone.
    pub fn detail(self: *const Why) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn eql(a: *const Why, b: *const Why) bool {
        return a.kind == b.kind and std.mem.eql(u8, a.detail(), b.detail());
    }

    /// What people read, as the Rust Lull says it.
    pub fn format(self: *const Why, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const d = self.detail();
        switch (self.kind) {
            .usage => try w.writeAll(d),
            .library => try w.print("A system audio library is unavailable: {s}", .{d}),
            .track => try w.print("Can't play this sound: {s}", .{d}),
            .no_device => try w.writeAll("Can't reach the speakers: no sound device is connected"),
            .window => try w.print("Can't show the window: {s}", .{d}),
            .output => try w.print("Can't reach the speakers: {s}", .{d}),
            .state => try w.print("Can't save where you left off: {s}", .{d}),
        }
    }

    pub fn err(self: *const Why) Error {
        return switch (self.kind) {
            .usage => error.Usage,
            .library => error.Library,
            .track => error.Track,
            .no_device => error.NoDevice,
            .window => error.Window,
            .output => error.Output,
            .state => error.State,
        };
    }
};

/// The words of this thread's last failure. Set just before returning the error, read right after.
pub threadlocal var last: Why = .{};

/// Records a failure and returns its error, for `return why.fail(...)`.
pub fn fail(kind: Kind, comptime fmt: []const u8, args: anytype) Error {
    last = Why.make(kind, fmt, args);
    return last.err();
}

test "failures read like the Rust Lull's" {
    var buf: [600]u8 = undefined;
    const no_device = Why.make(.no_device, "", .{});
    try std.testing.expectEqualStrings("Can't reach the speakers: no sound device is connected", try std.fmt.bufPrint(&buf, "{f}", .{&no_device}));
    const track = Why.make(.track, "it is {s}", .{"short"});
    try std.testing.expectEqualStrings("Can't play this sound: it is short", try std.fmt.bufPrint(&buf, "{f}", .{&track}));
    var long: [900]u8 = undefined;
    @memset(&long, 'x');
    try std.testing.expect(Why.make(.state, "{s}", .{&long}).len <= 480);
}
