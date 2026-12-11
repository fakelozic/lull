//! Lull's failures, with their words. zui's `Why` carries the words beside the error; this file
//! gives lull's kinds and sentences. The kinds and wording are the Rust Lull's `Error`, so logs and
//! stderr read the same.

const std = @import("std");
const zui = @import("zui");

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

    /// The Zig error for each kind, so `try` works and callers can switch on it.
    pub const Error = error{ Usage, Library, Track, NoDevice, Window, Output, State };

    pub fn err(kind: Kind) Kind.Error {
        return switch (kind) {
            .usage => error.Usage,
            .library => error.Library,
            .track => error.Track,
            .no_device => error.NoDevice,
            .window => error.Window,
            .output => error.Output,
            .state => error.State,
        };
    }

    /// What people read, as the Rust Lull says it.
    pub fn write(kind: Kind, d: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (kind) {
            .usage => try w.writeAll(d),
            .library => try w.print("A system audio library is unavailable: {s}", .{d}),
            .track => try w.print("Can't play this sound: {s}", .{d}),
            .no_device => try w.writeAll("Can't reach the speakers: no sound device is connected"),
            .window => try w.print("Can't show the window: {s}", .{d}),
            .output => try w.print("Can't reach the speakers: {s}", .{d}),
            .state => try w.print("Can't save where you left off: {s}", .{d}),
        }
    }
};

/// A failure and its words. This thread's last one is `Why.last`.
pub const Why = zui.os.Why(Kind);
pub const Error = Kind.Error;

/// Records a failure in `Why.last` and returns its error, for `return why.fail(...)`.
pub const fail = Why.fail;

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
