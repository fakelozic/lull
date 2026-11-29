//! D-Bus messages: writing and reading the wire format. Little-endian only, which is what every
//! bus on Linux uses. Alignment counts from the start of the message, and each message is built
//! in its own buffer, so offsets in the buffer are offsets in the message.

const std = @import("std");

pub const Kind = enum(u8) { call = 1, reply = 2, failure = 3, signal = 4, _ };

/// The flag that says no reply is wanted.
pub const no_reply: u8 = 1;
/// The bus's limit is 128 MB; ours is what any honest message to lull needs.
pub const most_message = 32 * 1024;

pub const Error = error{ BadMessage, TooBig };

// ---- writing ----

pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    /// Something didn't fit. The message must not be sent.
    overflow: bool = false,

    pub fn pad(w: *Writer, alignment: usize) void {
        const next = std.mem.alignForward(usize, w.len, alignment);
        if (next > w.buf.len) {
            w.overflow = true;
            return;
        }
        @memset(w.buf[w.len..next], 0);
        w.len = next;
    }

    fn put(w: *Writer, bytes: []const u8) void {
        if (w.len + bytes.len > w.buf.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.len..][0..bytes.len], bytes);
        w.len += bytes.len;
    }

    fn int(w: *Writer, comptime T: type, v: T) void {
        w.pad(@sizeOf(T));
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, v, .little);
        w.put(&bytes);
    }

    pub fn byte(w: *Writer, v: u8) void {
        w.put(&.{v});
    }
    pub fn boolean(w: *Writer, v: bool) void {
        w.int(u32, @intFromBool(v));
    }
    pub fn int32(w: *Writer, v: i32) void {
        w.int(i32, v);
    }
    pub fn uint32(w: *Writer, v: u32) void {
        w.int(u32, v);
    }
    pub fn int64(w: *Writer, v: i64) void {
        w.int(i64, v);
    }
    pub fn uint64(w: *Writer, v: u64) void {
        w.int(u64, v);
    }
    pub fn double(w: *Writer, v: f64) void {
        w.int(u64, @bitCast(v));
    }
    pub fn string(w: *Writer, s: []const u8) void {
        w.uint32(@intCast(s.len));
        w.put(s);
        w.byte(0);
    }
    pub const path = string;
    pub fn signature(w: *Writer, s: []const u8) void {
        w.byte(@intCast(s.len));
        w.put(s);
        w.byte(0);
    }

    pub const Array = struct { length_at: usize, start: usize };

    /// Starts an array whose elements align to `alignment`.
    pub fn beginArray(w: *Writer, alignment: usize) Array {
        w.uint32(0);
        const length_at = w.len - 4;
        w.pad(alignment);
        return .{ .length_at = length_at, .start = w.len };
    }

    pub fn endArray(w: *Writer, a: Array) void {
        if (w.overflow) return;
        std.mem.writeInt(u32, w.buf[a.length_at..][0..4], @intCast(w.len - a.start), .little);
    }

    /// Structs and dict entries start on 8.
    pub fn beginStruct(w: *Writer) void {
        w.pad(8);
    }

    /// A variant: its type, then the caller writes the value.
    pub fn variant(w: *Writer, sig: []const u8) void {
        w.signature(sig);
    }

    /// One `{sv}` entry with a simple value.
    pub fn entry(w: *Writer, key: []const u8, comptime sig: []const u8, v: anytype) void {
        w.beginStruct();
        w.string(key);
        w.variant(sig);
        w.value(sig, v);
    }

    /// A simple value by its one-letter type.
    pub fn value(w: *Writer, comptime sig: []const u8, v: anytype) void {
        switch (sig[0]) {
            'b' => w.boolean(v),
            'i' => w.int32(v),
            'u' => w.uint32(v),
            'x' => w.int64(v),
            't' => w.uint64(v),
            'd' => w.double(v),
            's', 'o' => w.string(v),
            'g' => w.signature(v),
            'a' => {
                comptime std.debug.assert(std.mem.eql(u8, sig, "as"));
                const a = w.beginArray(4);
                for (v) |s| w.string(s);
                w.endArray(a);
            },
            else => @compileError("not a simple type: " ++ sig),
        }
    }
};

