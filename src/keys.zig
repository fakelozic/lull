//! Turns terminal bytes into actions. Pure, and copes with escape codes split across reads.

const std = @import("std");

/// What a key press asks for.
pub const Action = enum {
    /// Play or pause.
    toggle,
    /// 30 seconds back.
    back,
    /// 30 seconds forward.
    forward,
    /// One step louder.
    louder,
    /// One step quieter.
    quieter,
    /// Fade out and quit.
    quit,
};

const Seen = enum { nothing, escape, sequence };

/// Remembers a half-read escape code between bytes.
pub const Keys = struct {
    seen: Seen = .nothing,

    /// Feeds one byte and returns an action when a key is complete.
    pub fn push(self: *Keys, byte: u8) ?Action {
        const seen = self.seen;
        self.seen = .nothing;
        if (byte == 0x1b) {
            self.seen = .escape;
            return null;
        }
        switch (seen) {
            .escape => if (byte == '[' or byte == 'O') {
                self.seen = .sequence;
                return null;
            },
            .sequence => {
                switch (byte) {
                    '0'...'?' => self.seen = .sequence,
                    'A' => return .louder,
                    'B' => return .quieter,
                    'C' => return .forward,
                    'D' => return .back,
                    else => {},
                }
                return null;
            },
            .nothing => {},
        }
        return switch (byte) {
            ' ' => .toggle,
            'q', 'Q', 0x11 => .quit,
            else => null,
        };
    }
};

test "understands every key and ignores the rest" {
    var keys: Keys = .{};
    var got: [16]Action = undefined;
    var n: usize = 0;
    for ("x \x1b[A\x1b[B\x1bOC\x1b[1;5D\x1b[15~q\x11") |b| {
        if (keys.push(b)) |action| {
            got[n] = action;
            n += 1;
        }
    }
    try std.testing.expectEqualSlices(Action, &.{ .toggle, .louder, .quieter, .forward, .back, .quit, .quit }, got[0..n]);
}
