//! The window's four faces. Barlow Condensed and Plex Mono are built in, as in the Rust lull, and
//! the timer's digits are the floating glass's own.
//! The body face is the system's Inter, as Slint found it, mapped so its pages are shared.

const std = @import("std");
const linux = std.os.linux;
const font = @import("../font.zig");
const sys = @import("../sys.zig");
const canvas = @import("canvas.zig");

const barlow = @embedFile("barlow.ttf");
const plex = @embedFile("plex-mono.ttf");
const digits = @embedFile("digits.ttf");

/// Where the body face is looked for, first found wins. The last resort is Barlow.
const body_paths = [_][*:0]const u8{
    "/usr/share/fonts/rsms-inter-fonts/Inter-Regular.ttf",
    "/usr/share/fonts/inter/Inter-Regular.ttf",
    "/usr/share/fonts/TTF/Inter-Regular.ttf",
    "/usr/share/fonts/truetype/inter/Inter-Regular.ttf",
    "/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
};

/// The most a body font file may be.
const most_bytes = 16 * 1024 * 1024;

fn mapFile(path: [*:0]const u8) ?[]const u8 {
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return null;
    if (st.size < 12 or st.size > most_bytes) return null;
    const size: usize = @intCast(st.size);
    const rc = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @as([*]const u8, @ptrFromInt(rc))[0..size];
}

/// Finds and opens the faces. `body` names the body file used, for the log.
pub fn load(body: *[]const u8) canvas.Fonts {
    var out: canvas.Fonts = .{
        .faces = .{
            font.Font.init(barlow) catch unreachable,
            font.Font.init(barlow) catch unreachable,
            font.Font.init(plex) catch unreachable,
            font.Font.init(digits) catch unreachable,
        },
        // Digits are all one width, so a counting time never shifts.
        .kerning = .{ font.Kerning.init(barlow), font.Kerning.init(barlow), font.Kerning.init(plex), null },
    };
    body.* = "built-in Barlow";
    for (body_paths) |path| {
        const data = mapFile(path) orelse continue;
        const face = font.Font.init(data) catch {
            _ = linux.munmap(data.ptr, data.len);
            continue;
        };
        out.faces[@backingInt(canvas.Face.body)] = face;
        out.kerning[@backingInt(canvas.Face.body)] = font.Kerning.init(data);
        body.* = std.mem.span(path);
        break;
    }
    return out;
}

test "the faces load" {
    var body: []const u8 = undefined;
    const fonts = load(&body);
    try std.testing.expect(fonts.get(.mono).glyphIndex('0') != 0);
    try std.testing.expect(fonts.get(.body).glyphIndex('a') != 0);
    for ("0123456789:") |c| try std.testing.expect(fonts.get(.digits).glyphIndex(c) != 0);
}
