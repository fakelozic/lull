//! A small Wayland client: the wire format over a Unix socket, with no libwayland.
//!
//! Requests are typed functions generated from the protocol XML (see tools/scanner.zig), which
//! call `send` here. Events come out of `next` one at a time and are decoded by the caller with
//! `Message.decode(p.some_interface)`, so handling an event is an ordinary `switch`.

const std = @import("std");
const sys = @import("../sys.zig");
pub const p = @import("protocol");
const linux = std.os.linux;

/// Most objects alive at once. tomat uses a few dozen.
const max_objects = 512;
/// The protocol's own cap on file descriptors in one message batch.
const max_fds = 28;
/// Longest message the protocol allows.
const max_message = 4096;

pub const Error = sys.Error || error{ Closed, Protocol, TooManyObjects, BadMessage, Timeout, NoDisplay, NameTooLong };

pub const Message = struct {
    id: u32,
    interface: p.Interface,
    opcode: u16,
    body: []align(4) const u8,
    conn: *Conn,

    /// The event, as `I.Event`. Strings and arrays point into the receive buffer, which holds
    /// until the next `Conn.fill`.
    pub fn decode(m: Message, comptime I: type) Error!I.Event {
        const info = @typeInfo(I.Event).@"union";
        inline for (info.field_names, info.field_types, 0..) |field_name, Field, opcode| {
            if (opcode == m.opcode) {
                var reader: Reader = .{ .body = m.body, .conn = m.conn };
                const value = try reader.args(Field);
                if (reader.at != m.body.len) return error.BadMessage;
                return @unionInit(I.Event, field_name, value);
            }
        }
        return error.BadMessage;
    }
};

const Reader = struct {
    body: []align(4) const u8,
    at: usize = 0,
    conn: *Conn,

    fn word(r: *Reader) Error!u32 {
        if (r.at + 4 > r.body.len) return error.BadMessage;
        const value = std.mem.readInt(u32, r.body[r.at..][0..4], .little);
        r.at += 4;
        return value;
    }

    fn bytes(r: *Reader) Error![]const u8 {
        const len = try r.word();
        // Checked before any arithmetic, so a hostile length can't overflow.
        if (len > r.body.len - r.at) return error.BadMessage;
        const padded = (len + 3) & ~@as(u32, 3);
        if (r.at + padded > r.body.len) return error.BadMessage;
        const out = r.body[r.at..][0..len];
        r.at += padded;
        return out;
    }

    fn args(r: *Reader, comptime T: type) Error!T {
        var value: T = undefined;
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types) |field_name, Field| {
            @field(value, field_name) = switch (Field) {
                u32 => try r.word(),
                i32 => @bitCast(try r.word()),
                p.Fixed => @fromBackingInt(@intCast(@as(i32, @bitCast(try r.word())))),
                // A string's length counts its NUL; a null string has length 0.
                []const u8 => blk: {
                    const raw = try r.bytes();
                    break :blk if (raw.len == 0) raw else raw[0 .. raw.len - 1];
                },
                p.Array => .{ .bytes = try r.bytes() },
                p.Fd => try r.conn.takeFd(),
                else => @compileError("no wire type for " ++ @typeName(Field)),
            };
        }
        return value;
    }
};

const Slot = struct {
    interface: p.Interface = .unknown,
    used: bool = false,
    /// Destroyed by us: its events until the server's delete_id are dropped.
    gone: bool = false,
};

var socket_taken = false;

