//! Build-time tool: reads Wayland protocol XML files and writes one Zig file of typed bindings.
//!
//!     scanner OUT.zig A.xml B.xml ...
//!
//! What comes out, per interface `x`:
//! - `x.name`, `x.version`
//! - `x.Event`: a tagged union, one variant per event, in opcode order
//! - one function per request: `x.attach(conn, self, buffer, 1, 2)`. A request that creates an
//!   object returns its new id. `conn` is `anytype`, so this file needs nothing from the client.
//! - each enum as a namespace of `u32` constants: `x.anchor.top`
//!
//! It reads only the subset of XML that protocol files use: tags, attributes in double quotes,
//! comments. Descriptions are skipped.

const std = @import("std");

const Arg = struct {
    name: []const u8,
    kind: []const u8,
    interface: ?[]const u8,
    nullable: bool,
};

const Message = struct {
    name: []const u8,
    destructor: bool,
    args: std.ArrayList(Arg) = .empty,
};

const Entry = struct { name: []const u8, value: []const u8 };

const Enum = struct {
    name: []const u8,
    entries: std.ArrayList(Entry) = .empty,
};

const Interface = struct {
    name: []const u8,
    version: []const u8,
    requests: std.ArrayList(Message) = .empty,
    events: std.ArrayList(Message) = .empty,
    enums: std.ArrayList(Enum) = .empty,
};

const Tag = struct {
    name: []const u8,
    attributes: []const u8,
    closing: bool,
    empty: bool,

    fn attribute(tag: Tag, wanted: []const u8) ?[]const u8 {
        var rest = tag.attributes;
        while (std.mem.findScalar(u8, rest, '=')) |equals| {
            const key = std.mem.trim(u8, rest[0..equals], " \t\r\n");
            const open = std.mem.findScalarPos(u8, rest, equals, '"') orelse return null;
            const close = std.mem.findScalarPos(u8, rest, open + 1, '"') orelse return null;
            if (std.mem.eql(u8, key, wanted)) return rest[open + 1 .. close];
            rest = rest[close + 1 ..];
        }
        return null;
    }
};

/// Walks the tags of an XML text, skipping comments, declarations and text.
const Tags = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Tags) error{BadXml}!?Tag {
        while (true) {
            const open = std.mem.findScalarPos(u8, self.text, self.at, '<') orelse return null;
            if (std.mem.startsWith(u8, self.text[open..], "<!--")) {
                const end = std.mem.findPos(u8, self.text, open, "-->") orelse return error.BadXml;
                self.at = end + 3;
                continue;
            }
            const close = std.mem.findScalarPos(u8, self.text, open, '>') orelse return error.BadXml;
            self.at = close + 1;
            var inside = self.text[open + 1 .. close];
            if (inside.len == 0 or inside[0] == '?' or inside[0] == '!') continue;
            const closing = inside[0] == '/';
            if (closing) inside = inside[1..];
            const empty = inside.len > 0 and inside[inside.len - 1] == '/';
            if (empty) inside = inside[0 .. inside.len - 1];
            const space = std.mem.findAny(u8, inside, " \t\r\n") orelse inside.len;
            return .{ .name = inside[0..space], .attributes = inside[space..], .closing = closing, .empty = empty };
        }
    }
};

fn need(tag: Tag, key: []const u8) error{BadXml}![]const u8 {
    return tag.attribute(key) orelse {
        std.debug.print("scanner: <{s}> has no {s}\n", .{ tag.name, key });
        return error.BadXml;
    };
}

fn parse(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(Interface)) !void {
    var tags: Tags = .{ .text = text };
    var interface: ?*Interface = null;
    var message: ?*Message = null;
    var enumeration: ?*Enum = null;
    while (try tags.next()) |tag| {
        const is = struct {
            fn is(t: Tag, name: []const u8) bool {
                return std.mem.eql(u8, t.name, name);
            }
        }.is;
        if (tag.closing) {
            if (is(tag, "interface")) interface = null;
            if (is(tag, "request") or is(tag, "event")) message = null;
            if (is(tag, "enum")) enumeration = null;
            continue;
        }
        if (is(tag, "interface")) {
            try out.append(gpa, .{ .name = try need(tag, "name"), .version = try need(tag, "version") });
            interface = &out.items[out.items.len - 1];
        } else if (is(tag, "request") or is(tag, "event")) {
            const owner = interface orelse return error.BadXml;
            const list = if (is(tag, "request")) &owner.requests else &owner.events;
            const kind = tag.attribute("type") orelse "";
            try list.append(gpa, .{ .name = try need(tag, "name"), .destructor = std.mem.eql(u8, kind, "destructor") });
            message = if (tag.empty) null else &list.items[list.items.len - 1];
        } else if (is(tag, "arg")) {
            const owner = message orelse return error.BadXml;
            const nullable = tag.attribute("allow-null") orelse "false";
            try owner.args.append(gpa, .{
                .name = try need(tag, "name"),
                .kind = try need(tag, "type"),
                .interface = tag.attribute("interface"),
                .nullable = std.mem.eql(u8, nullable, "true"),
            });
        } else if (is(tag, "enum")) {
            const owner = interface orelse return error.BadXml;
            try owner.enums.append(gpa, .{ .name = try need(tag, "name") });
            enumeration = &owner.enums.items[owner.enums.items.len - 1];
        } else if (is(tag, "entry")) {
            const owner = enumeration orelse return error.BadXml;
            try owner.entries.append(gpa, .{ .name = try need(tag, "name"), .value = try need(tag, "value") });
        }
    }
}

