//! A connection to the session bus: the address, the EXTERNAL sign-in, and messages in and out.
//! Never blocks once connected: what the socket won't take waits in a buffer, and a message too
//! big for lull is read and dropped without being kept.

const std = @import("std");
const sys = @import("../sys.zig");
const wire = @import("wire.zig");
const linux = std.os.linux;

pub const Error = sys.Error || wire.Error || error{ NoBus, Refused, Timeout, Closed, NameTooLong };

/// Bytes that may wait to be sent: a few icon updates.
const out_size = 512 * 1024;
const in_size = wire.most_message + 4096;
/// How long connecting and signing in may take.
const connect_time: u64 = 2 * std.time.ns_per_s;

pub const Conn = struct {
    fd: sys.fd_t = -1,
    serial: u32 = 0,
    in: [in_size]u8 align(8) = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    /// Bytes still to throw away from a message that was too big.
    discard: usize = 0,
    out: []u8 = &.{},
    out_len: usize = 0,
    /// Room to build one message in.
    scratch: []u8 = &.{},

    /// Connects to the session bus and signs in. Blocks for at most two seconds.
    pub fn connect(self: *Conn) Error!void {
        self.* = .{};
        self.out = std.heap.c_allocator.alloc(u8, out_size) catch return error.NoBus;
        errdefer std.heap.c_allocator.free(self.out);
        self.scratch = std.heap.c_allocator.alloc(u8, 192 * 1024) catch return error.NoBus;
        errdefer std.heap.c_allocator.free(self.scratch);
        var addr: linux.sockaddr.un = undefined;
        const addr_len = try address(&addr);
        const fd: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
        errdefer sys.close(fd);
        try sys.setTimeout(fd, .read, connect_time);
        try sys.setTimeout(fd, .write, connect_time);
        _ = sys.check(linux.connect(fd, @ptrCast(&addr), addr_len)) catch return error.NoBus;
        // EXTERNAL: the bus checks our uid on the socket. The uid is sent as hex of its decimal digits.
        var uid_buf: [16]u8 = undefined;
        const uid = std.fmt.bufPrint(&uid_buf, "{d}", .{linux.getuid()}) catch unreachable;
        var hello: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&hello);
        w.writeAll("\x00AUTH EXTERNAL ") catch unreachable;
        for (uid) |c| w.print("{x:0>2}", .{c}) catch unreachable;
        w.writeAll("\r\n") catch unreachable;
        sys.writeAll(fd, w.buffered()) catch return error.NoBus;
        var answer: [256]u8 = undefined;
        var got: usize = 0;
        while (std.mem.find(u8, answer[0..got], "\r\n") == null) {
            if (got == answer.len) return error.Refused;
            const n = sys.read(fd, answer[got..]) catch return error.Timeout;
            if (n == 0) return error.Closed;
            got += n;
        }
        if (!std.mem.startsWith(u8, answer[0..got], "OK ")) return error.Refused;
        sys.writeAll(fd, "BEGIN\r\n") catch return error.NoBus;
        try sys.setNonblocking(fd, true);
        self.fd = fd;
    }

    pub fn close(self: *Conn) void {
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
        if (self.out.len > 0) std.heap.c_allocator.free(self.out);
        if (self.scratch.len > 0) std.heap.c_allocator.free(self.scratch);
        self.out = &.{};
        self.scratch = &.{};
    }

    pub fn nextSerial(self: *Conn) u32 {
        self.serial +%= 1;
        if (self.serial == 0) self.serial = 1;
        return self.serial;
    }

    /// A writer for a new message, on the shared scratch buffer.
    pub fn writer(self: *Conn) wire.Writer {
        return .{ .buf = self.scratch };
    }

    /// Queues a finished message. False if it didn't fit or the writer overflowed.
    pub fn send(self: *Conn, w: *wire.Writer) bool {
        if (w.overflow) return false;
        wire.finish(w);
        const bytes = w.buf[0..w.len];
        if (bytes.len > self.out.len - self.out_len) return false;
        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        self.out_len += bytes.len;
        self.flush() catch {};
        return true;
    }

    pub fn wantsWrite(self: *const Conn) bool {
        return self.out_len > 0;
    }

    /// Writes what the socket takes now.
    pub fn flush(self: *Conn) Error!void {
        while (self.out_len > 0) {
            const sent = sys.check(linux.sendto(self.fd, self.out.ptr, self.out_len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0)) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return,
                else => return error.Closed,
            };
            std.mem.copyForwards(u8, self.out[0 .. self.out_len - sent], self.out[sent..self.out_len]);
            self.out_len -= sent;
        }
    }

    /// Reads what has arrived, without waiting. False if nothing was there.
    pub fn fill(self: *Conn) Error!bool {
        if (self.in_start > 0) {
            std.mem.copyForwards(u8, self.in[0 .. self.in_end - self.in_start], self.in[self.in_start..self.in_end]);
            self.in_end -= self.in_start;
            self.in_start = 0;
        }
        const got = while (true) {
            break sys.read(self.fd, self.in[self.in_end..]) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => return false,
                else => return error.Closed,
            };
        };
        if (got == 0) return error.Closed;
        self.in_end += got;
        return true;
    }

    /// The next whole message. It points into the buffer and holds until the next `fill`.
    /// Messages too big for lull are dropped, and ones that make no sense end the connection.
    pub fn next(self: *Conn) Error!?wire.Message {
        while (true) {
            if (self.discard > 0) {
                const drop = @min(self.discard, self.in_end - self.in_start);
                self.in_start += drop;
                self.discard -= drop;
                if (self.discard > 0) return null;
            }
            const waiting = self.in[self.in_start..self.in_end];
            if (waiting.len < 16) return null;
            const len = try wire.messageLength(waiting[0..16]);
            if (len > wire.most_message) {
                self.discard = len;
                continue;
            }
            if (waiting.len < len) {
                // Make room for the rest: the message must sit in one piece.
                if (self.in_start > 0 and self.in_start + len > self.in.len) {
                    std.mem.copyForwards(u8, self.in[0..waiting.len], waiting);
                    self.in_end = waiting.len;
                    self.in_start = 0;
                }
                return null;
            }
            self.in_start += len;
            // Copied to an aligned spot isn't needed: the reader works on bytes.
            return wire.parse(waiting[0..len]) catch {
                continue;
            };
        }
    }

    // ---- common messages ----

    /// Calls a method. Returns the serial, to match the reply, or null if it couldn't be queued.
    pub fn call(self: *Conn, destination: []const u8, path: []const u8, interface: []const u8, member: []const u8, comptime signature: []const u8, args: anytype) ?u32 {
        var w = self.writer();
        const serial = self.nextSerial();
        wire.begin(&w, .call, 0, serial, .{ .destination = destination, .path = path, .interface = interface, .member = member, .signature = signature });
        inline for (args, 0..) |arg, i| {
            const at = comptime position(signature, i);
            w.value(signature[at..][0..comptime wire.singleLength(signature[at..])], arg);
        }
        return if (self.send(&w)) serial else null;
    }

    /// Starts a reply to `m`. Write the body, then `send`.
    pub fn reply(self: *Conn, m: *const wire.Message, signature: []const u8) wire.Writer {
        var w = self.writer();
        wire.begin(&w, .reply, wire.no_reply, self.nextSerial(), .{ .reply_serial = m.serial, .destination = if (m.sender.len > 0) m.sender else null, .signature = signature });
        return w;
    }

    /// Replies with nothing, if a reply is wanted.
    pub fn replyEmpty(self: *Conn, m: *const wire.Message) void {
        if (!m.wantsReply()) return;
        self.replyEmptyTo(m.sender, m.serial);
    }

    /// Replies with nothing to call `serial` from `sender`, answered later than it came.
    pub fn replyEmptyTo(self: *Conn, sender: []const u8, serial: u32) void {
        var w = self.writer();
        wire.begin(&w, .reply, wire.no_reply, self.nextSerial(), .{ .reply_serial = serial, .destination = if (sender.len > 0) sender else null, .signature = "" });
        _ = self.send(&w);
    }

    /// Replies with an error, if a reply is wanted.
    pub fn fail(self: *Conn, m: *const wire.Message, name: []const u8, text: []const u8) void {
        if (!m.wantsReply()) return;
        self.failTo(m.sender, m.serial, name, text);
    }

    /// Replies with an error to call `serial` from `sender`.
    pub fn failTo(self: *Conn, sender: []const u8, serial: u32, name: []const u8, text: []const u8) void {
        var w = self.writer();
        wire.begin(&w, .failure, wire.no_reply, self.nextSerial(), .{ .reply_serial = serial, .destination = if (sender.len > 0) sender else null, .error_name = name, .signature = "s" });
        w.string(text);
        _ = self.send(&w);
    }

    /// Starts a signal. Write the body, then `send`.
    pub fn signal(self: *Conn, path: []const u8, interface: []const u8, member: []const u8, signature: []const u8) wire.Writer {
        var w = self.writer();
        wire.begin(&w, .signal, wire.no_reply, self.nextSerial(), .{ .path = path, .interface = interface, .member = member, .signature = signature });
        return w;
    }
};