/// The header fields a message may carry.
pub const Fields = struct {
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    destination: ?[]const u8 = null,
    signature: ?[]const u8 = null,
};

/// Writes a header. The body follows, then `finish`.
pub fn begin(w: *Writer, kind: Kind, flags: u8, serial: u32, fields: Fields) void {
    w.byte('l');
    w.byte(@backingInt(kind));
    w.byte(flags);
    w.byte(1);
    w.uint32(0); // body length, filled in by finish
    w.uint32(serial);
    const a = w.beginArray(8);
    const strings = [_]struct { code: u8, sig: []const u8, text: ?[]const u8 }{
        .{ .code = 1, .sig = "o", .text = fields.path },
        .{ .code = 2, .sig = "s", .text = fields.interface },
        .{ .code = 3, .sig = "s", .text = fields.member },
        .{ .code = 4, .sig = "s", .text = fields.error_name },
        .{ .code = 6, .sig = "s", .text = fields.destination },
    };
    for (strings) |f| if (f.text) |text| {
        w.beginStruct();
        w.byte(f.code);
        w.variant(f.sig);
        w.string(text);
    };
    if (fields.reply_serial) |s| {
        w.beginStruct();
        w.byte(5);
        w.variant("u");
        w.uint32(s);
    }
    if (fields.signature) |sig| if (sig.len > 0) {
        w.beginStruct();
        w.byte(8);
        w.variant("g");
        w.signature(sig);
    };
    w.endArray(a);
    w.pad(8);
}

/// Fills in the body length. The message is `w.buf[0..w.len]`.
pub fn finish(w: *Writer) void {
    if (w.overflow or w.len < 16) return;
    const fields_len = std.mem.readInt(u32, w.buf[12..16], .little);
    const body_start = std.mem.alignForward(usize, 16 + fields_len, 8);
    std.mem.writeInt(u32, w.buf[4..8], @intCast(w.len - body_start), .little);
}

// ---- reading ----

/// How long the message starting with these 16 bytes is, all of it.
pub fn messageLength(head: *const [16]u8) Error!usize {
    if (head[0] != 'l' or head[3] != 1) return error.BadMessage;
    const body: usize = std.mem.readInt(u32, head[4..8], .little);
    const fields: usize = std.mem.readInt(u32, head[12..16], .little);
    if (body > 128 * 1024 * 1024 or fields > 64 * 1024 * 1024) return error.BadMessage;
    return std.mem.alignForward(usize, 16 + fields, 8) + body;
}

pub const Message = struct {
    kind: Kind,
    flags: u8,
    serial: u32,
    path: []const u8 = "",
    interface: []const u8 = "",
    member: []const u8 = "",
    error_name: []const u8 = "",
    reply_serial: u32 = 0,
    destination: []const u8 = "",
    sender: []const u8 = "",
    signature: []const u8 = "",
    data: []const u8,
    body_start: usize,

    /// A reader on the body.
    pub fn body(m: *const Message) Reader {
        return .{ .data = m.data, .pos = m.body_start };
    }

    pub fn wantsReply(m: *const Message) bool {
        return m.kind == .call and m.flags & no_reply == 0;
    }

    pub fn is(m: *const Message, interface: []const u8, member: []const u8) bool {
        return std.mem.eql(u8, m.interface, interface) and std.mem.eql(u8, m.member, member);
    }
};

