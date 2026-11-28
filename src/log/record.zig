//! One log line and the rules about dates and privacy. Pure.

const std = @import("std");

/// Days of log files kept, today included.
pub const keep_days: i64 = 7;
/// Most of one message that is written.
const message_limit = 8_192;

pub const Level = enum {
    info,
    warn,
    @"error",
};

/// Who is writing.
pub const Writer = struct {
    /// `sound` or `window`.
    process: []const u8,
    /// Shared by both processes of one launch.
    run: []const u8,
    pid: i32,
    /// The home folder, written as `~` so logs can be shared without the user's name.
    home: []const u8,

    /// One JSON line, newline included, into `out`. `millis` is milliseconds since 1970, UTC.
    pub fn line(self: Writer, out: *std.Io.Writer, millis: u64, level: Level, event: []const u8, detail: []const u8) std.Io.Writer.Error!void {
        var stamp: [32]u8 = undefined;
        try out.print("{{\"time\":\"{s}\",\"level\":\"{s}\",\"event\":", .{ timestamp(&stamp, millis), @tagName(level) });
        try quote(out, event);
        try out.print(",\"process\":\"{s}\",\"run\":", .{self.process});
        try quote(out, self.run);
        try out.print(",\"pid\":{d},\"detail\":", .{self.pid});
        try self.quoteDetail(out, detail);
        try out.writeAll("}\n");
    }

    /// The detail, with the home folder as `~`, cut at the limit on a character boundary.
    fn quoteDetail(self: Writer, out: *std.Io.Writer, detail: []const u8) std.Io.Writer.Error!void {
        // A few bytes past the limit are kept, to see where the character there starts.
        var replaced: [message_limit + 8]u8 = undefined;
        var len: usize = 0;
        var i: usize = 0;
        var more = false;
        while (i < detail.len) {
            const is_home = self.home.len > 1 and std.mem.startsWith(u8, detail[i..], self.home);
            const piece = if (is_home) "~" else detail[i .. i + 1];
            if (len + piece.len > message_limit + 4) {
                more = true;
                break;
            }
            @memcpy(replaced[len..][0..piece.len], piece);
            len += piece.len;
            i += if (is_home) self.home.len else 1;
        }
        if (more or len > message_limit) {
            var cut: usize = message_limit;
            while (cut > 0 and (replaced[cut] & 0xc0) == 0x80) cut -= 1;
            @memcpy(replaced[cut..][0..6], " [cut]");
            len = cut + 6;
        }
        try quote(out, replaced[0..len]);
    }
};

/// The longest a line can get: every byte of a message escaped as `\u00XX`, plus the fields.
pub const line_limit = (message_limit + 8) * 6 + 1024;

/// A JSON string. A file name can hold any bytes, so invalid UTF-8 becomes U+FFFD, which
/// keeps every line readable by a strict JSON reader.
fn quote(out: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try out.writeByte('"');
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (len == 0 or i + len > text.len or !std.unicode.utf8ValidateSlice(text[i..][0..len])) {
                try out.writeAll("\u{fffd}");
                i += 1;
            } else {
                try out.writeAll(text[i..][0..len]);
                i += len;
            }
            continue;
        }
        switch (c) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            0...9, 11...0x1f, 0x7f => try out.print("\\u00{x:0>2}", .{c}),
            else => try out.writeByte(c),
        }
        i += 1;
    }
    try out.writeByte('"');
}

test "any bytes give valid JSON" {
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try quote(&out, "a\xffb\xe2\x82c\xc3\xa9\x01\"");
    const text = out.buffered();
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expectEqualStrings("\"a\u{fffd}b\u{fffd}\u{fffd}c\u{e9}\\u0001\\\"\"", text);
}

/// `2026-01-02T03:04:05.123Z`.
pub fn timestamp(buf: *[32]u8, millis: u64) []const u8 {
    const seconds = millis / 1000;
    const d = date(@intCast(seconds / 86_400));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u64, @intCast(d.year)), @as(u64, @intCast(d.month)), @as(u64, @intCast(d.day)),
        seconds / 3600 % 24,        seconds / 60 % 60,           seconds % 60,
        millis % 1000,
    }) catch unreachable;
}

/// The file for a day, counted from 1970-01-01.
pub fn fileName(buf: *[32]u8, day: i64) []const u8 {
    const d = date(day);
    return std.fmt.bufPrint(buf, "lull-{d:0>4}-{d:0>2}-{d:0>2}.log", .{ @as(u64, @intCast(d.year)), @as(u64, @intCast(d.month)), @as(u64, @intCast(d.day)) }) catch unreachable;
}

/// True only for one of our own files that is older than the last `keep_days` days.
pub fn isExpired(name: []const u8, today: i64) bool {
    const day = dayOf(name) orelse return false;
    return day <= today - keep_days;
}

