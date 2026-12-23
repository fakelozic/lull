//! The window's colours, for a dark and a light desktop: the Glow look's, as in Tally and Watchtower.

const std = @import("std");
const glow = @import("zui").draw.glow;
const Colour = @import("canvas.zig").Colour;

pub const Palette = struct {
    ground: Colour,
    ink: Colour,
    quiet: Colour,
    /// The rest of a slider, and what can't be used.
    track: Colour,
    /// The Sounds list and the Timer drawer, and round them.
    raised: Colour,
    edge: Colour,
    /// A field or a quiet button on them, and with the pointer over it.
    field: Colour,
    field_hover: Colour,
    /// A row of the list with the pointer over it, and the one that is open.
    row_hover: Colour,
    row_open: Colour,
    /// The ink, once more clearly: under the pointer.
    lit: Colour,
    /// Play, the sliders, the line in front of the open sound.
    hot: Colour,
    /// What is written on `hot`, and on the timer's colours.
    on_hot: Colour,
    /// The timer: a focus is `hot`.
    rest: Colour,
    paused: Colour,
};

pub const dark: Palette = of(&glow.dark, .{ .quiet = .hex(0xb1b5c6), .lit = .hex(0xffffff), .paused = .hex(0xc9cbd7) });
pub const light: Palette = of(&glow.light, .{ .quiet = .hex(0x5d6476), .lit = .hex(0x000000), .paused = .hex(0x5d6476) });

fn of(c: *const glow.Colors, own: struct { quiet: Colour, lit: Colour, paused: Colour }) Palette {
    const pop: Colour = .of(c.pop);
    return .{
        .ground = .of(c.bg),
        .ink = .of(c.ink),
        .quiet = own.quiet,
        .track = .of(c.track),
        .raised = pop,
        .edge = .of(c.hair),
        .field = .of(c.flat.mix(c.track, 0.35)),
        .field_hover = .of(c.flat.mix(c.track, 0.8)),
        .row_hover = .of(c.pop.mix(c.fade.withAlpha(1), c.fade.a)),
        .row_open = .of(c.pop.mix(c.sel.withAlpha(1), c.sel.a)),
        .lit = own.lit,
        .hot = .of(c.hot),
        .on_hot = .of(c.hot_ink),
        .rest = .of(c.cool),
        .paused = own.paused,
    };
}

test "every word reads at 4.5:1 or better on what it sits on" {
    for ([_]*const Palette{ &dark, &light }) |p| {
        for ([_]Colour{ p.ground, p.raised, p.row_hover, p.row_open, p.field }) |under|
            for ([_]Colour{ p.ink, p.quiet }) |over| try std.testing.expect(contrast(over, under) >= 4.5);
        for ([_]Colour{ p.hot, p.rest, p.paused }) |under| try std.testing.expect(contrast(p.on_hot, under) >= 4.5);
    }
}

fn contrast(a: Colour, b: Colour) f32 {
    const x = luminance(a);
    const y = luminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

fn luminance(c: Colour) f32 {
    var sum: f32 = 0;
    for ([_]f32{ c.r, c.g, c.b }, [_]f32{ 0.2126, 0.7152, 0.0722 }) |v, share|
        sum += share * if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
    return sum;
}
