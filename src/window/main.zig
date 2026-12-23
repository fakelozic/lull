//! The window process (`lull --window`). It holds no audio: closing or crashing it can't hurt the
//! sound, and all its memory comes back when it exits. It talks over the socket it was given as stdin.
//!
//! The Rust window used Slint. This one is drawn by hand on zui: a `Toplevel` without a title bar
//! (`surface.Chrome` rounds its corners, a pull on any empty part moves it), painted in software
//! into its shared buffers, input from zui's `Seat`. One thread:
//! zui's `Loop` waits on Wayland, the socket and the ring's 30 frames a second in one poll.
//!
//! What zui does for it: the configure handshake, scale (fractional through a viewport, else
//! whole), buffers with buffer age (each frame redraws only what that buffer missed, so there is
//! no third copy of the picture), frame pacing, the unseen rule, key repeat and cursor shapes.
//! What stays here: the link to the sound process, the memory grant, the ring's clock and the keys.

const std = @import("std");
const zui = @import("zui");
const sys = zui.os.sys;
const log = zui.os.log;
const surface = zui.surface;
const input = zui.input;
const wl = zui.wl;
const config = @import("../config.zig");
const link = @import("../link.zig");
const look = @import("look.zig");
const theme = @import("../timer/theme.zig");
const ripples = @import("../visual/ripples.zig");
const ui_mod = @import("ui.zig");
const canvas_mod = @import("canvas.zig");
const fonts_mod = @import("fonts.zig");
const linux = std.os.linux;

const Ui = ui_mod.Ui;
const Rect = canvas_mod.Rect;

/// How long the first frame may wait for the first snapshot, so it isn't blank and then filled in.
const first_snapshot: u64 = 80 * std.time.ns_per_ms;
/// 30 fps, the required minimum. At 60 Hz each frame shows for exactly two refreshes.
const frame_ns: u64 = 33_333_333;
/// A longer gap (a stall, a sleep) doesn't make the animation leap.
const longest_step: f32 = 0.1;
const most_queued = 64;
const left_button: u32 = 0x110;
const scale_one: u32 = 120;
/// Drawn at 3x at most, as the Rust lull did; the compositor stretches it beyond. Below that, the
/// grant from the sound process decides: see `grantScale`.
const most_scale: u32 = 3 * scale_one;
const least_scale: u32 = scale_one / 2;

comptime {
    // The sound process budgets memory with link's size: it must be the size drawn.
    std.debug.assert(ui_mod.width == link.window_width and ui_mod.height == link.window_height);
}

/// The window's state. Static: the fonts, ring tables and glyph cache are large, there is one
/// window, and zui's display and surfaces must not move.
var window: Window = undefined;

/// Runs the window until the sound process goes away. `still` is reduced motion and `asked` is
/// when it was asked for, in ms since 1970, for the log.
pub fn run(still: bool, asked: ?u64) !void {
    // stdin must be the sound process's socket.
    if (sys.isTerminal(0)) return error.NotOurs;
    var addr: linux.sockaddr.un = undefined;
    var addr_len: linux.socklen_t = @sizeOf(linux.sockaddr.un);
    _ = sys.check(linux.getpeername(0, @ptrCast(&addr), &addr_len)) catch return error.NotOurs;

    const started = sys.monoNs();
    window = .{ .still = still, .asked = asked, .ring = undefined, .fonts = undefined, .cache = undefined, .renderer = undefined, .display = undefined, .toplevel = undefined, .seat = undefined };
    const w = &window;
    var used: fonts_mod.Used = undefined;
    w.fonts = fonts_mod.load(&used);
    log.notef("window.fonts", "body={s} clock={s} strong={s}", .{ used.body, used.clock, used.strong });
    w.cache = try .init(std.heap.c_allocator, .{});
    defer w.cache.deinit();
    w.renderer = .{ .fonts = &w.fonts, .cache = &w.cache };
    w.ring.init(still);
    // Watch first, so a change made while reading is still seen.
    if (config.Paths.fromEnv()) |paths| {
        w.config = paths.config;
        w.colours = .init(paths.config.slice());
    } else |_| {}
    defer w.colours.deinit();
    w.takeLook();
    w.paintRing();

    // Until it says otherwise the connection is closed, so a failure to connect has no words.
    w.display.conn = .{ .fd = -1 };
    try w.display.init(config.env);
    defer w.display.deinit();
    // One size, like the Rust window: the layout is fixed. lull's name is lowercase everywhere.
    const size: [2]u32 = .{ ui_mod.width, ui_mod.height };
    try w.toplevel.init(&w.display, .{
        .title = "lull",
        .app_id = "lull",
        .size = size,
        .min_size = size,
        .max_size = size,
        .decorations = .client,
        .surface = .{ .format = .argb8888, .max_scale = grantScale(w.link.grant), .min_scale = least_scale },
    });
    defer if (!w.hidden) w.toplevel.deinit();
    // Keys by position: the digits and lull's few shortcuts need no keymap, and no libxkbcommon.
    try w.seat.init(&w.display.conn, &w.display.globals, .{ .xkb = false });
    defer w.seat.deinit();
    // The compositor works on the window while the first snapshot arrives.
    try w.display.conn.flushBlocking();
    w.link.waitForStatus(started + first_snapshot, &w.ui);
    // The grant came with the first snapshot; `update` only hears of later ones.
    w.toplevel.surface.setMaxScale(grantScale(w.link.grant));
    w.ui.request(.hello);
    w.ui.request(.{ .watch = !still });
    w.sendRequests();

    var loop = surface.Loop.init(&w.display.conn);
    w.link_slot = try loop.add(0, linux.POLL.IN);
    if (w.colours.fd) |fd| w.colours_slot = try loop.add(fd, linux.POLL.IN);
    try loop.run(w);
}

