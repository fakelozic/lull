//! Every colour of the glass, in both looks.

const Look = @import("../theme.zig").Look;
const Phase = @import("../timer.zig").Phase;

/// An sRGB colour with an opacity.
pub const Colour = struct {
    rgb: [3]f32,
    alpha: f32,

    pub fn init(hex: u24, alpha: f32) Colour {
        return .{
            .rgb = .{
                @as(f32, @floatFromInt(hex >> 16)) / 255.0,
                @as(f32, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
                @as(f32, @floatFromInt(hex & 0xff)) / 255.0,
            },
            .alpha = alpha,
        };
    }
};

/// One look, ready to paint.
pub const Palette = struct {
    body: Colour,
    text: Colour,
    /// The thin dark line around smoked text, which keeps it readable on a white page.
    outline: ?Colour,
    border: Colour,
    border_width: f32,
    accent: Colour,
};

const orange: u24 = 0xfe8019;
const ink: u24 = 0x17191a;
const cream: u24 = 0xebdbb2;

/// The colours for a state. Without blur the body is nearly solid, so the time still reads.
pub fn palette(look: Look, phase: Phase, paused: bool, frosted: bool) Palette {
    const accent: u24 = if (paused)
        (if (look == .smoked) 0xfabd2f else 0xb57614)
    else switch (phase) {
        .focus => orange,
        .rest => if (look == .smoked) 0x8ec07c else 0x427b58,
    };
    return switch (look) {
        .smoked => .{
            .body = .init(ink, if (frosted) 0.50 else 0.88),
            .text = .init(cream, 1.0),
            .outline = .init(ink, 1.0),
            .border = .init(cream, 0.22),
            .border_width = 1.0,
            .accent = .init(accent, 1.0),
        },
        .light => .{
            .body = .init(0xfbf1c7, if (frosted) 0.45 else 0.88),
            .text = .init(ink, 1.0),
            .outline = null,
            .border = .init(0xffffff, 0.24),
            .border_width = 1.0,
            .accent = .init(accent, 1.0),
        },
    };
}
