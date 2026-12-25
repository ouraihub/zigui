//! Ordinary dated logs: [YYYY-MM-DDTHH:MM:SS.mmmZ LVL] [TraceId:hex|]event|key=value
//! Field order follows the record. Keys and word values percent-escape delimiters and controls.
const std = @import("std");
const log = @import("log.zig");
const epoch = std.time.epoch;
const Writer = std.Io.Writer;
const date_len = "0000-00-00".len;
const stamp_len = "0000-00-00T00:00:00.000Z".len;
const header_len = "[0000-00-00T00:00:00.000Z INF] ".len;
const trace_prefix = "TraceId:";
const trace_len = 16;
const max_day = civilDay(9999, 12, 31);

pub fn write(r: *const log.Record, w: *Writer) (Writer.Error || error{InvalidLogDate})!void {
    const day = @divFloor(r.ts_ms, std.time.ms_per_day);
    const ms: u32 = @intCast(@mod(r.ts_ms, std.time.ms_per_day));
    try w.writeByte('[');
    try writeDay(day, w);
    try w.print("T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z {s}] ", .{
        ms / std.time.ms_per_hour, ms / std.time.ms_per_min % 60, ms / std.time.ms_per_s % 60,
        ms % std.time.ms_per_s,    levelLabel(r.level),
    });
    const trace = traceId(r);
    if (trace) |id| try w.print(trace_prefix ++ "{x:0>16}|", .{id});
    try w.writeAll(r.event);
    for (r.fields) |field| {
        if (isTrace(field)) continue;
        try w.writeByte('|');
        try writeToken(w, field.key);
        try w.writeByte('=');
        switch (field.value) {
            .int => |value| if (value < 0)
                try w.print("{d}", .{value})
            else
                try w.print("{d}", .{@as(u64, @intCast(value))}),
            .uint => |value| try w.print("{d}", .{value}),
            .float => |value| if (std.math.isFinite(value)) try w.print("{d}", .{value}) else try w.writeAll("null"),
            .boolean => |value| try w.writeAll(if (value) "true" else "false"),
            .word => |value| try writeToken(w, value),
            inline .trace, .span => |value| try w.print("{x:0>16}", .{@backingInt(value)}),
            .code => |value| try w.print("{f}", .{value}),
        }
    }
}

fn levelLabel(level: log.Level) []const u8 {
    return switch (level) {
        .debug => "DBG",
        .info => "INF",
        .warn => "WRN",
        .err => "ERR",
    };
}

fn isTrace(field: log.Field) bool {
    return field.value == .trace and std.mem.eql(u8, field.key, "trace");
}

pub fn traceId(r: *const log.Record) ?u64 {
    for (r.fields) |field| if (isTrace(field)) {
        return if (field.value.trace == .none) null else @backingInt(field.value.trace);
    };
    return null;
}

fn writeToken(w: *Writer, bytes: []const u8) Writer.Error!void {
    var start: usize = 0;
    for (bytes, 0..) |ch, i| {
        if (ch >= 0x21 and ch <= 0x7e and ch != '%' and ch != '|' and ch != '=') continue;
        try w.writeAll(bytes[start..i]);
        try w.print("%{X:0>2}", .{ch});
        start = i + 1;
    }
    try w.writeAll(bytes[start..]);
}

/// The event is already known for a live record; borrow its owned copy from the rendered line.
pub fn eventSlice(line: []const u8, event_len: usize, has_trace: bool) []const u8 {
    const start = header_len + if (has_trace) trace_prefix.len + trace_len + 1 else @as(usize, 0);
    return line[start..][0..event_len];
}

pub const Header = struct {
    ts_ms: i64,
    level: log.Level,
    event: []const u8,
    trace: ?u64,
    fields: []const u8,
};

