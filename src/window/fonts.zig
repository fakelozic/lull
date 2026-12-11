//! The window's four faces. Barlow Condensed and Plex Mono are built in, as in the Rust lull, and
//! the timer's digits are the floating glass's own.
//! The body face is the system's Inter (zui's `text.system`), mapped so its pages are shared.

const std = @import("std");
const zui = @import("zui");
const canvas = @import("canvas.zig");

const barlow = @embedFile("barlow.ttf");
const plex = @embedFile("plex-mono.ttf");
const digits = @embedFile("digits.ttf");

/// Finds and opens the faces, in `canvas.Face` order. `body` names the body file used, for the
/// log. A system body face stays mapped for the life of the process.
pub fn load(body: *[]const u8) canvas.Fonts {
    var out: canvas.Fonts = .{};
    const body_data, body.* = if (zui.text.system.first(&zui.text.system.sans)) |found|
        .{ found.mapped.data, found.path }
    else
        .{ barlow, "built-in Barlow" };
    // The built-in faces are known to parse: their tests load them.
    inline for (.{ barlow, body_data, plex, digits }, 0..) |data, i| {
        const id = out.add(data) catch unreachable;
        std.debug.assert(id == i);
    }
    return out;
}

test "the faces load" {
    var body: []const u8 = undefined;
    const fonts = load(&body);
    try std.testing.expect(fonts.get(@intFromEnum(canvas.Face.mono)).font.glyphIndex('0') != 0);
    try std.testing.expect(fonts.get(@intFromEnum(canvas.Face.body)).font.glyphIndex('a') != 0);
    for ("0123456789:") |c| try std.testing.expect(fonts.get(@intFromEnum(canvas.Face.digits)).font.glyphIndex(c) != 0);
}