pub const Conn = struct {
    fd: sys.fd_t,
    out: [max_message * 2]u8 = undefined,
    out_len: usize = 0,
    out_fds: [max_fds]sys.fd_t = undefined,
    out_fd_len: usize = 0,
    in: [max_message * 2]u8 align(4) = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    in_fds: [max_fds * 2]sys.fd_t = undefined,
    in_fd_len: usize = 0,
    objects: [max_objects]Slot = @splat(.{}),
    /// The protocol error the server sent last, for the log.
    problem: [256]u8 = undefined,
    problem_len: usize = 0,

    /// Connects to the compositor named by the environment, as libwayland does.
    pub fn connect(self: *Conn) Error!void {
        self.* = .{ .fd = -1 };
        // An inherited socket is good for one connection: a reconnect must not adopt whatever
        // descriptor has that number by then. Children never see the variable (spawn.zig).
        const inherited = if (socket_taken) null else sys.getenv("WAYLAND_SOCKET");
        socket_taken = true;
        if (inherited) |text| {
            const fd = std.fmt.parseInt(i32, text, 10) catch return error.NoDisplay;
            _ = sys.check(linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC)) catch return error.NoDisplay;
            self.fd = fd;
        } else {
            const display = sys.getenv("WAYLAND_DISPLAY") orelse "wayland-0";
            const path = if (display.len > 0 and display[0] == '/')
                try sys.Path.from(display)
            else
                try sys.Path.join(&.{ sys.getenv("XDG_RUNTIME_DIR") orelse return error.NoDisplay, display });
            const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
            errdefer sys.close(fd);
            const addr = try sys.unixAddress(path.slice());
            _ = sys.check(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) catch return error.NoDisplay;
            self.fd = fd;
        }
        try sys.setNonblocking(self.fd, true);
        self.objects[1] = .{ .interface = .wl_display, .used = true };
    }

    pub fn deinit(self: *Conn) void {
        for (self.in_fds[0..self.in_fd_len]) |fd| sys.close(fd);
        self.in_fd_len = 0;
        // Descriptors queued but never sent are still ours.
        for (self.out_fds[0..self.out_fd_len]) |fd| sys.close(fd);
        self.out_fd_len = 0;
        self.out_len = 0;
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
    }

    /// A new client object id for `interface`.
    pub fn create(self: *Conn, interface: p.Interface) Error!u32 {
        for (self.objects[2..], 2..) |*slot, id| {
            if (!slot.used) {
                slot.* = .{ .interface = interface, .used = true };
                return @intCast(id);
            }
        }
        return error.TooManyObjects;
    }

    /// We destroyed it: drop its events until the server confirms.
    pub fn forget(self: *Conn, id: u32) void {
        if (id < max_objects) self.objects[id].gone = true;
    }

    /// Queues a request. Flushes first if the buffer is full.
    pub fn send(self: *Conn, id: u32, opcode: u16, args: anytype) Error!void {
        const size = comptime_size: {
            var n: usize = 8;
            inline for (args) |arg| n += argSize(arg);
            break :comptime_size n;
        };
        if (size > max_message) return error.BadMessage;
        var fds: usize = 0;
        inline for (args) |arg| {
            if (@TypeOf(arg) == p.Fd) fds += 1;
        }
        if (self.out_len + size > self.out.len or self.out_fd_len + fds > self.out_fds.len) {
            self.flushBlocking() catch |err| {
                // The request never went out, so the descriptors it carried would leak.
                inline for (args) |arg| {
                    if (@TypeOf(arg) == p.Fd) sys.close(@backingInt(arg));
                }
                return err;
            };
        }

        self.put(id);
        self.put(@as(u32, @intCast(size)) << 16 | opcode);
        inline for (args) |arg| {
            switch (@TypeOf(arg)) {
                u32 => self.put(arg),
                i32 => self.put(@bitCast(arg)),
                p.Fixed => self.put(@bitCast(@backingInt(arg))),
                []const u8 => self.putBytes(arg, true),
                ?[]const u8 => if (arg) |text| self.putBytes(text, true) else self.put(0),
                p.Array => self.putBytes(arg.bytes, false),
                p.Fd => {
                    self.out_fds[self.out_fd_len] = @backingInt(arg);
                    self.out_fd_len += 1;
                },
                else => @compileError("no wire type for " ++ @typeName(@TypeOf(arg))),
            }
        }
    }

    fn argSize(arg: anytype) usize {
        return switch (@TypeOf(arg)) {
            u32, i32, p.Fixed => 4,
            []const u8 => 4 + ((arg.len + 1 + 3) & ~@as(usize, 3)),
            ?[]const u8 => if (arg) |text| 4 + ((text.len + 1 + 3) & ~@as(usize, 3)) else 4,
            p.Array => 4 + ((arg.bytes.len + 3) & ~@as(usize, 3)),
            p.Fd => 0,
            else => @compileError("no wire type for " ++ @typeName(@TypeOf(arg))),
        };
    }

    fn put(self: *Conn, value: u32) void {
        std.mem.writeInt(u32, self.out[self.out_len..][0..4], value, .little);
        self.out_len += 4;
    }

    fn putBytes(self: *Conn, bytes: []const u8, nul: bool) void {
        const len = bytes.len + @intFromBool(nul);
        self.put(@intCast(len));
        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        const padded = (len + 3) & ~@as(usize, 3);
        @memset(self.out[self.out_len + bytes.len ..][0 .. padded - bytes.len], 0);
        self.out_len += padded;
    }

    /// Sends what is queued. WouldBlock means the socket is full: poll for POLLOUT and try again.
    pub fn flush(self: *Conn) Error!void {
        while (self.out_len > 0) {
            var iov = [_]std.posix.iovec_const{.{ .base = &self.out, .len = self.out_len }};
            var control: [cmsgSpace(max_fds * @sizeOf(sys.fd_t))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            var msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = null, .controllen = 0, .flags = 0 };
            if (self.out_fd_len > 0) {
                const data_len = self.out_fd_len * @sizeOf(sys.fd_t);
                const header: linux.cmsghdr = .{ .len = cmsgLen(data_len), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
                @memcpy(control[0..@sizeOf(linux.cmsghdr)], std.mem.asBytes(&header));
                @memcpy(control[@sizeOf(linux.cmsghdr)..][0..data_len], std.mem.sliceAsBytes(self.out_fds[0..self.out_fd_len]));
                msg.control = &control;
                msg.controllen = cmsgSpace(data_len);
            }
            const sent = sys.check(linux.sendmsg(self.fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return error.WouldBlock,
                else => return error.Closed,
            };
            // The descriptors went with the first byte; ours can close now.
            for (self.out_fds[0..self.out_fd_len]) |fd| sys.close(fd);
            self.out_fd_len = 0;
            std.mem.copyForwards(u8, self.out[0 .. self.out_len - sent], self.out[sent..self.out_len]);
            self.out_len -= sent;
        }
    }

    /// Flushes, waiting up to two seconds for room.
    pub fn flushBlocking(self: *Conn) Error!void {
        const deadline = sys.monoNs() + 2 * std.time.ns_per_s;
        while (true) {
            self.flush() catch |err| switch (err) {
                error.WouldBlock => {
                    const now = sys.monoNs();
                    if (now >= deadline) return error.Timeout;
                    var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.OUT }};
                    try sys.poll(&fds, deadline - now);
                    continue;
                },
                else => return err,
            };
            return;
        }
    }

    /// Reads what the server sent, without waiting. False if nothing was there.
    pub fn fill(self: *Conn) Error!bool {
        // Keep the unread part of a message at the front.
        if (self.in_start > 0) {
            std.mem.copyForwards(u8, self.in[0 .. self.in_end - self.in_start], self.in[self.in_start..self.in_end]);
            self.in_end -= self.in_start;
            self.in_start = 0;
        }
        if (self.in_end == self.in.len) return error.BadMessage;
        var iov = [_]std.posix.iovec{.{ .base = self.in[self.in_end..].ptr, .len = self.in.len - self.in_end }};
        var control: [cmsgSpace(max_fds * @sizeOf(sys.fd_t))]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const got = while (true) {
            break sys.check(linux.recvmsg(self.fd, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return false,
                else => return error.Closed,
            };
        };
        if (got == 0) return error.Closed;
        self.in_end += got;
        // Any descriptors that came along, in order.
        var at: usize = 0;
        while (at + @sizeOf(linux.cmsghdr) <= msg.controllen) {
            const header = std.mem.bytesToValue(linux.cmsghdr, control[at..][0..@sizeOf(linux.cmsghdr)]);
            if (header.len < @sizeOf(linux.cmsghdr)) break;
            if (header.level == linux.SOL.SOCKET and header.type == linux.SCM.RIGHTS) {
                const count = (header.len - @sizeOf(linux.cmsghdr)) / @sizeOf(sys.fd_t);
                for (0..count) |i| {
                    const fd = std.mem.bytesToValue(sys.fd_t, control[at + @sizeOf(linux.cmsghdr) + i * 4 ..][0..4]);
                    if (self.in_fd_len < self.in_fds.len) {
                        self.in_fds[self.in_fd_len] = fd;
                        self.in_fd_len += 1;
                    } else sys.close(fd);
                }
            }
            at += cmsgAlign(header.len);
        }
        return true;
    }

    fn takeFd(self: *Conn) Error!p.Fd {
        if (self.in_fd_len == 0) return error.BadMessage;
        const fd = self.in_fds[0];
        std.mem.copyForwards(sys.fd_t, self.in_fds[0 .. self.in_fd_len - 1], self.in_fds[1..self.in_fd_len]);
        self.in_fd_len -= 1;
        return @fromBackingInt(@intCast(fd));
    }

    /// The next whole event already read, or null. Bookkeeping events of the display itself
    /// (delete_id, error) are handled here.
    pub fn next(self: *Conn) Error!?Message {
        while (true) {
            const waiting = self.in_end - self.in_start;
            if (waiting < 8) return null;
            const head = self.in[self.in_start..];
            const id = std.mem.readInt(u32, head[0..4], .little);
            const word = std.mem.readInt(u32, head[4..8], .little);
            const size = word >> 16;
            if (size < 8 or size % 4 != 0) return error.BadMessage;
            if (waiting < size) return null;
            const slot = if (id < max_objects) self.objects[id] else Slot{};
            // A message's descriptors may come after its bytes: wait for them before consuming it.
            if (fdsIn(slot.interface, @intCast(word & 0xffff)) > self.in_fd_len) return null;
            const body: []align(4) const u8 = @alignCast(self.in[self.in_start + 8 .. self.in_start + size]);
            self.in_start += size;
            const message: Message = .{ .id = id, .interface = slot.interface, .opcode = @intCast(word & 0xffff), .body = body, .conn = self };
            if (id == 1) {
                switch (try message.decode(p.wl_display)) {
                    .delete_id => |e| if (e.id < max_objects) {
                        self.objects[e.id] = .{};
                    },
                    .@"error" => |e| {
                        const text = std.fmt.bufPrint(&self.problem, "object {d}, code {d}: {s}", .{ e.object_id, e.code, e.message }) catch "";
                        self.problem_len = text.len;
                        return error.Protocol;
                    },
                }
                continue;
            }
            if (!slot.used or slot.gone) {
                // Events can carry descriptors; take them even for objects we no longer want.
                for (0..fdsIn(slot.interface, message.opcode)) |_| {
                    const fd = self.takeFd() catch break;
                    sys.close(@backingInt(fd));
                }
                continue;
            }
            return message;
        }
    }

    /// What the server said in its last protocol error.
    pub fn problemText(self: *const Conn) []const u8 {
        return self.problem[0..self.problem_len];
    }

    /// Sends everything and handles events until the server has answered all of it.
    /// `handler.handle(message)` sees each event on the way.
    pub fn roundtrip(self: *Conn, handler: anytype) (Error || @TypeOf(handler.*).HandleError)!void {
        const callback = try p.wl_display.sync(self, 1);
        try self.flushBlocking();
        const deadline = sys.monoNs() + 5 * std.time.ns_per_s;
        while (true) {
            while (try self.next()) |message| {
                // wl_callback has one event, done (0).
                if (message.id == callback and message.opcode == 0) {
                    self.objects[callback].gone = true;
                    return;
                }
                try handler.handle(message);
            }
            // Checked on every turn: a server that never stops sending still runs out of time.
            const now = sys.monoNs();
            if (now >= deadline) return error.Timeout;
            if (try self.fill()) continue;
            var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN }};
            try sys.poll(&fds, deadline - now);
        }
    }
};