pub fn parseHeader(line: []const u8) ?Header {
    if (line.len <= header_len or line[0] != '[' or
        line[stamp_len + 1] != ' ' or !std.mem.eql(u8, line[header_len - 2 .. header_len], "] ")) return null;
    const ts = parseStamp(line[1..][0..stamp_len]) orelse return null;
    const label = line[stamp_len + 2 ..][0..3];
    const level = inline for (std.enums.values(log.Level)) |value| {
        if (std.mem.eql(u8, label, levelLabel(value))) break value;
    } else return null;
    var rest = line[header_len..];
    const trace = if (std.mem.startsWith(u8, rest, trace_prefix)) blk: {
        const end = trace_prefix.len + trace_len;
        if (rest.len <= end or rest[end] != '|') return null;
        const id = parseTrace(rest[trace_prefix.len..end]) orelse return null;
        rest = rest[end + 1 ..];
        break :blk id;
    } else null;
    const end = std.mem.indexOfScalar(u8, rest, '|') orelse rest.len;
    const event = rest[0..end];
    if (std.mem.count(u8, event, ".") < 2) return null;
    for (event) |c| switch (c) {
        'a'...'z', '0'...'9', '_', '.' => {},
        else => return null,
    };
    return .{ .ts_ms = ts, .level = level, .event = event, .trace = trace, .fields = rest[@min(end + 1, rest.len)..] };
}

pub fn parseTrace(text: []const u8) ?u64 {
    if (text.len != trace_len) return null;
    for (text) |ch| if (!std.ascii.isHex(ch)) return null;
    const id = std.fmt.parseInt(u64, text, 16) catch return null;
    return if (id == 0) null else id;
}

fn parseStamp(stamp: *const [stamp_len]u8) ?i64 {
    if (stamp[10] != 'T' or stamp[13] != ':' or stamp[16] != ':' or stamp[19] != '.' or stamp[23] != 'Z') return null;
    const day = parseDay(stamp[0..date_len]) orelse return null;
    const hour = digits(u8, stamp[11..13]) orelse return null;
    const minute = digits(u8, stamp[14..16]) orelse return null;
    const second = digits(u8, stamp[17..19]) orelse return null;
    const millis = digits(u16, stamp[20..23]) orelse return null;
    if (hour >= 24 or minute >= 60 or second >= 60) return null;
    return day * std.time.ms_per_day + @as(i64, hour) * std.time.ms_per_hour +
        @as(i64, minute) * std.time.ms_per_min + @as(i64, second) * std.time.ms_per_s + millis;
}

pub fn writeDay(day: i64, w: *Writer) (Writer.Error || error{InvalidLogDate})!void {
    if (day < 0 or day > max_day) return error.InvalidLogDate;
    const date: epoch.EpochDay = .{ .day = @intCast(day) };
    const yd = date.calculateYearDay();
    const md = yd.calculateMonthDay();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, @backingInt(md.month), @as(u32, md.day_index) + 1 });
}

pub fn parseDay(text: []const u8) ?i64 {
    if (text.len != date_len or text[4] != '-' or text[7] != '-') return null;
    const year = digits(u16, text[0..4]) orelse return null;
    const month = digits(u8, text[5..7]) orelse return null;
    const day = digits(u8, text[8..10]) orelse return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1) return null;
    if (day > epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(month))))) return null;
    return civilDay(year, month, day);
}

fn digits(comptime T: type, text: []const u8) ?T {
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(T, text, 10) catch null;
}

/// Days since the epoch for a civil date (Howard Hinnant's days_from_civil).
fn civilDay(year: u16, month: u8, day: u8) i64 {
    const y: i64 = @as(i64, year) - @as(i64, @intFromBool(month <= 2));
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (m - if (m > 2) @as(i64, 3) else -9) + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

test "trace text preserves milliseconds and escapes attempted extra fields or lines" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try write(&.{
        .ts_ms = 1709251199999,
        .level = .warn,
        .event = "app.search.failed",
        .fields = &.{
            .{ .key = "trace", .value = .{ .trace = @fromBackingInt(0xabcd) } },
            .{ .key = "detail", .value = .{ .word = "x|code=E0008\r\n %" } },
        },
    }, &w);
    const line = w.buffered();
    const header = parseHeader(line) orelse return error.InvalidTraceText;
    try t.expectEqual(@as(i64, 1709251199999), header.ts_ms);
    try t.expectEqualStrings("app.search.failed", header.event);
    try t.expectEqual(@as(?u64, 0xabcd), header.trace);
    try t.expectEqualStrings("detail=x%7Ccode%3DE0008%0D%0A%20%25", header.fields);
    try t.expect(parseHeader("[2025-02-29T23:59:59.999Z WRN] app.search.failed") == null);
}
