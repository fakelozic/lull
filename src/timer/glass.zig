//! The glass: a small frosted timer that floats above every window.
//!
//! Clicks pass through it. While it is movable it can be dragged, and it remembers where it was
//! left. It never takes keyboard focus. It follows KDE between smoked (dark) and light, live.
//!
//! There are two surfaces. The **pill** is what you see, and no click ever lands on it. While the
//! glass is movable there is also a **catcher**: an invisible surface over the whole monitor that
//! takes clicks only where the pill is. Dragging moves the pill under a catcher that stays put, so
//! pointer positions never shift mid-drag.
//!
//! Taken from the Zig tomat. Here it lives on lull's main thread: its sockets join main's `poll`,
//! nothing here waits except while it opens, and it exists only while a timer runs, so an idle
//! lull holds no connection and none of its memory.

const std = @import("std");
const sys = @import("../sys.zig");
const log = @import("../log.zig");
const theme = @import("theme.zig");
const wire = @import("../wayland/wire.zig");
const paint = @import("glass/paint.zig");
const shape = @import("glass/shape.zig");
const place = @import("glass/place.zig");
const Phase = @import("timer.zig").Phase;

const p = wire.p;
const linux = std.os.linux;
const Pair = place.Pair;
const Face = paint.Face;

/// KDE keeps "dock" surfaces up during Show Desktop. Any other name gets hidden.
const scope = "dock";
/// Moves are sent at most this often, however fast the mouse reports.
const move_every: u64 = 8 * std.time.ns_per_ms;
/// How long to wait before coming back after the compositor closed the glass.
const come_back: u64 = std.time.ns_per_s;
const left_button: u32 = 0x110;
const max_monitors = 16;

/// What the glass shows.
pub const Showing = struct {
    phase: Phase,
    paused: bool,
    /// The time left, in ns, shown rounded up to the second.
    left: u64,
};

pub const Error = wire.Error || error{ NoLayerShell, Missing, OutOfMemory };

/// Where it reads the desktop's colours and keeps its place.
pub const Files = struct {
    /// The desktop's config folder, with `kdeglobals`. Only read.
    config: sys.Path,
    /// The saved place.
    position: sys.Path,
};

/// Its memory comes from the system and goes straight back: nothing of it stays once it is closed.
const gpa = std.heap.page_allocator;

const Monitor = struct {
    global: u32,
    output: u32,
    info: u32 = 0,
    name: [64]u8 = undefined,
    name_len: usize = 0,
    size: ?Pair = null,

    fn nameText(m: *const Monitor) []const u8 {
        return m.name[0..m.name_len];
    }
};

const Pill = struct {
    surface: u32,
    layer: u32,
    viewport: u32,
    ready: bool = false,
    drawn: ?Face = null,
    placed: ?Pair = null,
};

const Catcher = struct {
    surface: u32,
    layer: u32,
    viewport: u32,
    clear: u32 = 0,
    /// Its size, once the compositor gave it one.
    size: ?Pair = null,
    /// The size and pill position it was last set up for.
    set_for: ?[2]Pair = null,
};

const Pointer = struct {
    device: u32,
    cursor: u32,
    serial: u32 = 0,
    at: [2]f64 = .{ 0, 0 },
};

const Drag = struct {
    from: [2]f64,
    start: Pair,
    point: Pair,
    moved: bool = false,
    sent: ?u64 = null,
};

/// Two shared-memory buffers: one on screen, one to paint the next second into.
const Buffers = struct {
    memory: []align(std.heap.page_size_min) u8,
    pair: [2]u32,
    busy: [2]bool = .{ false, false },
    size: [2]usize,

    fn deinit(b: *Buffers, c: *wire.Conn) void {
        for (b.pair) |buffer| p.wl_buffer.destroy(c, buffer) catch {};
        _ = linux.munmap(b.memory.ptr, b.memory.len);
    }

    fn free(b: *const Buffers) ?usize {
        for (b.busy, 0..) |busy, i| if (!busy) return i;
        return null;
    }

    fn pixels(b: *Buffers, index: usize) []u8 {
        const bytes = b.size[0] * b.size[1] * 4;
        return b.memory[index * bytes ..][0..bytes];
    }
};