/// The finest scale whose pixels fit in `grant` bytes, in 120ths: the grant is what keeps lull
/// under its memory limit while two windows overlap. The compositor stretches what is drawn
/// lower, and a raised grant makes it sharp again. zui rounds it down to a whole scale when the
/// compositor has no fractional scaling.
fn grantScale(grant: usize) u32 {
    var scale = most_scale;
    while (scale > least_scale and link.pixelBytes(scale) > grant) scale -= 1;
    return scale;
}

/// The socket to the sound process: snapshots in, numbered requests out, one line each.
const Link = struct {
    unread: [link.max_line + 4096]u8 = undefined,
    len: usize = 0,
    closed: bool = false,
    reported: bool = false,
    queue: [most_queued]struct { due: u64, levels: link.Levels } = undefined,
    queued: usize = 0,
    /// Bytes this window may keep for pixels. Until the sound process says, enough for 1x, which
    /// it always keeps free for a window it starts.
    grant: usize = link.pixelBytes(scale_one),

    /// Takes what has arrived, without waiting.
    fn fill(self: *Link) void {
        if (self.len == self.unread.len) {
            // A line longer than any honest one: the sound process can't be followed any more.
            self.closed = true;
            return;
        }
        const got = sys.check(linux.recvfrom(0, self.unread[self.len..].ptr, self.unread.len - self.len, linux.MSG.DONTWAIT, null, null)) catch |err| switch (err) {
            error.WouldBlock, error.Interrupted => return,
            else => {
                self.closed = true;
                return;
            },
        };
        if (got == 0) self.closed = true else self.len += got;
    }

    /// Hands every whole line to `ui`, levels to the queue. True if the ui took something.
    fn deliver(self: *Link, ui: *Ui) bool {
        var took = false;
        var start: usize = 0;
        while (std.mem.findScalar(u8, self.unread[start..self.len], '\n')) |offset| {
            const line = self.unread[start .. start + offset];
            start += offset + 1;
            const message = link.ToWindow.decode(line) orelse {
                if (!self.reported) log.warn("window.bad_message", "ignoring messages it can't read");
                self.reported = true;
                continue;
            };
            switch (message) {
                .levels => |l| self.push(sys.monoNs() + @as(u64, l.delay_ms) * std.time.ns_per_ms, l.levels),
                .grant => |bytes| if (bytes > self.grant) {
                    self.grant = bytes;
                    took = true;
                },
                else => {
                    ui.receive(message);
                    took = true;
                },
            }
        }
        std.mem.copyForwards(u8, self.unread[0 .. self.len - start], self.unread[start..self.len]);
        self.len -= start;
        return took;
    }

    fn push(self: *Link, due: u64, levels: link.Levels) void {
        if (self.queued == most_queued) {
            std.mem.copyForwards(@TypeOf(self.queue[0]), self.queue[0 .. most_queued - 1], self.queue[1..]);
            self.queued -= 1;
        }
        self.queue[self.queued] = .{ .due = due, .levels = levels };
        self.queued += 1;
    }

    /// The newest levels that are heard by now.
    fn takeDue(self: *Link, now: u64) ?link.Levels {
        var n: usize = 0;
        while (n < self.queued and self.queue[n].due <= now) n += 1;
        if (n == 0) return null;
        const latest = self.queue[n - 1].levels;
        std.mem.copyForwards(@TypeOf(self.queue[0]), self.queue[0 .. self.queued - n], self.queue[n..self.queued]);
        self.queued -= n;
        return latest;
    }

    fn waitForStatus(self: *Link, deadline: u64, ui: *Ui) void {
        while (true) {
            _ = self.deliver(ui);
            if (ui.status.playback != .empty or ui.status.problem != .none or self.closed) return;
            const now = sys.monoNs();
            if (now >= deadline) return;
            var fds = [_]linux.pollfd{.{ .fd = 0, .events = linux.POLL.IN, .revents = 0 }};
            sys.poll(&fds, deadline - now) catch return;
            self.fill();
        }
    }
};

