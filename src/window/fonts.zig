//! The window's faces: Barlow Condensed, built in, for the title and the "lull" mark, and the
//! system's Inter for everything else. Inter Regular for the words and the numbers (the numbers
//! with tabular digits, so they don't shift as they count), Inter Bold for the timer's clock and
//! the floating glass, Inter SemiBold for a word that stands out (the Music folder in the list). The system's files are mapped, so their pages are shared (zui's
//! `text.system`).

const std = @import("std");
const zui = @import("zui");
const canvas = @import("canvas.zig");

const barlow = @embedFile("barlow.ttf");

/// The common bold sans-serif faces, best first, as `zui.text.system.sans` lists the regular ones.
pub const bold_sans = [_][*:0]const u8{
    "/usr/share/fonts/rsms-inter-fonts/Inter-Bold.ttf",
    "/usr/share/fonts/inter/Inter-Bold.ttf",
    "/usr/share/fonts/TTF/Inter-Bold.ttf",
    "/usr/share/fonts/truetype/inter/Inter-Bold.ttf",
    "/usr/share/fonts/google-noto/NotoSans-Bold.ttf",
    "/usr/share/fonts/noto/NotoSans-Bold.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Bold.ttf",
    "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
};

/// The common semibold sans-serif faces, best first; then the bold ones.
pub const semibold_sans = [_][*:0]const u8{
    "/usr/share/fonts/rsms-inter-fonts/Inter-SemiBold.ttf",
    "/usr/share/fonts/inter/Inter-SemiBold.ttf",
    "/usr/share/fonts/TTF/Inter-SemiBold.ttf",
    "/usr/share/fonts/truetype/inter/Inter-SemiBold.ttf",
    "/usr/share/fonts/google-noto/NotoSans-SemiBold.ttf",
    "/usr/share/fonts/noto/NotoSans-SemiBold.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-SemiBold.ttf",
} ++ bold_sans;

/// The files used, for the log.
pub const Used = struct { body: []const u8, clock: []const u8, strong: []const u8 };

/// Finds and opens the faces, in `canvas.Face` order. With no system sans-serif face at all, the
/// built-in Barlow stands in; with no bold one, the regular one. A system face stays mapped for
/// the life of the process.
pub fn load(used: *Used) canvas.Fonts {
    var out: canvas.Fonts = .{};
    const body_data, used.body = if (zui.text.system.first(&zui.text.system.sans)) |found|
        .{ found.mapped.data, found.path }
    else
        .{ barlow, "built-in Barlow" };
    const clock_data, used.clock = if (zui.text.system.first(&bold_sans)) |found|
        .{ found.mapped.data, found.path }
    else
        .{ body_data, used.body };
    const strong_data, used.strong = if (zui.text.system.first(&semibold_sans)) |found|
        .{ found.mapped.data, found.path }
    else
        .{ body_data, used.body };
    // Every face parses: Barlow's test loads it, and `first` only gives files that parse.
    // `figures` is the body face again: the same file, numbers laid out with tabular digits.
    inline for (.{ barlow, body_data, body_data, clock_data, strong_data }, 0..) |data, i| {
        const id = out.add(data) catch unreachable;
        std.debug.assert(id == i);
    }
    return out;
}

test "the faces load" {
    var used: Used = undefined;
    const fonts = load(&used);
    try std.testing.expect(fonts.get(@backingInt(canvas.Face.display)).font.glyphIndex('A') != 0);
    try std.testing.expect(fonts.get(@backingInt(canvas.Face.body)).font.glyphIndex('a') != 0);
    for ("0123456789:%") |c| try std.testing.expect(fonts.get(@backingInt(canvas.Face.figures)).font.glyphIndex(c) != 0);
    for ("0123456789:") |c| try std.testing.expect(fonts.get(@backingInt(canvas.Face.clock)).font.glyphIndex(c) != 0);
}
