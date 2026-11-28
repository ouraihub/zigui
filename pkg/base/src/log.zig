//! Structured logging, the one implementation every zigui package uses. A `Logger` is made by
//! the host and passed in; libraries never write to a global. Each record is an event name,
//! a level and typed fields, written by a `Sink` (JSONL file, memory, nothing).
//!
//!     log.info("net.http.request", .{ .trace = t, .status = 200, .elapsed_ms = ms });
//!
//! Field values are checked at compile time: integers, floats, booleans, enums (including
//! `Code` and `TraceId`) and `Safe` constants. A string, a slice or a struct does not compile,
//! so user data, paths, URLs and secrets cannot reach a log by accident. See docs/05 §8.
const std = @import("std");
const failure = @import("failure.zig");

pub const Level = enum(u2) {
    debug,
    info,
    warn,
    err,

    pub fn name(l: Level) []const u8 {
        return @tagName(l);
    }
};

/// A string known at compile time (a constant, an enum's name): safe to log.
pub const Safe = struct {
    str: []const u8,
};

/// Wraps a comptime-known string for a log field.
pub fn safe(comptime str: []const u8) Safe {
    return .{ .str = str };
}

/// One field's value, after the compile-time check.
pub const Value = union(enum) {
    int: i64,
    uint: u64,
    float: f64,
    boolean: bool,
    /// An enum's tag name, or a `Safe` string.
    word: []const u8,
    trace: failure.TraceId,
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

/// Where records go. `write` may be called from any thread: implementations serialize.
/// It never fails to the caller: a sink that cannot write counts the loss in `dropped`.
pub const Sink = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        write: *const fn (*anyopaque, *const Record) void,
    };

    pub fn write(s: Sink, r: *const Record) void {
        s.vtable.write(s.ptr, r);
    }
};

/// Gets the time for records. A function, not `std.Io`, so tests can fix it.
pub const Clock = struct {
    ptr: ?*anyopaque = null,
    now_ms: *const fn (?*anyopaque) i64,
};

pub const Logger = struct {
    sink: ?Sink,
    clock: Clock = zero_clock,
    min_level: Level = .info,

    /// Writes nothing: the default for libraries whose host passed no logger.
    pub const disabled: Logger = .{ .sink = null };

    pub fn init(sink: Sink, clock: Clock, min_level: Level) Logger {
        return .{ .sink = sink, .clock = clock, .min_level = min_level };
    }

    pub fn enabled(l: Logger, level: Level) bool {
        return l.sink != null and @backingInt(level) >= @backingInt(l.min_level);
    }

    pub fn debug(l: Logger, comptime event: []const u8, fields: anytype) void {
        l.emit(.debug, event, fields);
    }

    pub fn info(l: Logger, comptime event: []const u8, fields: anytype) void {
        l.emit(.info, event, fields);
    }

    pub fn warn(l: Logger, comptime event: []const u8, fields: anytype) void {
        l.emit(.warn, event, fields);
    }

    pub fn err(l: Logger, comptime event: []const u8, fields: anytype) void {
        l.emit(.err, event, fields);
    }

    pub fn emit(l: Logger, level: Level, comptime event: []const u8, fields: anytype) void {
        comptime checkEvent(event);
        if (!l.enabled(level)) return;
        const names = @typeInfo(@TypeOf(fields)).@"struct".field_names;
        var buf: [names.len]Field = undefined;
        inline for (names, 0..) |name, i| {
            buf[i] = .{ .key = name, .value = toValue(name, @field(fields, name)) };
        }
        const r: Record = .{
            .ts_ms = l.clock.now_ms(l.clock.ptr),
            .level = level,
            .event = event,
            .fields = &buf,
        };
        l.sink.?.write(&r);
    }
};

const zero_clock: Clock = .{ .now_ms = struct {
    fn f(_: ?*anyopaque) i64 {
        return 0;
    }
}.f };

/// The wall clock of `io`.
pub fn ioClock(io: *const std.Io) Clock {
    return .{ .ptr = @constCast(io), .now_ms = struct {
        fn f(p: ?*anyopaque) i64 {
            const i: *const std.Io = @ptrCast(@alignCast(p.?));
            const ns = std.Io.Timestamp.now(i.*, .real).nanoseconds;
            return @intCast(@divFloor(ns, std.time.ns_per_ms));
        }
    }.f };
}

/// `<module>.<object>.<action>`: three or more lowercase dot-separated words.
fn checkEvent(comptime event: []const u8) void {
    var dots = 0;
    for (event) |ch| switch (ch) {
        '.' => dots += 1,
        'a'...'z', '0'...'9', '_' => {},
        else => @compileError("log event names are lowercase words and dots: " ++ event),
    };
    if (dots < 2) @compileError("log event must be <module>.<object>.<action>: " ++ event);
}

fn toValue(comptime key: []const u8, v: anytype) Value {
    const T = @TypeOf(v);
    if (T == failure.TraceId) return .{ .trace = v };
    if (T == failure.Code) return .{ .code = v };
    if (T == Safe) return .{ .word = v.str };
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
            .trace => |v| try w.print("\"{x:0>16}\"", .{@backingInt(v)}),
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
        \\{"ts":5,"level":"warn","event":"a.b.c","status":200,"ok":true,"code":"E0002","phase":"say \"hi\""}
    , w.buffered());
}
