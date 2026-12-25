//! Typed log records, compile-time admission rules and JSON encoding.
const std = @import("std");
const failure = @import("../errors/failure.zig");

pub const Level = enum(u2) {
    debug,
    info,
    warn,
    err,

    pub fn name(l: Level) []const u8 {
        return @tagName(l);
    }
};

/// A process-local span identifier. Use it with its trace, not as a cross-process identifier.
pub const SpanId = enum(u64) {
    none = 0,
    _,
};

/// Type of a string constant admitted by `safe`. The bytes are part of the type, not runtime data.
pub fn Safe(comptime str: []const u8) type {
    return struct {
        pub const safe_log_word = str[0..str.len].*;
    };
}

/// Wraps a comptime-known string for a log field.
pub fn safe(comptime str: []const u8) Safe(str) {
    return .{};
}

/// One field's value, after the compile-time check.
pub const Value = union(enum) {
    int: i64,
    uint: u64,
    float: f64,
    boolean: bool,
    /// An enum's tag name, or a compile-time string constant.
    word: []const u8,
    trace: failure.TraceId,
    span: SpanId,
    code: failure.Code,
};

pub const Field = struct {
    key: []const u8,
    value: Value,
};

pub const Record = struct {
    /// Wall clock, milliseconds since the Unix epoch.
    ts_ms: i64,
    level: Level,
    event: []const u8,
    fields: []const Field,
};

/// Reject fields that would collide with span metadata.
pub fn checkSpanFields(comptime T: type, comptime terminal: bool) void {
    for (@typeInfo(T).@"struct".field_names) |key| {
        for ([_][]const u8{
            "ts", "level", "event", "trace", "span", "parent_span", "outcome", "elapsed_ms",
        }) |reserved| {
            if (std.mem.eql(u8, key, reserved)) @compileError("reserved span field: " ++ key);
        }
        if (terminal and std.mem.eql(u8, key, "code")) {
            @compileError("reserved span field: " ++ key);
        }
    }
}

/// `<module>.<object>.<action>`: three or more lowercase dot-separated words.
pub fn checkEvent(comptime event: []const u8) void {
    var dots = 0;
    for (event) |ch| switch (ch) {
        '.' => dots += 1,
        'a'...'z', '0'...'9', '_' => {},
        else => @compileError("log event names are lowercase words and dots: " ++ event),
    };
    if (dots < 2) @compileError("log event must be <module>.<object>.<action>: " ++ event);
}

/// Admit only the value types supported by every sink.
pub fn toValue(comptime key: []const u8, v: anytype) Value {
    const T = @TypeOf(v);
    if (T == failure.TraceId) return .{ .trace = v };
    if (T == failure.Code) return .{ .code = v };
    if (T == SpanId) return .{ .span = v };
    if (comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "safe_log_word")) {
        const bytes = comptime T.safe_log_word;
        if (comptime @typeInfo(@TypeOf(bytes)) == .array and std.meta.Elem(@TypeOf(bytes)) == u8)
            return .{ .word = &T.safe_log_word };
    }
    return switch (@typeInfo(T)) {
        .int => if (@typeInfo(T).int.signedness == .signed)
            .{ .int = @intCast(v) }
        else
            .{ .uint = @intCast(v) },
        .comptime_int => .{ .int = v },
        .float, .comptime_float => .{ .float = @floatCast(v) },
        .bool => .{ .boolean = v },
        .@"enum" => .{ .word = @tagName(v) },
        else => @compileError("log field '" ++ key ++ "' has type " ++ @typeName(T) ++
            ", which may carry user data; log a count, a length, an enum or log.safe(...)"),
    };
}

/// Writes one record as a JSON line (no trailing newline) to `w`.
pub fn writeJson(r: *const Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{{\"ts\":{d},\"level\":\"{s}\",\"event\":\"{s}\"", .{
        r.ts_ms,
        r.level.name(),
        r.event,
    });
    for (r.fields) |f| {
        try w.print(",\"{s}\":", .{f.key});
        switch (f.value) {
            .int => |v| try w.print("{d}", .{v}),
            .uint => |v| try w.print("{d}", .{v}),
            .float => |v| if (std.math.isFinite(v))
                try w.print("{d}", .{v})
            else
                try w.writeAll("null"),
            .boolean => |v| try w.writeAll(if (v) "true" else "false"),
            .word => |v| try std.json.Stringify.encodeJsonString(v, .{}, w),
            inline .trace, .span => |v| try w.print("\"{x:0>16}\"", .{@backingInt(v)}),
            .code => |v| try w.print("\"{f}\"", .{v}),
        }
    }
    try w.writeByte('}');
}

const testing = std.testing;

test "a record renders as one JSON object with typed fields" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const fields = [_]Field{
        .{ .key = "status", .value = .{ .uint = 200 } },
        .{ .key = "ok", .value = .{ .boolean = true } },
        .{ .key = "code", .value = .{ .code = .timeout } },
        .{ .key = "phase", .value = .{ .word = "say \"hi\"" } },
    };
    const r: Record = .{ .ts_ms = 5, .level = .warn, .event = "a.b.c", .fields = &fields };
    try writeJson(&r, &w);
    try testing.expectEqualStrings(
        "{\"ts\":5,\"level\":\"warn\",\"event\":\"a.b.c\",\"status\":200," ++
            "\"ok\":true,\"code\":\"E0002\",\"phase\":\"say \\\"hi\\\"\"}",
        w.buffered(),
    );
}