/// How many descriptors an event carries, from the generated types.
fn fdsIn(interface: p.Interface, opcode: u16) usize {
    switch (interface) {
        .unknown => return 0,
        inline else => |tag| {
            const info = @typeInfo(@field(p, @tagName(tag)).Event).@"union";
            inline for (info.field_types, 0..) |Field, i| {
                if (i == opcode) {
                    var n: usize = 0;
                    inline for (@typeInfo(Field).@"struct".field_types) |T| {
                        if (T == p.Fd) n += 1;
                    }
                    return n;
                }
            }
            return 0;
        },
    }
}

fn cmsgAlign(len: usize) usize {
    return (len + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
}

fn cmsgLen(data: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + data;
}

fn cmsgSpace(data: usize) usize {
    return cmsgAlign(@sizeOf(linux.cmsghdr)) + cmsgAlign(data);
}

/// A shared-memory file of `size` bytes, close-on-exec.
pub fn sharedMemory(name: [*:0]const u8, size: usize) sys.Error!sys.fd_t {
    const fd: sys.fd_t = @intCast(try sys.check(linux.memfd_create(name, linux.MFD.CLOEXEC)));
    errdefer sys.close(fd);
    _ = try sys.check(linux.ftruncate(fd, @intCast(size)));
    return fd;
}

test "requests are encoded as the protocol says" {
    var c: Conn = .{ .fd = -1 };
    c.objects[1] = .{ .interface = .wl_display, .used = true };
    const surface = try c.create(.wl_surface);
    try std.testing.expectEqual(@as(u32, 2), surface);
    try p.wl_surface.damage_buffer(&c, surface, 1, 2, 3, -1);
    try std.testing.expectEqualSlices(u32, &.{ 2, (24 << 16) | 9, 1, 2, 3, 0xffffffff }, std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(c.out[0..24]))));
    c.out_len = 0;
    const xdg = try p.xdg_wm_base.get_xdg_surface(&c, 3, surface);
    try std.testing.expectEqual(@as(u32, 3), xdg);
    try p.xdg_toplevel.set_title(&c, 4, "lull");
    // header, new id, surface; then header, then "lull\0" with its length, padded to 8 bytes
    try std.testing.expectEqual(@as(usize, 16 + 8 + 4 + 8), c.out_len);
    try std.testing.expectEqualStrings("lull\x00\x00\x00\x00", c.out[28..36]);
}

test "events are decoded by opcode, strings without their NUL" {
    var c: Conn = .{ .fd = -1 };
    c.objects[1] = .{ .interface = .wl_display, .used = true };
    const registry = try c.create(.wl_registry);
    // global(name 7, "wl_output", version 4)
    const words = [_]u32{ registry, (32 << 16) | 0, 7, 10, 0x6f5f6c77, 0x75707475, 0x74, 4 };
    @memcpy(c.in[0..32], std.mem.sliceAsBytes(&words));
    c.in_end = 32;
    const message = (try c.next()).?;
    const event = try message.decode(p.wl_registry);
    try std.testing.expectEqual(@as(u32, 7), event.global.name);
    try std.testing.expectEqualStrings("wl_output", event.global.interface);
    try std.testing.expectEqual(@as(u32, 4), event.global.version);
    try std.testing.expect((try c.next()) == null);
}