fn argType(arg: Arg, for_event: bool) []const u8 {
    const kind = arg.kind;
    if (std.mem.eql(u8, kind, "int")) return "i32";
    if (std.mem.eql(u8, kind, "uint") or std.mem.eql(u8, kind, "object") or std.mem.eql(u8, kind, "new_id")) return "u32";
    if (std.mem.eql(u8, kind, "fixed")) return "Fixed";
    if (std.mem.eql(u8, kind, "fd")) return "Fd";
    if (std.mem.eql(u8, kind, "array")) return "Array";
    if (std.mem.eql(u8, kind, "string")) return if (arg.nullable and !for_event) "?[]const u8" else "[]const u8";
    return "unknown";
}

/// `keyboard_interactivity` as `KeyboardInteractivity`, so enums never clash with requests.
fn pascal(w: *std.Io.Writer, name: []const u8) !void {
    var upper = true;
    for (name) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try w.writeByte(if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
}

fn known(interfaces: []const Interface, name: []const u8) bool {
    for (interfaces) |one| if (std.mem.eql(u8, one.name, name)) return true;
    return false;
}

fn generate(w: *std.Io.Writer, interfaces: []const Interface) !void {
    try w.writeAll(
        \\//! Generated by tools/scanner.zig from protocols/*.xml. Don't edit.
        \\
        \\/// A Wayland fixed-point number: 24.8 bits.
        \\pub const Fixed = enum(i32) {
        \\    _,
        \\    pub fn toFloat(f: Fixed) f64 {
        \\        return @as(f64, @floatFromInt(@intFromEnum(f))) / 256.0;
        \\    }
        \\    pub fn fromInt(n: i32) Fixed {
        \\        return @enumFromInt(n * 256);
        \\    }
        \\};
        \\/// A file descriptor sent along with a message.
        \\pub const Fd = enum(i32) { _ };
        \\/// Raw bytes of an `array` argument.
        \\pub const Array = struct { bytes: []const u8 };
        \\
        \\
    );
    try w.writeAll("pub const Interface = enum(u8) {\n");
    for (interfaces) |one| try w.print("    {s},\n", .{one.name});
    // For objects of interfaces outside these files: their events are skipped.
    try w.writeAll("    unknown,\n};\n\n");

    for (interfaces) |one| {
        try w.print("pub const {s} = struct {{\n", .{one.name});
        try w.print("    pub const name = \"{s}\";\n    pub const version: u32 = {s};\n\n", .{ one.name, one.version });

        try w.writeAll("    pub const Event = union(enum) {\n");
        for (one.events.items) |event| {
            try w.print("        @\"{s}\": struct {{", .{event.name});
            for (event.args.items, 0..) |arg, i| {
                try w.print("{s} @\"{s}\": {s}", .{ if (i == 0) "" else ",", arg.name, argType(arg, true) });
            }
            try w.writeAll(" },\n");
        }
        if (one.events.items.len == 0) try w.writeAll("        none: struct {},\n");
        try w.writeAll("    };\n");

        for (one.requests.items, 0..) |request, opcode| {
            var creates: ?[]const u8 = null;
            var untyped_new = false;
            for (request.args.items) |arg| if (std.mem.eql(u8, arg.kind, "new_id")) {
                if (arg.interface) |name| creates = name else untyped_new = true;
            };
            try w.print("    pub fn @\"{s}\"(c: anytype, self: u32", .{request.name});
            if (untyped_new) try w.writeAll(", comptime I: type, bind_version: u32");
            for (request.args.items) |arg| {
                if (std.mem.eql(u8, arg.kind, "new_id")) continue;
                try w.print(", arg_{s}: {s}", .{ arg.name, argType(arg, false) });
            }
            const returns = creates != null or untyped_new;
            try w.print(") !{s} {{\n", .{if (returns) "u32" else "void"});
            if (creates) |name| {
                const tag = if (known(interfaces, name)) name else "unknown";
                try w.print("        const new = try c.create(.{s});\n", .{tag});
            }
            if (untyped_new) try w.writeAll("        const new = try c.create(@field(Interface, I.name));\n");
            try w.print("        try c.send(self, {d}, .{{", .{opcode});
            var first = true;
            for (request.args.items) |arg| {
                const sep = if (first) " " else ", ";
                first = false;
                if (std.mem.eql(u8, arg.kind, "new_id")) {
                    if (untyped_new) try w.print("{s}@as([]const u8, I.name), bind_version, new", .{sep}) else try w.print("{s}new", .{sep});
                } else try w.print("{s}arg_{s}", .{ sep, arg.name });
            }
            try w.writeAll(if (first) "});\n" else " });\n");
            if (request.destructor) try w.writeAll("        c.forget(self);\n");
            if (returns) try w.writeAll("        return new;\n");
            try w.writeAll("    }\n");
        }

        for (one.enums.items) |enumeration| {
            try w.writeAll("    pub const ");
            try pascal(w, enumeration.name);
            try w.writeAll(" = struct {\n");
            for (enumeration.entries.items) |entry| {
                try w.print("        pub const @\"{s}\": u32 = {s};\n", .{ entry.name, entry.value });
            }
            try w.writeAll("    };\n");
        }
        try w.writeAll("};\n\n");
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) return error.Usage;
    var interfaces: std.ArrayList(Interface) = .empty;
    for (args[2..]) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
        try parse(gpa, text, &interfaces);
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    try generate(&out.writer, interfaces.items);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[1], .data = out.written() });
}