/// Where the `i`th simple argument's letter is in a signature of simple types and "as".
fn position(comptime signature: []const u8, comptime i: usize) usize {
    comptime var at: usize = 0;
    comptime var n: usize = 0;
    inline while (n < i) : (n += 1) at += wire.singleLength(signature[at..]);
    return at;
}

/// The session bus's socket address: DBUS_SESSION_BUS_ADDRESS, else $XDG_RUNTIME_DIR/bus.
fn address(out: *linux.sockaddr.un) Error!linux.socklen_t {
    out.* = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    const env = sys.getenv("DBUS_SESSION_BUS_ADDRESS");
    var path_buf: [108]u8 = undefined;
    var abstract = false;
    var path: []const u8 = undefined;
    if (env) |text| {
        // The first unix: entry with a path or an abstract name.
        var found = false;
        var entries = std.mem.splitScalar(u8, text, ';');
        outer: while (entries.next()) |entry| {
            if (!std.mem.startsWith(u8, entry, "unix:")) continue;
            var keys = std.mem.splitScalar(u8, entry["unix:".len..], ',');
            while (keys.next()) |pair| {
                const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
                const key = pair[0..eq];
                if (std.mem.eql(u8, key, "path") or std.mem.eql(u8, key, "abstract")) {
                    abstract = std.mem.eql(u8, key, "abstract");
                    path = try unescape(pair[eq + 1 ..], &path_buf);
                    found = true;
                    break :outer;
                }
            }
        }
        if (!found) return error.NoBus;
    } else {
        const runtime = sys.getenv("XDG_RUNTIME_DIR") orelse return error.NoBus;
        path = std.fmt.bufPrint(&path_buf, "{s}/bus", .{runtime}) catch return error.NameTooLong;
    }
    const offset: usize = if (abstract) 1 else 0;
    if (path.len + offset >= out.path.len) return error.NameTooLong;
    @memcpy(out.path[offset..][0..path.len], path);
    return @intCast(@offsetOf(linux.sockaddr.un, "path") + offset + path.len + @intFromBool(!abstract));
}

