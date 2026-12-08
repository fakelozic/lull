//! The window process (`lull --window`). It holds no audio: closing or crashing it can't hurt the
//! sound, and all its memory comes back when it exits. It talks over the socket it was given as stdin.
//!
//! The Rust window used Slint. This one is drawn by hand: an xdg-shell window with server-side
//! decorations, painted in software into shared memory. One thread: Wayland, the socket and the
//! ring's 30 frames a second all wait in one poll.

const std = @import("std");
const sys = @import("../sys.zig");
const log = @import("../log.zig");
const link = @import("../link.zig");
const wire = @import("../wayland/wire.zig");
const ripples = @import("../visual/ripples.zig");
const ui_mod = @import("ui.zig");
const canvas_mod = @import("canvas.zig");
const fonts_mod = @import("fonts.zig");
const linux = std.os.linux;
const p = wire.p;

const Ui = ui_mod.Ui;
const Rect = canvas_mod.Rect;

/// How long the first frame may wait for the first snapshot, so it isn't blank and then filled in.
const first_snapshot: u64 = 80 * std.time.ns_per_ms;
/// 30 fps, the required minimum. At 60 Hz each frame shows for exactly two refreshes.
const frame_ns: u64 = 33_333_333;
/// The accent follows the ring five times a second. Every frame would repaint all the controls.
const accent_every = 6;
/// A longer gap (a stall, a sleep) doesn't make the animation leap.
const longest_step: f32 = 0.1;
/// Frames due without one reaching the screen before the window counts as hidden (1 s). The
/// compositor stops frame callbacks for a window nobody can see.
const unseen_limit = 30;
const most_queued = 64;
const left_button: u32 = 0x110;
const scale_one: u32 = 120;
/// Drawn at 3x at most, as the Rust lull did; the compositor stretches it beyond. Below that, the
/// grant from the sound process decides: see `drawScale`.
const most_scale: u32 = 3 * scale_one;
const least_scale: u32 = scale_one / 2;

comptime {
    // The sound process budgets memory with link's size: it must be the size drawn.
    std.debug.assert(ui_mod.width == link.window_width and ui_mod.height == link.window_height);
}

pub const Error = error{ NotOurs, Missing, OutOfMemory } || wire.Error;

/// The window's state. Static: the fonts, ring tables and scratch are large, and there is one window.
var window: Window = undefined;