/// Reads one whole message. Strings point into `data`.
pub fn parse(data: []const u8) Error!Message {
    if (data.len < 16) return error.BadMessage;
    if (try messageLength(data[0..16]) != data.len) return error.BadMessage;
    var m: Message = .{
        .kind = @fromBackingInt(@intCast(data[1])),
        .flags = data[2],
        .serial = std.mem.readInt(u32, data[8..12], .little),
        .data = data,
        .body_start = 0,
    };
    var r: Reader = .{ .data = data, .pos = 12 };
    const end = try r.arrayEnd(8);
    while (r.pos < end) {
        try r.alignTo(8);
        const code = try r.byte();
        const sig = try r.signature();
        switch (code) {
            1, 2, 3, 4, 6, 7 => {
                if (!std.mem.eql(u8, sig, "s") and !std.mem.eql(u8, sig, "o")) return error.BadMessage;
                const text = try r.string();
                switch (code) {
                    1 => m.path = text,
                    2 => m.interface = text,
                    3 => m.member = text,
                    4 => m.error_name = text,
                    6 => m.destination = text,
                    else => m.sender = text,
                }
            },
            5 => {
                if (!std.mem.eql(u8, sig, "u")) return error.BadMessage;
                m.reply_serial = try r.uint32();
            },
            8 => {
                if (!std.mem.eql(u8, sig, "g")) return error.BadMessage;
                m.signature = try r.signature();
            },
            else => try r.skip(sig),
        }
    }
    if (r.pos != end) return error.BadMessage;
    try r.alignTo(8);
    m.body_start = r.pos;
    return m;
}