const Window = struct {
    display: surface.Display,
    toplevel: surface.Toplevel,
    seat: input.Seat,
    link: Link = .{},
    /// The socket's slot in the loop.
    link_slot: usize = 0,
    /// The desktop's colours: their folder, its watch and that one's slot in the loop.
    config: ?sys.Path = null,
    colours: theme.Watch = .{ .fd = null },
    colours_slot: ?usize = null,
    /// Request lines on their way to the sound process.
    out: [4096]u8 = undefined,
    out_len: usize = 0,
    ui: Ui = .{},
    fonts: canvas_mod.Fonts,
    cache: zui.text.GlyphCache,
    renderer: zui.text.Renderer,
    ring: ripples.Ripples,
    /// The ring as last painted, `ring.size` pixels across: its box at the display scale, up to 2x.
    ring_pixels: [ripples.most_size * ripples.most_size]u32 = undefined,
    still: bool,
    asked: ?u64,

    /// Closed by the person: destroyed, waiting for the sound process to end the window.
    hidden: bool = false,
    /// The window's round corners.
    chrome: surface.Chrome = .{},
    /// Whether the corners were cut in the last frame: when that changes every pixel is drawn again.
    rounded: ?bool = null,
    activated: bool = false,
    suspended: bool = false,
    /// The scale the last frame was drawn at.
    drawn: zui.draw.Scale = .{ .per120 = 0 },

    pointer_at: [2]f32 = .{ -1, -1 },

    animating: bool = false,
    /// This run of the ring: when it began and how many frames reached the compositor, for the log.
    run_since: u64 = 0,
    run_frames: u32 = 0,
    visible: bool = true,
    next_tick: u64 = 0,
    last_step: u64 = 0,
    ring_moves: bool = false,

    /// Every Wayland message: the display's own, the window's, then the seat's.
    pub fn handle(self: *Window, m: wl.Message) !void {
        _ = try self.display.handle(m);
        if (!self.hidden) if (try self.toplevel.handle(m)) |e| switch (e) {
            .configure => self.configured(),
            .close => self.closeWindow(.closed),
            .frame => self.presented(),
            .visible => |seen| if (seen) self.presented() else self.unseen(),
            else => {},
        };
        if (try self.seat.handle(m)) |e| self.take(e);
    }

    /// After the messages: the socket, the ring's clock, the frame, the requests, the next wake.
    pub fn update(self: *Window, loop: *surface.Loop) !void {
        if (loop.ready(self.link_slot) & linux.POLL.IN != 0) self.link.fill();
        const grant = self.link.grant;
        if (self.link.deliver(&self.ui)) {
            if (self.link.grant != grant) self.toplevel.surface.setMaxScale(grantScale(self.link.grant));
            // While waiting nothing is heard, so the ring rests.
            const moves = self.ui.ringMoves();
            if (moves != self.ring_moves) {
                self.ring_moves = moves;
                self.wake();
            }
        }
        if (self.colours_slot) |slot| if (loop.ready(slot) != 0 and self.colours.changed()) self.takeLook();
        // The sound process is gone: a window with no sound behind it must not linger.
        if (self.link.closed) return loop.stop();
        const now = sys.monoNs();
        while (self.seat.repeat(now)) |e| self.take(e);
        if (self.animating and now >= self.next_tick) self.tick(now);
        if (!self.hidden) if (self.toplevel.surface.check(now)) |_| self.unseen();
        try self.draw();
        self.sendRequests();
        loop.sources[self.link_slot].events = linux.POLL.IN | if (self.out_len > 0) @as(i16, linux.POLL.OUT) else 0;
        if (self.animating) loop.wakeAt(self.next_tick);
        loop.wakeAt(self.seat.deadline());
        if (!self.hidden) loop.wakeAt(self.toplevel.surface.deadline());
    }

    /// A configure was applied: the window's states may have changed.
    fn configured(self: *Window) void {
        const states = self.toplevel.states;
        if (states.activated != self.activated) {
            self.activated = states.activated;
            self.ui.request(.{ .focused = states.activated });
        }
        if (states.suspended != self.suspended) {
            self.suspended = states.suspended;
            log.notef("window.visible", "visible={}", .{!states.suspended});
            self.setVisible(!states.suspended);
        }
    }

    /// What the seat says.
    fn take(self: *Window, e: input.Event) void {
        switch (e) {
            .pointer => |f| self.pointerFrame(&f),
            .key => |k| self.keyEvent(k),
            .modifiers => |m| {
                self.ui.shift = m.shift;
                self.ui.ctrl = m.ctrl;
            },
            .focus => |f| if (!f.in) self.keysGone(),
            .devices => |d| {
                if (d.pointer_left != 0) self.pointerGone();
                if (d.keyboard_left != 0) self.keysGone();
            },
            .keymap => {},
        }
    }

    fn pointerFrame(self: *Window, f: *const input.Frame) void {
        if (self.hidden) return;
        const ours = self.toplevel.surface.id;
        if (f.left == ours and f.surface != ours) return self.pointerGone();
        if (f.surface != ours) return;
        if (f.entered or f.moved) {
            self.pointer_at = .{ f.x, f.y };
            self.ui.pointerMoved(f.x, f.y);
            if (self.ui.move_asked) {
                self.ui.move_asked = false;
                self.toplevel.move(self.seat.id, self.seat.lastSerial()) catch {};
            }
        }
        const x = self.pointer_at[0];
        const y = self.pointer_at[1];
        for (f.buttons()) |b| if (b.code == left_button) {
            if (b.pressed) self.ui.press(x, y) else self.ui.release(x, y);
        };
        if (f.scroll.dy != 0 or f.scroll.steps120[1] != 0) self.ui.wheel(x, y, f.scroll.dy, f.scroll.steps120[1]);
        self.setCursor();
    }

    fn pointerGone(self: *Window) void {
        self.ui.pointerLeft();
        self.pointer_at = .{ -1, -1 };
    }

    fn keysGone(self: *Window) void {
        self.ui.shift = false;
        self.ui.ctrl = false;
    }

    fn setCursor(self: *Window) void {
        if (self.pointer_at[0] < 0) return;
        const shape: input.Shape = switch (self.ui.cursorAt(self.pointer_at[0], self.pointer_at[1])) {
            .default => .default,
            .pointer => .pointer,
            .text => .text,
        };
        _ = self.seat.setCursor(shape) catch {};
    }

    /// Linux key codes to what the window understands, so no keymap is needed. The digits are
    /// the same on every layout KDE ships, top row and keypad alike.
    fn keyOf(self: *const Window, code: u32) ui_mod.Key {
        return switch (code) {
            1 => .escape,
            // 1 to 9, then 0.
            2...10 => .{ .digit = @intCast('1' + code - 2) },
            11 => .{ .digit = '0' },
            14 => .backspace,
            15 => if (self.ui.shift) .backtab else .tab,
            16 => if (self.ui.ctrl) .quit else .other,
            17 => if (self.ui.ctrl) .close else .other,
            20 => if (self.ui.ctrl) .other else .timer,
            28, 96 => .enter,
            30 => if (self.ui.ctrl) .select_all else .other,
            57 => .space,
            71 => .{ .digit = '7' },
            72 => .{ .digit = '8' },
            73 => .{ .digit = '9' },
            75 => .{ .digit = '4' },
            76 => .{ .digit = '5' },
            77 => .{ .digit = '6' },
            79 => .{ .digit = '1' },
            80 => .{ .digit = '2' },
            81 => .{ .digit = '3' },
            82 => .{ .digit = '0' },
            102 => .home,
            103 => .up,
            105 => .left,
            106 => .right,
            107 => .end,
            108 => .down,
            111 => .delete,
            else => .other,
        };
    }

    fn keyEvent(self: *Window, e: input.KeyEvent) void {
        if (self.hidden or e.state == .released) return;
        const k = self.keyOf(@backingInt(e.key));
        if (e.state == .repeated) {
            // Only keys that step something repeat; Tab, Escape and the shortcuts don't.
            switch (k) {
                .left, .right, .up, .down, .space, .enter, .digit, .backspace, .delete => self.ui.key(k, true),
                else => {},
            }
            return;
        }
        self.ui.key(k, false);
        if (k == .quit) return self.closeWindow(.quit);
        // Escape with nothing left to close, or Ctrl+W: what a title bar's button would do.
        if (k == .close or self.ui.away_asked) {
            self.ui.away_asked = false;
            self.closeWindow(.closed);
        }
    }

    /// The person closed it, or quit. The sound process decides what happens next; until then the
    /// window is gone from the screen and draws nothing. Destroyed, not just unmapped: lull never
    /// shows the same window again.
    fn closeWindow(self: *Window, why: enum { closed, quit }) void {
        if (self.hidden) return;
        if (why == .closed) self.ui.request(.closed);
        self.hidden = true;
        if (self.animating) self.stopRun(sys.monoNs());
        self.toplevel.deinit();
    }

    /// Dark or light, as the desktop is now.
    fn takeLook(self: *Window) void {
        const folder = self.config orelse return;
        const light = theme.current(folder.slice()) == .light;
        if (light == self.ring.light) return;
        self.ring.light = light;
        self.ui.pal = if (light) &look.light else &look.dark;
        self.paintRing();
        self.ui.dirty = true;
    }

    // ---- the ring ----

    fn paintRing(self: *Window) void {
        self.ring.paint(&self.ring_pixels, self.ring.size);
    }

    /// Draws the ring at its box's real size, so it is as sharp as the text around it.
    fn fitRing(self: *Window) void {
        const across = ui_mod.ringAcross(self.drawn);
        if (@min(across, ripples.most_size) == self.ring.size) return;
        self.ring.resize(across);
        self.paintRing();
    }

    fn ringArea(self: *const Window) Rect {
        return self.view(self.toplevel.surface.wanted()).cover(ui_mod.ring_left, ui_mod.ring_top, ui_mod.ring_size, ui_mod.ring_size, 1);
    }

    /// Starts the frames, if they aren't running.
    fn wake(self: *Window) void {
        if (self.animating or self.hidden or self.still) return;
        const now = sys.monoNs();
        self.animating = true;
        self.run_since = now;
        self.run_frames = 0;
        self.last_step = now;
        self.next_tick = now + frame_ns;
    }

    /// One frame of the ring. Stops the frames when there is nothing left to animate.
    fn tick(self: *Window, now: u64) void {
        if (self.link.takeDue(now)) |levels| self.ring.listen(levels);
        const seconds = @min(@as(f32, @floatFromInt(now -| self.last_step)) / std.time.ns_per_s, longest_step);
        self.last_step = now;
        if (!self.visible or !self.ring.advance(seconds, self.ring_moves)) {
            self.stopRun(now);
            return;
        }
        self.paintRing();
        self.toplevel.surface.damageRect(self.ringArea());
        // Fixed deadlines: a late wake-up doesn't push back every later frame.
        self.next_tick += frame_ns;
        if (self.next_tick <= now) self.next_tick = now + frame_ns;
    }

    /// The ring stops. A run of a few seconds or more logs the rate it really reached the screen at.
    fn stopRun(self: *Window, now: u64) void {
        self.animating = false;
        const ns = now -| self.run_since;
        if (ns < 3 * std.time.ns_per_s) return;
        const seconds = @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
        log.notef("window.ring_stopped", "seconds={d:.0} fps={d:.1}", .{ seconds, @as(f64, @floatFromInt(self.run_frames)) / seconds });
    }

    /// zui's unseen rule: a frame asked for a second ago hasn't reached the screen. The compositor
    /// stops frame callbacks for a window nobody can see.
    fn unseen(self: *Window) void {
        if (!self.visible) return;
        log.note("window.visible", "visible=false reason=no frames shown");
        self.visible = false;
        if (self.animating) self.stopRun(sys.monoNs());
        self.ui.request(.{ .watch = false });
    }

    fn setVisible(self: *Window, visible: bool) void {
        self.visible = visible;
        // With reduced motion nothing follows the levels, so don't have them worked out.
        self.ui.request(.{ .watch = visible and !self.still });
        if (visible) self.wake();
    }

    /// A frame reached the screen.
    fn presented(self: *Window) void {
        if (self.asked) |asked| {
            log.notef("window.first_frame", "ms={d}", .{(sys.wallNs() / std.time.ns_per_ms) -| asked});
            self.asked = null;
        }
        if (!self.visible and !self.suspended) {
            log.note("window.visible", "visible=true");
            self.setVisible(true);
        }
    }

    // ---- drawing ----

    /// A canvas with no pixels at `scale`: enough to work out the device rectangles to redraw.
    fn view(self: *const Window, scale: zui.draw.Scale) canvas_mod.Canvas {
        return .init(&.{}, 0, 0, scale, @constCast(&self.renderer));
    }

    fn draw(self: *Window) !void {
        if (self.hidden) return;
        const s = &self.toplevel.surface;
        const round = surface.Chrome.rounded(&self.toplevel);
        if (self.rounded != round) {
            self.rounded = round;
            s.damageAll();
        }
        try self.chrome.markOpaque(&self.toplevel, true);
        if (self.ui.dirty) {
            s.damageAll();
            self.ui.dirty = false;
            self.ui.timer_dirty = false;
        }
        if (self.ui.timer_dirty) {
            // A second of the timer: the pill, and the drawer if open, not the whole window.
            s.damageRect(self.ui.timerArea(&self.view(s.wanted())));
            self.ui.timer_dirty = false;
        }
        if (!self.toplevel.wantsFrame()) return;
        const frame = try self.toplevel.begin() orelse return;
        if (frame.scale.per120 != self.drawn.per120) {
            self.drawn = frame.scale;
            log.notef("window.buffers", "scale={d} bytes={d} grant={d}", .{ frame.scale.per120, link.pixelBytes(frame.scale.per120), self.link.grant });
            self.fitRing();
        }
        var c: canvas_mod.Canvas = .over(frame.canvas(), &self.renderer);
        const ring = self.ring_pixels[0 .. self.ring.size * self.ring.size];
        for (frame.redraw.items()) |area| {
            c.clip = area;
            self.ui.draw(&c, &self.fonts, ring, self.ring.size);
        }
        self.chrome.finish(&self.toplevel, frame.pixels, frame.width, frame.height, frame.scale, frame.redraw.items());
        try self.toplevel.present(&frame);
        if (self.animating) self.run_frames +%= 1;
    }

    /// Moves what the ui asked for into the outbox, whole lines only, and sends what the socket
    /// takes now. Never waits: what doesn't go now goes when the socket is writable, so a slow sound
    /// process can't hold the window up, and a line is never cut in half.
    fn sendRequests(self: *Window) void {
        var taken: usize = 0;
        for (self.ui.outbox[0..self.ui.outbox_len]) |entry| {
            var buf: [64]u8 = undefined;
            const line = entry.request.encode(&buf, entry.number);
            if (line.len > self.out.len - self.out_len) break;
            @memcpy(self.out[self.out_len..][0..line.len], line);
            self.out_len += line.len;
            taken += 1;
        }
        // The rest stays queued in the ui, in order.
        const left = self.ui.outbox_len - taken;
        std.mem.copyForwards(@TypeOf(self.ui.outbox[0]), self.ui.outbox[0..left], self.ui.outbox[taken..self.ui.outbox_len]);
        self.ui.outbox_len = left;
        while (self.out_len > 0) {
            const sent = sys.check(linux.sendto(0, &self.out, self.out_len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return,
                else => {
                    // The sound process is gone. The read side sees it and ends the window.
                    self.out_len = 0;
                    return;
                },
            };
            std.mem.copyForwards(u8, self.out[0 .. self.out_len - sent], self.out[sent..self.out_len]);
            self.out_len -= sent;
        }
    }
};

/// The Wayland error, if that is what went wrong, for the log.
pub fn problemText() []const u8 {
    return window.display.conn.problemText();
}

test "levels wait until they are heard" {
    var l: Link = .{};
    l.push(100, .{ .bass = 1 });
    l.push(200, .{ .bass = 2 });
    try std.testing.expect(l.takeDue(50) == null);
    try std.testing.expectEqual(@as(f32, 2), l.takeDue(250).?.bass);
    try std.testing.expectEqual(@as(usize, 0), l.queued);
}