/// Runs the window until the sound process goes away. `still` is reduced motion and `asked` is
/// when it was asked for, in ms since 1970, for the log.
pub fn run(still: bool, asked: ?u64) Error!void {
    // stdin must be the sound process's socket.
    if (sys.isTerminal(0)) return error.NotOurs;
    var addr: linux.sockaddr.un = undefined;
    var addr_len: linux.socklen_t = @sizeOf(linux.sockaddr.un);
    _ = sys.check(linux.getpeername(0, @ptrCast(&addr), &addr_len)) catch return error.NotOurs;

    const started = sys.monoNs();
    window = .{ .conn = .{ .fd = -1 }, .still = still, .asked = asked, .ring = undefined, .fonts = undefined };
    const w = &window;
    var body: []const u8 = undefined;
    w.fonts = fonts_mod.load(&body);
    log.notef("window.fonts", "body={s}", .{body});
    w.ring.init(still);
    w.paintRing();
    w.ui.tone = canvas_mod.Colour.rgb(w.ring.accent());
    try w.open();
    // The first frame should be the whole picture, so wait the moment it takes to arrive.
    w.link.waitForStatus(started + first_snapshot, &w.ui);
    w.ui.request(.hello);
    w.ui.request(.{ .watch = !still });
    w.sendRequests();
    try w.serve();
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

const Buffer = struct {
    id: u32 = 0,
    busy: bool = false,
    /// Where this buffer still differs from the canvas.
    stale: Rect = .{},
};

const Window = struct {
    conn: wire.Conn,
    link: Link = .{},
    /// Request lines on their way to the sound process.
    out: [4096]u8 = undefined,
    out_len: usize = 0,
    ui: Ui = .{},
    fonts: canvas_mod.Fonts,
    ring: ripples.Ripples,
    /// The ring as last painted, `ring.size` pixels across: its box at the display scale, up to 2x.
    ring_pixels: [ripples.most_size * ripples.most_size]u32 = undefined,
    still: bool,
    asked: ?u64,

    compositor: u32 = 0,
    shm: u32 = 0,
    wm: u32 = 0,
    seat: u32 = 0,
    viewporter: u32 = 0,
    scales: u32 = 0,
    cursors: u32 = 0,
    decorations: u32 = 0,
    activation: u32 = 0,

    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    viewport: u32 = 0,
    configured: bool = false,
    /// Closed by the person: unmapped, waiting for the sound process to end it.
    hidden: bool = false,
    activated: bool = false,
    suspended: bool = false,
    /// The whole scale the compositor prefers for this surface (wl_surface v6).
    whole_scale: u32 = scale_one,
    /// The fractional scale it prefers, once it has said. Drawn at only with a viewport.
    fractional_scale: ?u32 = null,
    /// The scale the buffers are drawn at now: the preferred one, within the grant.
    drawn: u32 = scale_one,

    pointer: u32 = 0,
    cursor: u32 = 0,
    pointer_serial: u32 = 0,
    pointer_at: [2]f32 = .{ -1, -1 },
    shown_cursor: ?ui_mod.Cursor = null,
    wheel: f32 = 0,
    keyboard: u32 = 0,
    shift: bool = false,
    repeat_rate: u32 = 25,
    repeat_delay: u32 = 600,
    repeat_key: ?u32 = null,
    repeat_at: u64 = 0,

    /// The picture, kept here so a frame copies only what changed into a free buffer.
    canvas: []u32 = &.{},
    memory: []align(std.heap.page_size_min) u8 = &.{},
    size: [2]usize = .{ 0, 0 },
    buffers: [2]Buffer = .{ .{}, .{} },
    /// Canvas areas to draw again.
    redraw: Rect = .{},
    /// Canvas areas changed since the last commit.
    damage: Rect = .{},
    /// A frame callback is out: the compositor hasn't shown the last commit yet.
    frame_pending: bool = false,

    animating: bool = false,
    /// This run of the ring: when it began and how many frames reached the compositor, for the log.
    run_since: u64 = 0,
    run_frames: u32 = 0,
    visible: bool = true,
    next_tick: u64 = 0,
    last_step: u64 = 0,
    count: u32 = 0,
    unseen: u32 = 0,
    ring_moves: bool = false,

    const Collect = struct {
        list: [64]struct { name: u32, interface: p.Interface, version: u32 } = undefined,
        count: usize = 0,
        pub const HandleError = wire.Error;
        pub fn handle(self: *Collect, m: wire.Message) wire.Error!void {
            if (m.interface != .wl_registry) return;
            switch (try m.decode(p.wl_registry)) {
                .global => |g| {
                    const interface = std.meta.stringToEnum(p.Interface, g.interface) orelse return;
                    if (self.count == self.list.len) return;
                    self.list[self.count] = .{ .name = g.name, .interface = interface, .version = g.version };
                    self.count += 1;
                },
                else => {},
            }
        }
        fn bind(self: *const Collect, c: *wire.Conn, registry: u32, comptime I: type, least: u32, most: u32) !u32 {
            for (self.list[0..self.count]) |g| {
                if (g.interface != @field(p.Interface, I.name) or g.version < least) continue;
                return p.wl_registry.bind(c, registry, I, @min(g.version, most), g.name);
            }
            return 0;
        }
    };

    fn open(self: *Window) Error!void {
        try self.conn.connect();
        const c = &self.conn;
        const registry = try p.wl_display.get_registry(c, 1);
        var globals: Collect = .{};
        try c.roundtrip(&globals);
        self.compositor = try globals.bind(c, registry, p.wl_compositor, 4, 6);
        self.shm = try globals.bind(c, registry, p.wl_shm, 1, 1);
        // Version 6 for the "suspended" state: a minimised window says so.
        self.wm = try globals.bind(c, registry, p.xdg_wm_base, 1, 6);
        if (self.compositor == 0 or self.shm == 0 or self.wm == 0) return error.Missing;
        self.seat = try globals.bind(c, registry, p.wl_seat, 5, 5);
        self.viewporter = try globals.bind(c, registry, p.wp_viewporter, 1, 1);
        self.scales = try globals.bind(c, registry, p.wp_fractional_scale_manager_v1, 1, 1);
        self.cursors = try globals.bind(c, registry, p.wp_cursor_shape_manager_v1, 1, 1);
        self.decorations = try globals.bind(c, registry, p.zxdg_decoration_manager_v1, 1, 1);
        self.activation = try globals.bind(c, registry, p.xdg_activation_v1, 1, 1);

        self.surface = try p.wl_compositor.create_surface(c, self.compositor);
        self.xdg_surface = try p.xdg_wm_base.get_xdg_surface(c, self.wm, self.surface);
        self.toplevel = try p.xdg_surface.get_toplevel(c, self.xdg_surface);
        // lull's name is lowercase everywhere it is shown.
        try p.xdg_toplevel.set_title(c, self.toplevel, "lull");
        try p.xdg_toplevel.set_app_id(c, self.toplevel, "lull");
        // One size, like the Rust window: the layout is fixed.
        try p.xdg_toplevel.set_min_size(c, self.toplevel, ui_mod.width, ui_mod.height);
        try p.xdg_toplevel.set_max_size(c, self.toplevel, ui_mod.width, ui_mod.height);
        if (self.decorations != 0) {
            const decoration = try p.zxdg_decoration_manager_v1.get_toplevel_decoration(c, self.decorations, self.toplevel);
            try p.zxdg_toplevel_decoration_v1.set_mode(c, decoration, p.zxdg_toplevel_decoration_v1.Mode.server_side);
        }
        if (self.scales != 0) _ = try p.wp_fractional_scale_manager_v1.get_fractional_scale(c, self.scales, self.surface);
        if (self.viewporter != 0) {
            self.viewport = try p.wp_viewporter.get_viewport(c, self.viewporter, self.surface);
            try p.wp_viewport.set_destination(c, self.viewport, ui_mod.width, ui_mod.height);
        }
        try p.wl_surface.commit(c, self.surface);
        // The token that lets this window come to the front, once.
        if (self.activation != 0) if (sys.getenv("XDG_ACTIVATION_TOKEN")) |token| {
            try p.xdg_activation_v1.activate(c, self.activation, token, self.surface);
        };
        try c.flushBlocking();
    }

    pub const HandleError = wire.Error || sys.Error;

    pub fn handle(self: *Window, m: wire.Message) HandleError!void {
        const c = &self.conn;
        switch (m.interface) {
            // Compositors without fractional scaling still say which whole scale suits the output.
            .wl_surface => switch (try m.decode(p.wl_surface)) {
                // Kept even when fractional scaling is offered: that one may never say anything.
                .preferred_buffer_scale => |e| {
                    self.whole_scale = @intCast(std.math.clamp(e.factor, 1, most_scale / scale_one) * scale_one);
                    self.redraw = self.whole();
                },
                else => {},
            },
            .xdg_wm_base => switch (try m.decode(p.xdg_wm_base)) {
                .ping => |e| try p.xdg_wm_base.pong(c, m.id, e.serial),
            },
            .xdg_surface => switch (try m.decode(p.xdg_surface)) {
                .configure => |e| {
                    try p.xdg_surface.ack_configure(c, m.id, e.serial);
                    if (!self.configured) self.redraw = self.whole();
                    self.configured = true;
                },
            },
            .xdg_toplevel => switch (try m.decode(p.xdg_toplevel)) {
                .configure => |e| {
                    var activated = false;
                    var suspended = false;
                    const states = std.mem.bytesAsSlice(u32, e.states.bytes[0 .. e.states.bytes.len / 4 * 4]);
                    for (states) |raw| {
                        const state = std.mem.littleToNative(u32, @bitCast(raw));
                        if (state == p.xdg_toplevel.State.activated) activated = true;
                        if (state == p.xdg_toplevel.State.suspended) suspended = true;
                    }
                    if (activated != self.activated) {
                        self.activated = activated;
                        self.ui.request(.{ .focused = activated });
                    }
                    if (suspended != self.suspended) {
                        self.suspended = suspended;
                        log.notef("window.visible", "visible={}", .{!suspended});
                        self.setVisible(!suspended);
                    }
                },
                .close => self.closeWindow(.closed),
                else => {},
            },
            .wl_callback => switch (try m.decode(p.wl_callback)) {
                .done => self.presented(),
            },
            .wp_fractional_scale_v1 => switch (try m.decode(p.wp_fractional_scale_v1)) {
                .preferred_scale => |e| {
                    self.fractional_scale = std.math.clamp(e.scale, least_scale, most_scale);
                    self.redraw = self.whole();
                },
            },
            .wl_buffer => switch (try m.decode(p.wl_buffer)) {
                .release => for (&self.buffers) |*b| {
                    if (b.id == m.id) b.busy = false;
                },
            },
            .wl_seat => switch (try m.decode(p.wl_seat)) {
                .capabilities => |e| try self.seatChanged(e.capabilities),
                else => {},
            },
            .wl_pointer => switch (try m.decode(p.wl_pointer)) {
                .enter => |e| {
                    self.pointer_serial = e.serial;
                    self.shown_cursor = null;
                    self.moved(@floatCast(e.surface_x.toFloat()), @floatCast(e.surface_y.toFloat()));
                },
                .motion => |e| self.moved(@floatCast(e.surface_x.toFloat()), @floatCast(e.surface_y.toFloat())),
                .leave => {
                    self.ui.pointerLeft();
                    self.pointer_at = .{ -1, -1 };
                },
                .button => |e| if (e.button == left_button) {
                    const x = self.pointer_at[0];
                    const y = self.pointer_at[1];
                    if (e.state == p.wl_pointer.ButtonState.pressed) self.ui.press(x, y) else self.ui.release(x, y);
                    self.setCursor();
                },
                .axis => |e| if (e.axis == p.wl_pointer.Axis.vertical_scroll) {
                    self.wheel += @floatCast(e.value.toFloat());
                },
                .frame => if (self.wheel != 0) {
                    self.ui.wheel(self.pointer_at[0], self.pointer_at[1], self.wheel);
                    self.wheel = 0;
                },
                else => {},
            },
            .wl_keyboard => switch (try m.decode(p.wl_keyboard)) {
                .keymap => |e| sys.close(@backingInt(e.fd)),
                .repeat_info => |e| {
                    self.repeat_rate = @intCast(@max(e.rate, 0));
                    self.repeat_delay = @intCast(@max(e.delay, 0));
                },
                .key => |e| self.keyEvent(e.key, e.state == p.wl_keyboard.KeyState.pressed),
                // Shift and Control are modifiers 0 and 2 in every xkb keymap KDE ships.
                .modifiers => |e| {
                    self.shift = e.mods_depressed & 1 != 0;
                    self.ui.shift = self.shift;
                    self.ui.ctrl = e.mods_depressed & 4 != 0;
                },
                .leave => {
                    self.repeat_key = null;
                    self.shift = false;
                    self.ui.shift = false;
                    self.ui.ctrl = false;
                },
                else => {},
            },
            else => {},
        }
    }

    fn seatChanged(self: *Window, capabilities: u32) !void {
        const c = &self.conn;
        const has_pointer = capabilities & p.wl_seat.Capability.pointer != 0;
        const has_keyboard = capabilities & p.wl_seat.Capability.keyboard != 0;
        if (has_pointer and self.pointer == 0) {
            self.pointer = try p.wl_seat.get_pointer(c, self.seat);
            if (self.cursors != 0) self.cursor = try p.wp_cursor_shape_manager_v1.get_pointer(c, self.cursors, self.pointer);
        } else if (!has_pointer and self.pointer != 0) {
            if (self.cursor != 0) try p.wp_cursor_shape_device_v1.destroy(c, self.cursor);
            try p.wl_pointer.release(c, self.pointer);
            self.pointer = 0;
            self.cursor = 0;
            self.shown_cursor = null;
            self.ui.pointerLeft();
        }
        if (has_keyboard and self.keyboard == 0) {
            self.keyboard = try p.wl_seat.get_keyboard(c, self.seat);
        } else if (!has_keyboard and self.keyboard != 0) {
            try p.wl_keyboard.release(c, self.keyboard);
            self.keyboard = 0;
            self.repeat_key = null;
            self.shift = false;
            self.ui.shift = false;
            self.ui.ctrl = false;
        }
    }

    fn moved(self: *Window, x: f32, y: f32) void {
        self.pointer_at = .{ x, y };
        self.ui.pointerMoved(x, y);
        self.setCursor();
    }

    fn setCursor(self: *Window) void {
        if (self.cursor == 0 or self.pointer_at[0] < 0) return;
        const want = self.ui.cursorAt(self.pointer_at[0], self.pointer_at[1]);
        if (self.shown_cursor == want) return;
        const S = p.wp_cursor_shape_device_v1.Shape;
        const shape = switch (want) {
            .default => S.default,
            .pointer => S.pointer,
            .text => S.text,
        };
        p.wp_cursor_shape_device_v1.set_shape(&self.conn, self.cursor, self.pointer_serial, shape) catch {};
        self.shown_cursor = want;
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
            15 => if (self.shift) .backtab else .tab,
            16 => if (self.ui.ctrl) .quit else .other,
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

    fn keyEvent(self: *Window, code: u32, down: bool) void {
        if (!down) {
            if (self.repeat_key == code) self.repeat_key = null;
            return;
        }
        const k = self.keyOf(code);
        self.ui.key(k, false);
        if (k == .quit) return self.closeWindow(.quit);
        const repeats = switch (k) {
            .left, .right, .up, .down, .space, .enter, .digit, .backspace, .delete => true,
            else => false,
        };
        if (repeats and self.repeat_rate > 0) {
            self.repeat_key = code;
            self.repeat_at = sys.monoNs() + @as(u64, self.repeat_delay) * std.time.ns_per_ms;
        } else self.repeat_key = null;
    }

    fn repeatDue(self: *Window, now: u64) void {
        const code = self.repeat_key orelse return;
        if (now < self.repeat_at) return;
        self.ui.key(self.keyOf(code), true);
        self.repeat_at = now + std.time.ns_per_s / @max(self.repeat_rate, 1);
    }

    /// The person closed it, or quit. The sound process decides what happens next; until then the
    /// window is off screen and draws nothing.
    fn closeWindow(self: *Window, why: enum { closed, quit }) void {
        if (self.hidden) return;
        if (why == .closed) self.ui.request(.closed);
        self.hidden = true;
        if (self.animating) self.stopRun(sys.monoNs());
        self.repeat_key = null;
        p.wl_surface.attach(&self.conn, self.surface, 0, 0, 0) catch {};
        p.wl_surface.commit(&self.conn, self.surface) catch {};
    }

    // ---- the ring ----

    fn paintRing(self: *Window) void {
        self.ring.paint(&self.ring_pixels, self.ring.size);
    }

    /// Draws the ring at its box's real size, so it is as sharp as the text around it.
    fn fitRing(self: *Window) void {
        const box = self.canvasView().cover(ui_mod.ring_left, ui_mod.ring_top, ui_mod.ring_size, ui_mod.ring_size, 0);
        const across: usize = @intCast(box.x1 - box.x0);
        if (@min(across, ripples.most_size) == self.ring.size) return;
        self.ring.resize(across);
        self.paintRing();
    }

    fn ringArea(self: *const Window) Rect {
        const c = self.canvasView();
        return c.cover(ui_mod.ring_left, ui_mod.ring_top, ui_mod.ring_size, ui_mod.ring_size, 1);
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
        self.unseen = 0;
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
        self.unseen += 1;
        if (self.unseen > unseen_limit) {
            log.note("window.visible", "visible=false reason=no frames shown");
            self.visible = false;
            self.stopRun(now);
            self.ui.request(.{ .watch = false });
            return;
        }
        self.paintRing();
        self.redraw = self.redraw.join(self.ringArea());
        self.count +%= 1;
        if (self.count % accent_every == 0) {
            const tone = canvas_mod.Colour.rgb(self.ring.accent());
            if (!tone.eql(self.ui.tone)) {
                self.ui.tone = tone;
                self.redraw = self.redraw.join(self.ui.toneArea(&self.canvasView()));
            }
        }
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

    fn setVisible(self: *Window, visible: bool) void {
        self.visible = visible;
        self.unseen = 0;
        // With reduced motion nothing follows the levels, so don't have them worked out.
        self.ui.request(.{ .watch = visible and !self.still });
        if (visible) self.wake();
    }

    /// A frame reached the screen.
    fn presented(self: *Window) void {
        self.frame_pending = false;
        self.unseen = 0;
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

    fn whole(self: *const Window) Rect {
        _ = self;
        return .{ .x0 = std.math.minInt(i32) / 2, .y0 = std.math.minInt(i32) / 2, .x1 = std.math.maxInt(i32) / 2, .y1 = std.math.maxInt(i32) / 2 };
    }

    /// The scale to draw at: the one the compositor prefers, lowered until the pixels fit in the
    /// grant. The grant is what keeps lull under its memory limit while two windows overlap; the
    /// compositor stretches what is drawn lower, and a raised grant makes it sharp again.
    fn drawScale(self: *const Window) u32 {
        // Without a viewport the buffer scale is a whole number, and the size must divide by it.
        const whole_only = self.viewport == 0;
        var scale: u32 = if (whole_only) self.whole_scale else self.fractional_scale orelse self.whole_scale;
        const step: u32 = if (whole_only) scale_one else 1;
        const least: u32 = if (whole_only) scale_one else least_scale;
        while (scale > least and link.pixelBytes(scale) > self.link.grant) scale -= step;
        return scale;
    }

    fn canvasView(self: *const Window) canvas_mod.Canvas {
        return .{
            .pixels = self.canvas,
            .width = self.size[0],
            .height = self.size[1],
            .scale = @as(f32, @floatFromInt(self.drawn)) / @as(f32, @floatFromInt(scale_one)),
            .clip = .{ .x1 = @intCast(self.size[0]), .y1 = @intCast(self.size[1]) },
        };
    }

    fn draw(self: *Window) !void {
        if (!self.configured or self.hidden) return;
        if (self.ui.dirty) {
            self.redraw = self.whole();
            self.ui.dirty = false;
            self.ui.timer_dirty = false;
        }
        if (self.ui.timer_dirty) {
            // A second of the timer: the pill, and the drawer if open, not the whole window.
            self.redraw = self.redraw.join(self.ui.timerArea(&self.canvasView()));
            self.ui.timer_dirty = false;
        }
        const scale = self.drawScale();
        const w: usize = (@as(usize, link.window_width) * scale + scale_one / 2) / scale_one;
        const h: usize = (@as(usize, link.window_height) * scale + scale_one / 2) / scale_one;
        if (w != self.size[0] or h != self.size[1] or scale != self.drawn) {
            self.drawn = scale;
            try self.newBuffers(w, h);
            log.notef("window.buffers", "scale={d} bytes={d} grant={d}", .{ scale, link.pixelBytes(scale), self.link.grant });
            self.redraw = self.whole();
            self.fitRing();
        }
        var canvas = self.canvasView();
        const area = self.redraw.meet(canvas.clip);
        if (!area.isEmpty()) {
            canvas.clip = area;
            self.ui.draw(&canvas, &self.fonts, self.ring_pixels[0 .. self.ring.size * self.ring.size], self.ring.size);
            self.damage = self.damage.join(area);
            for (&self.buffers) |*b| b.stale = b.stale.join(area);
        }
        self.redraw = .{};
        // Wait for the compositor to show the last frame, and for a buffer it has let go of.
        if (self.damage.isEmpty() or self.frame_pending) return;
        const index: usize = for (self.buffers, 0..) |b, i| {
            if (!b.busy) break i;
        } else return;
        const buffer = &self.buffers[index];
        const pixels: [*]u32 = @ptrCast(@alignCast(self.memory.ptr));
        const target = pixels[index * w * h ..][0 .. w * h];
        const stale = buffer.stale;
        var y: usize = @intCast(stale.y0);
        while (y < stale.y1) : (y += 1) {
            const from = y * w + @as(usize, @intCast(stale.x0));
            const to = y * w + @as(usize, @intCast(stale.x1));
            @memcpy(target[from..to], self.canvas[from..to]);
        }
        buffer.stale = .{};
        buffer.busy = true;
        const c = &self.conn;
        const d = self.damage;
        _ = try p.wl_surface.frame(c, self.surface);
        self.frame_pending = true;
        try p.wl_surface.attach(c, self.surface, buffer.id, 0, 0);
        try p.wl_surface.damage_buffer(c, self.surface, d.x0, d.y0, d.x1 - d.x0, d.y1 - d.y0);
        if (self.viewport == 0) try p.wl_surface.set_buffer_scale(c, self.surface, @intCast(self.drawn / scale_one));
        try p.wl_surface.commit(c, self.surface);
        self.damage = .{};
        if (self.animating) self.run_frames +%= 1;
    }

    fn newBuffers(self: *Window, w: usize, h: usize) !void {
        const c = &self.conn;
        for (&self.buffers) |*b| if (b.id != 0) {
            try p.wl_buffer.destroy(c, b.id);
            b.* = .{};
        };
        if (self.memory.len > 0) _ = linux.munmap(self.memory.ptr, self.memory.len);
        self.memory = &.{};
        if (self.canvas.len > 0) std.heap.page_allocator.free(self.canvas);
        self.canvas = &.{};
        self.size = .{ 0, 0 };
        const bytes = w * h * 4;
        self.canvas = std.heap.page_allocator.alloc(u32, w * h) catch return error.OutOfMemory;
        const fd = try wire.sharedMemory("lull-window", bytes * 2);
        defer sys.close(fd);
        const addr = try sys.check(linux.mmap(null, bytes * 2, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0));
        self.memory = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(addr))[0 .. bytes * 2];
        const pool = try p.wl_shm.create_pool(c, self.shm, @fromBackingInt(@intCast(try sys.check(linux.dup(fd)))), @intCast(bytes * 2));
        for (&self.buffers, 0..) |*b, i| {
            b.id = try p.wl_shm_pool.create_buffer(c, pool, @intCast(i * bytes), @intCast(w), @intCast(h), @intCast(w * 4), p.wl_shm.Format.xrgb8888);
            b.stale = .{ .x1 = @intCast(w), .y1 = @intCast(h) };
        }
        try p.wl_shm_pool.destroy(c, pool);
        self.size = .{ w, h };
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

    fn serve(self: *Window) !void {
        while (true) {
            while (try self.conn.next()) |m| try self.handle(m);
            if (self.link.deliver(&self.ui)) {
                // While waiting nothing is heard, so the ring rests.
                const moves = self.ui.ringMoves();
                if (moves != self.ring_moves) {
                    self.ring_moves = moves;
                    self.wake();
                }
            }
            // The sound process is gone: a window with no sound behind it must not linger.
            if (self.link.closed) return;
            const now = sys.monoNs();
            self.repeatDue(now);
            if (self.animating and now >= self.next_tick) self.tick(now);
            try self.draw();
            self.sendRequests();
            const blocked = blk: {
                self.conn.flush() catch |err| switch (err) {
                    error.WouldBlock => break :blk true,
                    else => return err,
                };
                break :blk false;
            };
            var timeout: u64 = 60 * std.time.ns_per_s;
            if (self.animating) timeout = @min(timeout, self.next_tick -| sys.monoNs());
            if (self.repeat_key != null) timeout = @min(timeout, self.repeat_at -| sys.monoNs());
            var fds: [2]linux.pollfd = .{
                .{ .fd = self.conn.fd, .events = linux.POLL.IN | if (blocked) @as(i16, linux.POLL.OUT) else 0, .revents = 0 },
                .{ .fd = 0, .events = linux.POLL.IN | if (self.out_len > 0) @as(i16, linux.POLL.OUT) else 0, .revents = 0 },
            };
            // Even when a frame is already due: input and frame callbacks must never wait behind drawing.
            try sys.poll(&fds, timeout);
            // Bounded, so a compositor sending without pause can't keep the sound process's news and
            // the next frame waiting. What it hasn't read stays in the socket and wakes the next poll.
            if (fds[0].revents != 0) {
                var fills: usize = 0;
                while (fills < 8 and try self.conn.fill()) : (fills += 1) {
                    while (try self.conn.next()) |m| try self.handle(m);
                }
            }
            if (fds[1].revents != 0) self.link.fill();
        }
    }
};

/// The Wayland error, if that is what went wrong, for the log.
pub fn problemText() []const u8 {
    return window.conn.problemText();
}

test "levels wait until they are heard" {
    var l: Link = .{};
    l.push(100, .{ .bass = 1 });
    l.push(200, .{ .bass = 2 });
    try std.testing.expect(l.takeDue(50) == null);
    try std.testing.expectEqual(@as(f32, 2), l.takeDue(250).?.bass);
    try std.testing.expectEqual(@as(usize, 0), l.queued);
}