pub const Reader = struct {
    data: []const u8,
    pos: usize,

    pub fn alignTo(r: *Reader, alignment: usize) Error!void {
        const next = std.mem.alignForward(usize, r.pos, alignment);
        if (next > r.data.len) return error.BadMessage;
        r.pos = next;
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.data.len - r.pos) return error.BadMessage;
        const out = r.data[r.pos..][0..n];
        r.pos += n;
        return out;
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        try r.alignTo(@sizeOf(T));
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    pub fn byte(r: *Reader) Error!u8 {
        return (try r.take(1))[0];
    }
    pub fn boolean(r: *Reader) Error!bool {
        return switch (try r.int(u32)) {
            0 => false,
            1 => true,
            else => error.BadMessage,
        };
    }
    pub fn int32(r: *Reader) Error!i32 {
        return r.int(i32);
    }
    pub fn uint32(r: *Reader) Error!u32 {
        return r.int(u32);
    }
    pub fn int64(r: *Reader) Error!i64 {
        return r.int(i64);
    }
    pub fn uint64(r: *Reader) Error!u64 {
        return r.int(u64);
    }
    pub fn double(r: *Reader) Error!f64 {
        return @bitCast(try r.int(u64));
    }
    pub fn string(r: *Reader) Error![]const u8 {
        const len = try r.uint32();
        const text = try r.take(len);
        if ((try r.byte()) != 0) return error.BadMessage;
        if (std.mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.BadMessage;
        return text;
    }
    pub fn signature(r: *Reader) Error![]const u8 {
        const len = try r.byte();
        const text = try r.take(len);
        if ((try r.byte()) != 0) return error.BadMessage;
        return text;
    }

    /// Reads an array's length and moves to its first element. Returns where it ends.
    pub fn arrayEnd(r: *Reader, alignment: usize) Error!usize {
        const len = try r.uint32();
        if (len > 64 * 1024 * 1024) return error.BadMessage;
        try r.alignTo(alignment);
        if (len > r.data.len - r.pos) return error.BadMessage;
        return r.pos + len;
    }

    /// Reads a variant's type; the value follows.
    pub fn variant(r: *Reader) Error![]const u8 {
        const sig = try r.signature();
        if (sig.len == 0 or singleLength(sig) != sig.len) return error.BadMessage;
        return sig;
    }

    /// Skips one complete value of type `sig`, which must be exactly one type.
    pub fn skip(r: *Reader, sig: []const u8) Error!void {
        try r.skipDepth(sig, 0);
    }

    fn skipDepth(r: *Reader, sig: []const u8, depth: u8) Error!void {
        if (depth > 32 or sig.len == 0) return error.BadMessage;
        switch (sig[0]) {
            'y' => _ = try r.byte(),
            'b' => _ = try r.boolean(),
            'n', 'q' => _ = try r.int(u16),
            'i', 'u', 'h' => _ = try r.uint32(),
            'x', 't', 'd' => _ = try r.uint64(),
            's', 'o' => _ = try r.string(),
            'g' => _ = try r.signature(),
            'v' => {
                const inner = try r.variant();
                try r.skipDepth(inner, depth + 1);
            },
            'a' => {
                const element = sig[1..][0..singleLength(sig[1..])];
                const end = try r.arrayEnd(alignOf(element));
                while (r.pos < end) try r.skipDepth(element, depth + 1);
                if (r.pos != end) return error.BadMessage;
            },
            '(', '{' => {
                try r.alignTo(8);
                var rest = sig[1 .. singleLength(sig) - 1];
                while (rest.len > 0) {
                    const one = singleLength(rest);
                    if (one == 0) return error.BadMessage;
                    try r.skipDepth(rest[0..one], depth + 1);
                    rest = rest[one..];
                }
            },
            else => return error.BadMessage,
        }
    }
};

/// How many characters of `sig` make its first complete type. 0 if it is malformed.
pub fn singleLength(sig: []const u8) usize {
    if (sig.len == 0) return 0;
    switch (sig[0]) {
        'a' => {
            const inner = singleLength(sig[1..]);
            return if (inner == 0) 0 else 1 + inner;
        },
        '(', '{' => {
            const close: u8 = if (sig[0] == '(') ')' else '}';
            var at: usize = 1;
            while (at < sig.len and sig[at] != close) {
                const one = singleLength(sig[at..]);
                if (one == 0) return 0;
                at += one;
            }
            return if (at < sig.len) at + 1 else 0;
        },
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'v', 'h' => return 1,
        else => return 0,
    }
}

pub fn alignOf(sig: []const u8) usize {
    return switch (sig[0]) {
        'y', 'g', 'v' => 1,
        'n', 'q' => 2,
        'b', 'i', 'u', 's', 'o', 'a', 'h' => 4,
        else => 8,
    };
}

const testing = std.testing;

test "a call round-trips, with its header fields" {
    var buf: [512]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    begin(&w, .call, 0, 7, .{ .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "RequestName", .destination = "org.freedesktop.DBus", .signature = "su" });
    w.string("org.mpris.MediaPlayer2.lull");
    w.uint32(4);
    finish(&w);
    try testing.expect(!w.overflow);
    try testing.expectEqual(w.len, try messageLength(buf[0..16]));
    const m = try parse(buf[0..w.len]);
    try testing.expectEqual(Kind.call, m.kind);
    try testing.expectEqual(@as(u32, 7), m.serial);
    try testing.expectEqualStrings("RequestName", m.member);
    try testing.expectEqualStrings("su", m.signature);
    var r = m.body();
    try testing.expectEqualStrings("org.mpris.MediaPlayer2.lull", try r.string());
    try testing.expectEqual(@as(u32, 4), try r.uint32());
}

test "nested values are skipped by their signature" {
    var buf: [256]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    const a = w.beginArray(8);
    w.entry("mpris:length", "x", @as(i64, 5));
    w.entry("xesam:artist", "as", &[_][]const u8{"with thunder"});
    w.endArray(a);
    w.int32(42);
    var r: Reader = .{ .data = buf[0..w.len], .pos = 0 };
    try r.skip("a{sv}");
    try testing.expectEqual(@as(i32, 42), try r.int32());
    try testing.expectEqual(@as(usize, 5), singleLength("a{sv}i"));
    try testing.expectEqual(@as(usize, 0), singleLength("a{sv"));
}

test "malformed messages are refused" {
    var buf: [64]u8 = @splat(0);
    buf[0] = 'B';
    try testing.expectError(error.BadMessage, parse(&buf));
    var r: Reader = .{ .data = &[_]u8{ 0xff, 0xff, 0xff, 0x0f }, .pos = 0 };
    try testing.expectError(error.BadMessage, r.string());
}