pub const Glass = struct {
    conn: wire.Conn,
    registry: u32 = 0,
    compositor: u32 = 0,
    shm: u32 = 0,
    layers: u32 = 0,
    viewporter: u32 = 0,
    effects: u32 = 0,
    scales: u32 = 0,
    outputs: u32 = 0,
    cursors: u32 = 0,
    seat: u32 = 0,

    showing: Showing,
    look: theme.Look,
    movable: bool = false,
    blur: bool = false,
    scale: u32 = paint.scale_one,
    monitors: [max_monitors]Monitor = undefined,
    monitor_count: usize = 0,
    /// The output the pill is on, once known.
    on: ?u32 = null,
    pill: ?Pill = null,
    effect: u32 = 0,
    fractional: u32 = 0,
    catcher: ?Catcher = null,
    pointer: ?Pointer = null,
    buffers: ?Buffers = null,
    spot: ?place.Spot = null,
    file: sys.Path,
    drag: ?Drag = null,
    reopen: ?u64 = null,
    watch: theme.Watch,
    config: sys.Path,
    scratch: paint.Scratch = .{},
    /// The socket is full: the rest waits for room (poll for POLLOUT).
    blocked: bool = false,

    /// Globals seen at start, before binding.
    const Global = struct { name: u32, interface: p.Interface, version: u32 };

    /// Puts a new glass on screen. Waits for the compositor's answers while it opens, a few ms.
    pub fn open(files: Files, showing: Showing) Error!*Glass {
        const self = try gpa.create(Glass);
        errdefer gpa.destroy(self);
        self.* = .{
            .conn = .{ .fd = -1 },
            .showing = showing,
            .look = .light,
            .file = files.position,
            .watch = .{ .fd = null },
            .config = files.config,
        };
        try self.conn.connect();
        errdefer self.conn.deinit();
        // Watch first, so a change made while reading is still seen.
        self.watch = .init(files.config.slice());
        errdefer self.watch.deinit();
        self.look = theme.current(files.config.slice());
        self.spot = place.Spot.load(self.file.z());
        errdefer self.freeMemory();
        try self.greet();
        return self;
    }

    /// The globals, the monitors and the first frame.
    fn greet(self: *Glass) Error!void {
        const c = &self.conn;
        self.registry = try p.wl_display.get_registry(c, 1);
        var globals: Collect = .{};
        try c.roundtrip(&globals);

        self.compositor = try globals.bind(c, self.registry, p.wl_compositor, 4, 4) orelse return error.Missing;
        self.shm = try globals.bind(c, self.registry, p.wl_shm, 1, 1) orelse return error.Missing;
        self.layers = try globals.bind(c, self.registry, p.zwlr_layer_shell_v1, 2, 4) orelse return error.NoLayerShell;
        self.viewporter = try globals.bind(c, self.registry, p.wp_viewporter, 1, 1) orelse return error.Missing;
        self.effects = try globals.bind(c, self.registry, p.ext_background_effect_manager_v1, 1, 1) orelse 0;
        self.scales = try globals.bind(c, self.registry, p.wp_fractional_scale_manager_v1, 1, 1) orelse 0;
        self.outputs = try globals.bind(c, self.registry, p.zxdg_output_manager_v1, 2, 3) orelse 0;
        self.cursors = try globals.bind(c, self.registry, p.wp_cursor_shape_manager_v1, 1, 1) orelse 0;
        self.seat = try globals.bind(c, self.registry, p.wl_seat, 5, 5) orelse 0;
        for (globals.list[0..globals.count]) |g| {
            if (g.interface == .wl_output) try self.addMonitor(g.name, g.version);
        }
        // Twice: monitors and the blur capability arrive, then each monitor's name and size.
        for (0..2) |_| try c.roundtrip(self);
        try self.update();
        try c.roundtrip(self);
        // A roundtrip stops at its own answer: what came after it in the same read waits here.
        try self.dispatch();
        try self.update();
        _ = try self.flush();
    }

    /// Takes the glass off the screen and gives back all it held: closing the connection destroys
    /// everything on it.
    pub fn close(self: *Glass) void {
        self.freeMemory();
        self.watch.deinit();
        self.conn.deinit();
        gpa.destroy(self);
    }

    fn freeMemory(self: *Glass) void {
        if (self.buffers) |b| _ = linux.munmap(b.memory.ptr, b.memory.len);
        self.buffers = null;
        self.scratch.deinit(gpa);
    }

    /// The display's socket, for main's poll. Wants POLLOUT too while `blocked`.
    pub fn displayFd(self: *const Glass) sys.fd_t {
        return self.conn.fd;
    }

    /// The colour folder's watch, for main's poll, or -1.
    pub fn themeFd(self: *const Glass) sys.fd_t {
        return self.watch.fd orelse -1;
    }

    pub fn show(self: *Glass, showing: Showing) void {
        self.showing = showing;
    }

    /// Movable, it can be dragged. Otherwise every click passes through it.
    pub fn setMovable(self: *Glass, movable: bool) void {
        self.movable = movable;
    }

    /// Reads what the display sent and handles it, without waiting.
    pub fn fillAndDispatch(self: *Glass) Error!void {
        // Bounded, so a compositor that never stops sending can't hold main here.
        var fills: usize = 0;
        while (fills < 8 and try self.conn.fill()) : (fills += 1) try self.dispatch();
        try self.dispatch();
    }

    /// Handles what is already read but not yet handled, without touching the socket. Main calls
    /// it before each update: after a roundtrip, events can wait in the buffer with the socket quiet.
    pub fn dispatchBuffered(self: *Glass) Error!void {
        try self.dispatch();
    }

    /// The desktop's colours may have changed: follow them.
    pub fn themeChanged(self: *Glass) void {
        if (self.watch.changed()) self.look = theme.current(self.config.slice());
    }

    /// Sends what is waiting. Sets `blocked` when the socket is full and the rest must wait for room.
    pub fn flush(self: *Glass) Error!bool {
        self.conn.flush() catch |err| switch (err) {
            error.WouldBlock => {
                self.blocked = true;
                return true;
            },
            else => return err,
        };
        self.blocked = false;
        return false;
    }

    fn dispatch(self: *Glass) Error!void {
        while (try self.conn.next()) |message| try self.handle(message);
    }

    pub const HandleError = Error;

    /// One event, handed to the state. Nothing is drawn here.
    pub fn handle(self: *Glass, m: wire.Message) Error!void {
        switch (m.interface) {
            .wl_registry => switch (try m.decode(p.wl_registry)) {
                .global => |g| if (std.mem.eql(u8, g.interface, "wl_output")) try self.addMonitor(g.name, g.version),
                .global_remove => |g| self.removeMonitor(g.name),
            },
            .wl_output => switch (try m.decode(p.wl_output)) {
                .name => |e| if (self.monitorBy(.output, m.id)) |monitor| {
                    const n = @min(e.name.len, monitor.name.len);
                    @memcpy(monitor.name[0..n], e.name[0..n]);
                    monitor.name_len = n;
                },
                else => {},
            },
            .zxdg_output_v1 => switch (try m.decode(p.zxdg_output_v1)) {
                .logical_size => |e| if (self.monitorBy(.info, m.id)) |monitor| {
                    monitor.size = .{ e.width, e.height };
                },
                else => {},
            },
            .wl_surface => switch (try m.decode(p.wl_surface)) {
                .enter => |e| if (self.pill) |pill| {
                    if (pill.surface == m.id and self.on == null) self.on = e.output;
                },
                else => {},
            },
            .zwlr_layer_surface_v1 => switch (try m.decode(p.zwlr_layer_surface_v1)) {
                .configure => |e| {
                    try p.zwlr_layer_surface_v1.ack_configure(&self.conn, m.id, e.serial);
                    if (self.pill) |*pill| if (pill.layer == m.id) {
                        pill.ready = true;
                    };
                    if (self.catcher) |*catcher| if (catcher.layer == m.id and e.width > 0 and e.height > 0 and e.width <= std.math.maxInt(i32) and e.height <= std.math.maxInt(i32)) {
                        catcher.size = .{ @intCast(e.width), @intCast(e.height) };
                    };
                },
                .closed => self.closed(),
            },
            .ext_background_effect_manager_v1 => switch (try m.decode(p.ext_background_effect_manager_v1)) {
                .capabilities => |e| {
                    const blur = e.flags & p.ext_background_effect_manager_v1.Capability.blur != 0;
                    // Only losing it is worth a line. Having it at the start would mark every timer's start.
                    if (self.blur and !blur) log.warn("glass.blur_off", "blur was switched off: the glass is nearly solid");
                    self.blur = blur;
                },
            },
            .wp_fractional_scale_v1 => switch (try m.decode(p.wp_fractional_scale_v1)) {
                .preferred_scale => |e| self.scale = std.math.clamp(e.scale, 60, paint.most_scale),
            },
            .wl_buffer => switch (try m.decode(p.wl_buffer)) {
                .release => if (self.buffers) |*b| {
                    for (b.pair, 0..) |buffer, i| if (buffer == m.id) {
                        b.busy[i] = false;
                    };
                },
            },
            .wl_seat => switch (try m.decode(p.wl_seat)) {
                .capabilities => |e| {
                    const has_pointer = e.capabilities & p.wl_seat.Capability.pointer != 0;
                    if (!has_pointer) {
                        self.release();
                        if (self.pointer) |ptr| {
                            if (ptr.cursor != 0) try p.wp_cursor_shape_device_v1.destroy(&self.conn, ptr.cursor);
                            try p.wl_pointer.release(&self.conn, ptr.device);
                        }
                        self.pointer = null;
                    } else if (self.pointer == null) {
                        const device = try p.wl_seat.get_pointer(&self.conn, self.seat);
                        const cursor = if (self.cursors != 0) try p.wp_cursor_shape_manager_v1.get_pointer(&self.conn, self.cursors, device) else 0;
                        self.pointer = .{ .device = device, .cursor = cursor };
                    }
                },
                else => {},
            },
            // Only the catcher takes input, so every position here is on the monitor.
            .wl_pointer => switch (try m.decode(p.wl_pointer)) {
                .enter => |e| {
                    if (self.pointer) |*ptr| {
                        ptr.serial = e.serial;
                        ptr.at = .{ e.surface_x.toFloat(), e.surface_y.toFloat() };
                    }
                    self.showCursor(p.wp_cursor_shape_device_v1.Shape.grab);
                },
                .motion => |e| self.pointerMoved(.{ e.surface_x.toFloat(), e.surface_y.toFloat() }),
                .button => |e| if (e.button == left_button) {
                    if (e.state == p.wl_pointer.ButtonState.pressed) self.press() else self.release();
                },
                .leave => self.release(),
                else => {},
            },
            else => {},
        }
    }

    const Which = enum { output, info, global };

    fn monitorBy(self: *Glass, which: Which, id: u32) ?*Monitor {
        for (self.monitors[0..self.monitor_count]) |*monitor| {
            const key = switch (which) {
                .output => monitor.output,
                .info => monitor.info,
                .global => monitor.global,
            };
            if (key == id) return monitor;
        }
        return null;
    }

    fn addMonitor(self: *Glass, global: u32, version: u32) Error!void {
        // Version 4 gives monitors names. Version 3 is the first that can be released.
        if (version < 3 or self.monitor_count == max_monitors) return;
        const c = &self.conn;
        const output = try p.wl_registry.bind(c, self.registry, p.wl_output, @min(version, 4), global);
        const info = if (self.outputs != 0) try p.zxdg_output_manager_v1.get_xdg_output(c, self.outputs, output) else 0;
        self.monitors[self.monitor_count] = .{ .global = global, .output = output, .info = info };
        self.monitor_count += 1;
    }

    fn removeMonitor(self: *Glass, global: u32) void {
        for (self.monitors[0..self.monitor_count], 0..) |monitor, i| {
            if (monitor.global != global) continue;
            if (self.on == monitor.output) self.closed();
            if (monitor.info != 0) p.zxdg_output_v1.destroy(&self.conn, monitor.info) catch {};
            p.wl_output.release(&self.conn, monitor.output) catch {};
            self.monitors[i] = self.monitors[self.monitor_count - 1];
            self.monitor_count -= 1;
            return;
        }
    }

    /// The compositor took the glass away. It comes back by itself.
    fn closed(self: *Glass) void {
        log.warn("glass.closed", "the display took it away: it comes back by itself");
        self.drag = null;
        self.dropCatcher();
        self.dropPill();
        self.on = null;
        self.reopen = sys.monoNs() + come_back;
    }

    fn dropPill(self: *Glass) void {
        const pill = self.pill orelse return;
        const c = &self.conn;
        if (self.effect != 0) p.ext_background_effect_surface_v1.destroy(c, self.effect) catch {};
        if (self.fractional != 0) p.wp_fractional_scale_v1.destroy(c, self.fractional) catch {};
        self.effect = 0;
        self.fractional = 0;
        p.wp_viewport.destroy(c, pill.viewport) catch {};
        p.zwlr_layer_surface_v1.destroy(c, pill.layer) catch {};
        p.wl_surface.destroy(c, pill.surface) catch {};
        self.pill = null;
    }

    fn dropCatcher(self: *Glass) void {
        const catcher = self.catcher orelse return;
        const c = &self.conn;
        p.wp_viewport.destroy(c, catcher.viewport) catch {};
        p.zwlr_layer_surface_v1.destroy(c, catcher.layer) catch {};
        p.wl_surface.destroy(c, catcher.surface) catch {};
        if (catcher.clear != 0) p.wl_buffer.destroy(c, catcher.clear) catch {};
        self.catcher = null;
    }

    fn here(self: *Glass) ?struct { monitor: *Monitor, screen: Pair } {
        const on = self.on orelse return null;
        const monitor = self.monitorBy(.output, on) orelse return null;
        return .{ .monitor = monitor, .screen = monitor.size orelse return null };
    }

    /// Where the pill belongs now. null until its monitor is known: then it's top centre.
    fn point(self: *Glass) ?Pair {
        const h = self.here() orelse return null;
        if (self.drag) |d| return d.point;
        if (self.spot) |*s| return s.point(h.screen);
        return place.home(h.screen);
    }

    /// How long until this needs to run again without an event.
    pub fn due(self: *const Glass, now: u64) ?u64 {
        if (self.reopen) |reopen| return reopen -| now;
        const d = self.drag orelse return null;
        const pill = self.pill orelse return null;
        const waiting = if (pill.placed) |placed| !std.meta.eql(placed, d.point) else true;
        const sent = d.sent orelse return null;
        return if (waiting) (sent + move_every) -| now else null;
    }

    /// Brings what is on screen up to date with the state. Sends nothing until `flush`.
    pub fn update(self: *Glass) Error!void {
        const now = sys.monoNs();
        if (self.reopen) |reopen| if (now < reopen) return;
        self.reopen = null;
        if (self.pill == null) return self.openPill();
        try self.updateCatcher();

        const target = self.point();
        const face: Face = .init(self.showing.phase, self.showing.paused, self.showing.left, self.look, self.blur, self.scale);
        const pill = if (self.pill) |*one| one else return;
        if (!pill.ready) return;
        const c = &self.conn;
        var commit = false;
        if (target) |at| {
            const moved = if (pill.placed) |placed| !std.meta.eql(placed, at) else true;
            const too_soon = if (self.drag) |d| (if (d.sent) |sent| now < sent + move_every else false) else false;
            if (moved and !too_soon) {
                try p.zwlr_layer_surface_v1.set_anchor(c, pill.layer, p.zwlr_layer_surface_v1.Anchor.top | p.zwlr_layer_surface_v1.Anchor.left);
                try p.zwlr_layer_surface_v1.set_margin(c, pill.layer, at[1], 0, 0, at[0]);
                pill.placed = at;
                commit = true;
                if (self.drag) |*d| d.sent = now;
            }
        }
        const redraw = if (pill.drawn) |drawn| !drawn.eql(face) else true;
        if (redraw) {
            const size = face.size();
            const fits = if (self.buffers) |b| std.mem.eql(usize, &b.size, &size) else false;
            if (!fits) try self.newBuffers(size);
            try self.scratch.fit(gpa, size);
            // With both buffers busy, the release event brings us back here.
            if (self.buffers) |*b| if (b.free()) |index| {
                paint.paint(&face, &self.scratch, b.pixels(index));
                b.busy[index] = true;
                try p.wl_surface.attach(c, pill.surface, b.pair[index], 0, 0);
                try p.wl_surface.damage_buffer(c, pill.surface, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
                pill.drawn = face;
                commit = true;
            };
        }
        if (commit) try p.wl_surface.commit(c, pill.surface);
    }

    fn newBuffers(self: *Glass, size: [2]usize) Error!void {
        const c = &self.conn;
        if (self.buffers) |*old| old.deinit(c);
        self.buffers = null;
        const bytes = size[0] * size[1] * 4;
        const fd = try wire.sharedMemory("lull-glass", bytes * 2);
        const addr = sys.check(linux.mmap(null, bytes * 2, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0)) catch |err| {
            sys.close(fd);
            return err;
        };
        const memory = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(addr))[0 .. bytes * 2];
        errdefer _ = linux.munmap(memory.ptr, memory.len);
        // The connection closes the descriptor once it is sent; the mapping stays.
        const pool = try p.wl_shm.create_pool(c, self.shm, @fromBackingInt(@intCast(fd)), @intCast(bytes * 2));
        var pair: [2]u32 = undefined;
        for (&pair, 0..) |*buffer, i| {
            buffer.* = try p.wl_shm_pool.create_buffer(c, pool, @intCast(i * bytes), @intCast(size[0]), @intCast(size[1]), @intCast(size[0] * 4), p.wl_shm.Format.argb8888);
        }
        try p.wl_shm_pool.destroy(c, pool);
        self.buffers = .{ .memory = memory, .pair = pair, .size = size };
    }

    fn openPill(self: *Glass) Error!void {
        const c = &self.conn;
        self.on = null;
        if (self.spot) |*s| {
            for (self.monitors[0..self.monitor_count]) |*monitor| {
                if (monitor.name_len > 0 and std.mem.eql(u8, monitor.nameText(), s.monitorName())) self.on = monitor.output;
            }
        }
        const surface = try p.wl_compositor.create_surface(c, self.compositor);
        const layer = try p.zwlr_layer_shell_v1.get_layer_surface(c, self.layers, surface, self.on orelse 0, p.zwlr_layer_shell_v1.Layer.overlay, scope);
        try p.zwlr_layer_surface_v1.set_size(c, layer, shape.width, shape.height);
        try p.zwlr_layer_surface_v1.set_anchor(c, layer, p.zwlr_layer_surface_v1.Anchor.top);
        try p.zwlr_layer_surface_v1.set_margin(c, layer, place.gap, 0, 0, 0);
        try p.zwlr_layer_surface_v1.set_exclusive_zone(c, layer, -1);
        try p.zwlr_layer_surface_v1.set_keyboard_interactivity(c, layer, p.zwlr_layer_surface_v1.KeyboardInteractivity.none);

        // An empty region: every click goes to what's underneath.
        const nothing = try p.wl_compositor.create_region(c, self.compositor);
        try p.wl_surface.set_input_region(c, surface, nothing);
        try p.wl_region.destroy(c, nothing);

        if (self.effects != 0) {
            self.effect = try p.ext_background_effect_manager_v1.get_background_effect(c, self.effects, surface);
            const region = try p.wl_compositor.create_region(c, self.compositor);
            for (shape.blurStrips()) |strip| try p.wl_region.add(c, region, strip.x, strip.y, strip.w, 1);
            try p.ext_background_effect_surface_v1.set_blur_region(c, self.effect, region);
            try p.wl_region.destroy(c, region);
        }
        if (self.scales != 0) self.fractional = try p.wp_fractional_scale_manager_v1.get_fractional_scale(c, self.scales, surface);
        const viewport = try p.wp_viewporter.get_viewport(c, self.viewporter, surface);
        try p.wp_viewport.set_destination(c, viewport, shape.width, shape.height);
        try p.wl_surface.commit(c, surface);
        self.pill = .{ .surface = surface, .layer = layer, .viewport = viewport };
    }

    fn updateCatcher(self: *Glass) Error!void {
        const on = if (self.movable) self.on else null;
        const target = self.point();
        if (on == null or target == null) {
            if (self.catcher != null) {
                self.dropCatcher();
                self.release();
            }
            return;
        }
        const c = &self.conn;
        if (self.catcher == null) {
            const surface = try p.wl_compositor.create_surface(c, self.compositor);
            const layer = try p.zwlr_layer_shell_v1.get_layer_surface(c, self.layers, surface, on.?, p.zwlr_layer_shell_v1.Layer.overlay, scope);
            const anchor = p.zwlr_layer_surface_v1.Anchor;
            try p.zwlr_layer_surface_v1.set_anchor(c, layer, anchor.top | anchor.bottom | anchor.left | anchor.right);
            try p.zwlr_layer_surface_v1.set_exclusive_zone(c, layer, -1);
            try p.zwlr_layer_surface_v1.set_keyboard_interactivity(c, layer, p.zwlr_layer_surface_v1.KeyboardInteractivity.none);
            // Until it knows where the pill is, it catches nothing.
            const nothing = try p.wl_compositor.create_region(c, self.compositor);
            try p.wl_surface.set_input_region(c, surface, nothing);
            try p.wl_region.destroy(c, nothing);
            const viewport = try p.wp_viewporter.get_viewport(c, self.viewporter, surface);
            try p.wl_surface.commit(c, surface);
            self.catcher = .{ .surface = surface, .layer = layer, .viewport = viewport };
        }
        const catcher = &self.catcher.?;
        const size = catcher.size orelse return;
        const at = target.?;
        // The press holds the pointer, so the region only needs to catch up after the drag.
        if (self.drag != null) return;
        if (catcher.set_for) |set| if (std.meta.eql(set[0], size) and std.meta.eql(set[1], at)) return;
        if (catcher.clear == 0) catcher.clear = try self.clearPixel();
        try p.wl_surface.attach(c, catcher.surface, catcher.clear, 0, 0);
        try p.wl_surface.damage_buffer(c, catcher.surface, 0, 0, 1, 1);
        try p.wp_viewport.set_destination(c, catcher.viewport, size[0], size[1]);
        const pill_only = try p.wl_compositor.create_region(c, self.compositor);
        try p.wl_region.add(c, pill_only, at[0], at[1], shape.width, shape.height);
        try p.wl_surface.set_input_region(c, catcher.surface, pill_only);
        try p.wl_region.destroy(c, pill_only);
        try p.wl_surface.commit(c, catcher.surface);
        catcher.set_for = .{ size, at };
    }

    /// One see-through pixel, stretched over the monitor. A full-size buffer would cost 8 MB at 1080p.
    fn clearPixel(self: *Glass) Error!u32 {
        const c = &self.conn;
        const fd = try wire.sharedMemory("lull-clear", 4);
        const pool = try p.wl_shm.create_pool(c, self.shm, @fromBackingInt(@intCast(fd)), 4);
        const buffer = try p.wl_shm_pool.create_buffer(c, pool, 0, 1, 1, 4, p.wl_shm.Format.argb8888);
        try p.wl_shm_pool.destroy(c, pool);
        return buffer;
    }

    fn showCursor(self: *Glass, which: u32) void {
        const ptr = self.pointer orelse return;
        if (ptr.cursor == 0) return;
        p.wp_cursor_shape_device_v1.set_shape(&self.conn, ptr.cursor, ptr.serial, which) catch {};
    }

    fn press(self: *Glass) void {
        const ptr = self.pointer orelse return;
        const start = self.point() orelse return;
        if (self.catcher == null) return;
        self.drag = .{ .from = ptr.at, .start = start, .point = start };
        self.showCursor(p.wp_cursor_shape_device_v1.Shape.grabbing);
    }

    fn pointerMoved(self: *Glass, at: [2]f64) void {
        if (self.pointer) |*ptr| ptr.at = at;
        const h = self.here() orelse return;
        const drag = if (self.drag) |*one| one else return;
        const by: Pair = .{ @intFromFloat(@round(at[0] - drag.from[0])), @intFromFloat(@round(at[1] - drag.from[1])) };
        if (by[0] != 0 or by[1] != 0 or drag.moved) {
            drag.moved = true;
            drag.point = place.settle(.{ drag.start[0] + by[0], drag.start[1] + by[1] }, h.screen);
        }
    }

    /// The drag is over: remember where it ended.
    fn release(self: *Glass) void {
        const drag = self.drag orelse return;
        self.drag = null;
        self.showCursor(p.wp_cursor_shape_device_v1.Shape.grab);
        if (!drag.moved) return;
        const h = self.here() orelse return;
        const spot = place.Spot.init(drag.point, h.screen, h.monitor.nameText());
        spot.save(self.file.slice()) catch |problem| log.warn("glass.place_not_saved", sys.describe(problem));
        self.spot = spot;
    }
};

/// The globals the compositor announced in the first roundtrip.
const Collect = struct {
    list: [64]Glass.Global = undefined,
    count: usize = 0,

    pub const HandleError = wire.Error;

    pub fn handle(self: *Collect, m: wire.Message) wire.Error!void {
        if (m.interface != .wl_registry) return;
        switch (try m.decode(p.wl_registry)) {
            .global => |g| {
                if (self.count == self.list.len) return;
                const interface = std.meta.stringToEnum(p.Interface, g.interface) orelse return;
                self.list[self.count] = .{ .name = g.name, .interface = interface, .version = g.version };
                self.count += 1;
            },
            .global_remove => {},
        }
    }

    /// Binds `I` with the highest version up to `most`. null if missing or older than `least`.
    fn bind(self: *const Collect, c: *wire.Conn, registry: u32, comptime I: type, least: u32, most: u32) wire.Error!?u32 {
        for (self.list[0..self.count]) |g| {
            if (g.interface != @field(p.Interface, I.name)) continue;
            if (g.version < least) return null;
            return try p.wl_registry.bind(c, registry, I, @min(g.version, most), g.name);
        }
        return null;
    }
};