fn dayOf(name: []const u8) ?i64 {
    if (!std.mem.startsWith(u8, name, "lull-") or !std.mem.endsWith(u8, name, ".log")) return null;
    const text = name["lull-".len .. name.len - ".log".len];
    var parts = std.mem.splitScalar(u8, text, '-');
    const year = int(parts.next() orelse return null) orelse return null;
    const month = int(parts.next() orelse return null) orelse return null;
    const day = int(parts.next() orelse return null) orelse return null;
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or day < 1 or day > 31) return null;
    const days = daysSince1970(year, month, day);
    // Round trip, so impossible dates and odd spellings never count as ours.
    var buf: [32]u8 = undefined;
    return if (std.mem.eql(u8, fileName(&buf, days), name)) days else null;
}

fn int(text: []const u8) ?i64 {
    return std.fmt.parseInt(i64, text, 10) catch null;
}

const Date = struct { year: i64, month: i64, day: i64 };

/// Howard Hinnant's `civil_from_days`.
fn date(days: i64) Date {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const of_era = @mod(z, 146_097);
    const year_of_era = @divTrunc(of_era - @divTrunc(of_era, 1460) + @divTrunc(of_era, 36_524) - @divTrunc(of_era, 146_096), 365);
    const of_year = of_era - (365 * year_of_era + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100));
    const m = @divTrunc(5 * of_year + 2, 153);
    const month = if (m < 10) m + 3 else m - 9;
    return .{
        .year = year_of_era + era * 400 + @as(i64, @intFromBool(month <= 2)),
        .month = month,
        .day = of_year - @divTrunc(153 * m + 2, 5) + 1,
    };
}

/// Howard Hinnant's `days_from_civil`.
pub fn daysSince1970(year_in: i64, month: i64, day: i64) i64 {
    const year = year_in - @as(i64, @intFromBool(month <= 2));
    const era = @divFloor(year, 400);
    const year_of_era = @mod(year, 400);
    const shifted = if (month > 2) month - 3 else month + 9;
    const of_year = @divTrunc(153 * shifted + 2, 5) + day - 1;
    const of_era = year_of_era * 365 + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100) + of_year;
    return era * 146_097 + of_era - 719_468;
}

const testing = std.testing;

test "times are UTC ISO" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z", timestamp(&buf, 0));
    try testing.expectEqualStrings("2000-02-29T00:00:00.000Z", timestamp(&buf, 951_782_400_000));
    try testing.expectEqualStrings("2026-11-22T07:12:52.123Z", timestamp(&buf, 1_795_331_572_123));
}

test "every day for 80 years survives the round trip" {
    var buf: [32]u8 = undefined;
    var day: i64 = 0;
    while (day < 30_000) : (day += 1) try testing.expectEqual(@as(?i64, day), dayOf(fileName(&buf, day)));
}

test "keeps exactly seven days" {
    var buf: [32]u8 = undefined;
    const today = daysSince1970(2026, 11, 22);
    var kept: usize = 0;
    var back: i64 = 0;
    while (back < 30) : (back += 1) {
        if (!isExpired(fileName(&buf, today - back), today)) kept += 1;
    }
    try testing.expectEqual(@as(usize, 7), kept);
    try testing.expect(!isExpired("lull-2026-11-16.log", today) and isExpired("lull-2026-11-15.log", today));
    try testing.expect(!isExpired("lull-2027-01-01.log", today));
}

test "never claims files that are not ours" {
    const today = daysSince1970(2026, 11, 22);
    for ([_][]const u8{ "state", "notes.log", "lull-2020-02-30.log", "lull-2020-1-01.log", "lull-2020-01-01.log.bak", "../lull-2020-01-01.log" }) |name| {
        try testing.expect(!isExpired(name, today));
    }
}

test "lines are JSON and hide the home folder" {
    const writer: Writer = .{ .process = "sound", .run = "abc", .pid = 7, .home = "/home/someone" };
    var buf: [20_000]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try writer.line(&out, 0, .@"error", "app.failed", "/home/someone/\"a\"\\\n\x1b");
    try testing.expectEqualStrings(
        "{\"time\":\"1970-01-01T00:00:00.000Z\",\"level\":\"error\",\"event\":\"app.failed\"," ++
            "\"process\":\"sound\",\"run\":\"abc\",\"pid\":7,\"detail\":\"~/\\\"a\\\"\\\\\\n\\u001b\"}\n",
        out.buffered(),
    );
    var long: [18_000]u8 = undefined;
    for (0..9000) |i| @memcpy(long[i * 2 ..][0..2], "é");
    var out2: std.Io.Writer = .fixed(&buf);
    try writer.line(&out2, 0, .info, "x", &long);
    try testing.expect(out2.buffered().len < 9000);
}