/// Undoes the address format's %XX escapes.
fn unescape(text: []const u8, buf: []u8) Error![]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (len += 1) {
        if (len == buf.len) return error.NameTooLong;
        if (text[i] == '%') {
            if (i + 2 >= text.len) return error.NoBus;
            buf[len] = std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16) catch return error.NoBus;
            i += 3;
        } else {
            buf[len] = text[i];
            i += 1;
        }
    }
    return buf[0..len];
}

test "bus addresses" {
    var buf: [108]u8 = undefined;
    try std.testing.expectEqualStrings("/run/user/1000/bus", try unescape("/run/user/1000/bus", &buf));
    try std.testing.expectEqualStrings("/a b", try unescape("/a%20b", &buf));
}

test "fuzz: no byte stream can confuse the framing" {
    const fuzz = @import("../fuzz.zig");
    var rng = fuzz.Rng.init(0x66726d);
    var c: Conn = .{};
    var chunk: [9000]u8 align(8) = undefined;
    for (0..fuzz.rounds * 20) |_| {
        // A valid header with a lying length, a real small message, or noise, cut anywhere.
        var len: usize = 0;
        switch (rng.below(3)) {
            0 => {
                var w: wire.Writer = .{ .buf = &chunk };
                wire.begin(&w, .call, 0, 1, .{ .path = "/", .member = "M", .signature = "s" });
                w.string("hello");
                wire.finish(&w);
                len = w.len;
            },
            1 => {
                @memcpy(chunk[0..16], &[16]u8{ 'l', 1, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 });
                std.mem.writeInt(u32, chunk[4..8], rng.edgy(u32), .little);
                std.mem.writeInt(u32, chunk[12..16], rng.edgy(u32) & 0xffff, .little);
                len = 16 + rng.below(200);
                rng.random().bytes(chunk[16..len]);
            },
            else => {
                len = rng.below(chunk.len);
                rng.random().bytes(chunk[0..len]);
            },
        }
        const bytes = rng.damage(&chunk, len);
        // What `fill` would have read.
        if (c.in_start > 0) {
            std.mem.copyForwards(u8, c.in[0 .. c.in_end - c.in_start], c.in[c.in_start..c.in_end]);
            c.in_end -= c.in_start;
            c.in_start = 0;
        }
        const room = c.in.len - c.in_end;
        const take = @min(room, bytes.len);
        @memcpy(c.in[c.in_end..][0..take], bytes[0..take]);
        c.in_end += take;
        var seen: usize = 0;
        while (seen < 64) : (seen += 1) {
            const m = c.next() catch {
                // Nonsense ends the connection: start again as a reconnect would.
                c = .{};
                break;
            } orelse break;
            var r = m.body();
            _ = r.string() catch {};
        }
        try std.testing.expect(c.in_start <= c.in_end and c.in_end <= c.in.len);
    }
}
