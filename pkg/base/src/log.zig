//! Structured logging, the one implementation every zigui package uses. A `Logger` is made by
//! the host and passed in; libraries never write to a global. Each record is an event name,
//! a level and typed fields, written by a `Sink` (JSONL file, memory, nothing).
//!
//!     log.info("net.http.request", .{ .trace = t, .status = 200, .elapsed_ms = ms });
//!
//! Field values are checked at compile time: integers, floats, booleans, enums (including
//! `Code`, `TraceId`, and `SpanId`) and constants from `safe`. A runtime string, slice or
//! arbitrary struct does not compile, keeping user data out of logs by default. See docs/05 §8.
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
    /// Optional host-wide threshold, borrowed by every copy. It cannot widen min_level.
    shared_min_level: ?*const std.atomic.Value(u8) = null,

    /// Writes nothing: the default for libraries whose host passed no logger.
    pub const disabled: Logger = .{ .sink = null };

    pub fn init(sink: Sink, clock: Clock, min_level: Level) Logger {
        return .{ .sink = sink, .clock = clock, .min_level = min_level };
    }

    pub fn enabled(l: Logger, level: Level) bool {
        if (l.sink == null or @backingInt(level) < @backingInt(l.min_level)) return false;
        const shared = l.shared_min_level orelse return true;
        return @backingInt(level) >= shared.load(.monotonic);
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
        l.emitWithFields(level, event, fields, 0, &.{});
    }

    fn emitWithFields(
        l: Logger,
        level: Level,
        comptime event: []const u8,
        fields: anytype,
        comptime max_prefix: usize,
        prefix: []const Field,
    ) void {
        comptime checkEvent(event);
        if (!l.enabled(level)) return;
        const names = @typeInfo(@TypeOf(fields)).@"struct".field_names;
        var buf: [names.len + max_prefix]Field = undefined;
        @memcpy(buf[0..prefix.len], prefix);
        inline for (names, 0..) |name, i| {
            buf[prefix.len + i] = .{ .key = name, .value = toValue(name, @field(fields, name)) };
        }
        const r: Record = .{
            .ts_ms = l.clock.now_ms(l.clock.ptr),
            .level = level,
            .event = event,
            .fields = buf[0 .. prefix.len + names.len],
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

/// For durations only; a separate clock keeps wall-clock corrections out of elapsed times.
pub const MonotonicClock = struct {
    ptr: ?*anyopaque = null,
    now_ns: *const fn (?*anyopaque) i128,
};

/// Borrows `io` for the span's lifetime, including any time it spends in a task queue.
pub fn ioMonotonicClock(io: *const std.Io) MonotonicClock {
    return .{ .ptr = @constCast(io), .now_ns = struct {
        fn f(p: ?*anyopaque) i128 {
            const i: *const std.Io = @ptrCast(@alignCast(p.?));
            return std.Io.Timestamp.now(i.*, .awake).nanoseconds;
        }
    }.f };
}

/// A process-local span identifier. Use it with its trace, not as a cross-process identifier.
pub const SpanId = enum(u64) {
    none = 0,
    _,
};

/// Copy this into tasks or messages to explicitly associate descendant work.
pub const SpanContext = struct {
    trace: failure.TraceId,
    span: SpanId,
    parent_span: SpanId = .none,
};

/// Terminal result; cancellation and timeout codes receive distinct outcome labels.
pub const Outcome = union(enum) {
    success,
    failure: failure.Code,
};

const Terminal = enum { ok, failed, canceled, timeout };
var next_span: std.atomic.Value(u64) = .init(1);

/// Keep a single owner: copying this value duplicates finish state. Give descendants only
/// `context()`; for an ownership handoff, stop using the sender's copy. Call `finish` on
/// every terminal path. Methods neither read nor set panic association.
pub const Span = struct {
    trace: failure.TraceId,
    span_id: SpanId,
    parent_span: SpanId,
    logger: Logger,
    clock: MonotonicClock,
    started_ns: i128,
    finished: bool = false,

    const max_fields = 6;

    /// Start a root from a caller-assigned trace; does not itself emit a start event.
    pub fn start(logger: Logger, clock: MonotonicClock, trace: failure.TraceId) Span {
        return init(logger, clock, trace, .none);
    }

    /// Start a distinct span on the supplied parent's trace, possibly on another thread.
    pub fn child(logger: Logger, clock: MonotonicClock, parent: SpanContext) Span {
        return init(logger, clock, parent.trace, parent.span);
    }

    fn init(logger: Logger, clock: MonotonicClock, trace: failure.TraceId, parent: SpanId) Span {
        return .{
            .trace = trace,
            .span_id = @fromBackingInt(next_span.fetchAdd(1, .monotonic)),
            .parent_span = parent,
            .logger = logger,
            .clock = clock,
            .started_ns = if (logger.sink != null) clock.now_ns(clock.ptr) else 0,
        };
    }

    pub fn context(s: *const Span) SpanContext {
        return .{ .trace = s.trace, .span = s.span_id, .parent_span = s.parent_span };
    }

    pub fn event(s: *const Span, level: Level, comptime name: []const u8, fields: anytype) void {
        comptime checkSpanFields(@TypeOf(fields), false);
        var prefix: [max_fields]Field = undefined;
        const len = s.writeContext(&prefix);
        s.logger.emitWithFields(level, name, fields, max_fields, prefix[0..len]);
    }

    /// First finish wins, including when filtered out or disabled. Sinks are best-effort.
    /// Success and cancellation log at info; other failures log at err with a stable code.
    pub fn finish(s: *Span, comptime name: []const u8, outcome: Outcome, fields: anytype) void {
        comptime checkSpanFields(@TypeOf(fields), true);
        if (s.finished) return;
        s.finished = true;
        const terminal: Terminal = switch (outcome) {
            .success => .ok,
            .failure => |code| switch (code) {
                .canceled => .canceled,
                .timeout => .timeout,
                else => .failed,
            },
        };
        const level: Level = if (terminal == .ok or terminal == .canceled) .info else .err;
        if (!s.logger.enabled(level)) return;
        const elapsed_ns = @max(0, s.clock.now_ns(s.clock.ptr) -| s.started_ns);
        const ms = @min(std.math.maxInt(u64), @divTrunc(elapsed_ns, std.time.ns_per_ms));
        var prefix: [max_fields]Field = undefined;
        var len = s.writeContext(&prefix);
        prefix[len] = .{ .key = "outcome", .value = toValue("outcome", terminal) };
        prefix[len + 1] = .{ .key = "elapsed_ms", .value = .{ .uint = @intCast(ms) } };
        len += 2;
        if (outcome == .failure) {
            prefix[len] = .{ .key = "code", .value = .{ .code = outcome.failure } };
            len += 1;
        }
        s.logger.emitWithFields(level, name, fields, max_fields, prefix[0..len]);
    }

    fn writeContext(s: *const Span, prefix: *[max_fields]Field) usize {
        prefix[0] = .{ .key = "trace", .value = .{ .trace = s.trace } };
        prefix[1] = .{ .key = "span", .value = .{ .span = s.span_id } };
        if (s.parent_span == .none) return 2;
        prefix[2] = .{ .key = "parent_span", .value = .{ .span = s.parent_span } };
        return 3;
    }
};

fn checkSpanFields(comptime T: type, comptime terminal: bool) void {
    for (@typeInfo(T).@"struct".field_names) |key| {
        for ([_][]const u8{
            "ts", "level", "event", "trace", "span", "parent_span", "outcome", "elapsed_ms",
        }) |reserved| {
            if (std.mem.eql(u8, key, reserved)) @compileError("reserved span field: " ++ key);
        }
        if (terminal and std.mem.eql(u8, key, "code")) @compileError("reserved span field: " ++ key);
    }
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
        \\{"ts":5,"level":"warn","event":"a.b.c","status":200,"ok":true,"code":"E0002","phase":"say \"hi\""}
    , w.buffered());
}

const SpanTestCapture = struct {
    records: [4][512]u8 = undefined,
    lengths: [4]usize = undefined,
    count: usize = 0,
    wall_ms: i64 = 9000,
    mono_ns: i128 = 0,

    const Event = struct {
        ts: i64,
        level: Level,
        event: []const u8,
        trace: []const u8,
        span: []const u8,
        parent_span: ?[]const u8 = null,
        outcome: ?Terminal = null,
        elapsed_ms: ?u64 = null,
        code: ?[]const u8 = null,
        kind: ?[]const u8 = null,
    };

    fn logger(self: *SpanTestCapture) Logger {
        return .{
            .sink = .{ .ptr = self, .vtable = &.{ .write = record } },
            .clock = .{ .ptr = self, .now_ms = wall },
            .min_level = .debug,
        };
    }

    fn clock(self: *SpanTestCapture) MonotonicClock {
        return .{ .ptr = self, .now_ns = mono };
    }

    fn wall(ptr: ?*anyopaque) i64 {
        const self: *SpanTestCapture = @ptrCast(@alignCast(ptr.?));
        return self.wall_ms;
    }

    fn mono(ptr: ?*anyopaque) i128 {
        const self: *SpanTestCapture = @ptrCast(@alignCast(ptr.?));
        return self.mono_ns;
    }

    fn record(ptr: *anyopaque, r: *const Record) void {
        const self: *SpanTestCapture = @ptrCast(@alignCast(ptr));
        var writer = std.Io.Writer.fixed(&self.records[self.count]);
        writeJson(r, &writer) catch unreachable;
        self.lengths[self.count] = writer.buffered().len;
        self.count += 1;
    }

    fn parse(self: *const SpanTestCapture, index: usize) !std.json.Parsed(Event) {
        const bytes = self.records[index][0..self.lengths[index]];
        return std.json.parseFromSlice(Event, testing.allocator, bytes, .{});
    }
};

test "a root completes once using elapsed monotonic time even if wall time goes backwards" {
    var capture: SpanTestCapture = .{};
    var span = Span.start(capture.logger(), capture.clock(), @fromBackingInt(0x123));
    span.event(.debug, "test.root.started", .{ .kind = safe("manual") });
    capture.wall_ms = 1000;
    capture.mono_ns = 9 * std.time.ns_per_ms + 44;
    span.finish("test.root.completed", .success, .{});
    span.finish("test.root.completed", .{ .failure = .canceled }, .{});
    try testing.expectEqual(@as(usize, 2), capture.count);
    const start = try capture.parse(0);
    defer start.deinit();
    try testing.expectEqualStrings("manual", start.value.kind.?);
    const finish = try capture.parse(1);
    defer finish.deinit();
    try testing.expectEqualStrings("0000000000000123", finish.value.trace);
    try testing.expectEqualStrings(start.value.span, finish.value.span);
    try testing.expectEqual(Level.info, finish.value.level);
    try testing.expectEqual(@as(i64, 1000), finish.value.ts);
    try testing.expectEqual(@as(?u64, 9), finish.value.elapsed_ms);
    try testing.expectEqual(@as(?Terminal, .ok), finish.value.outcome);
}

test "explicit child context correlates across threads, not via panic association" {
    const Worker = struct {
        fn run(capture: *SpanTestCapture, parent: SpanContext) void {
            const unrelated = @as(failure.TraceId, @fromBackingInt(0x456)).associatePanic();
            defer unrelated.restore();
            var child = Span.child(capture.logger(), capture.clock(), parent);
            child.event(.warn, "test.child.diagnostic", .{ .code = failure.Code.network });
            child.finish("test.child.completed", .{ .failure = .network }, .{});
        }
    };
    var capture: SpanTestCapture = .{};
    var prng = std.Random.DefaultPrng.init(0);
    const trace = failure.TraceId.generate(prng.random());
    var root = Span.start(capture.logger(), capture.clock(), trace);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &capture, root.context() });
    thread.join();
    root.finish("test.root.completed", .{ .failure = .network }, .{});
    const next_trace = failure.TraceId.generate(prng.random());
    var other = Span.start(capture.logger(), capture.clock(), next_trace);
    other.finish("test.root.completed", .{ .failure = .timeout }, .{});
    try testing.expectEqual(@as(usize, 4), capture.count);
    const diagnostic = try capture.parse(0);
    defer diagnostic.deinit();
    const child = try capture.parse(1);
    defer child.deinit();
    const parent = try capture.parse(2);
    defer parent.deinit();
    const timeout = try capture.parse(3);
    defer timeout.deinit();
    try testing.expectEqualStrings(parent.value.trace, diagnostic.value.trace);
    try testing.expectEqualStrings(parent.value.trace, child.value.trace);
    try testing.expectEqualStrings(parent.value.span, child.value.parent_span.?);
    try testing.expect(!std.mem.eql(u8, parent.value.trace, timeout.value.trace));
    try testing.expectEqual(@as(?Terminal, .failed), parent.value.outcome);
    try testing.expectEqualStrings("E0008", parent.value.code.?);
    try testing.expectEqual(@as(?Terminal, .timeout), timeout.value.outcome);
    try testing.expectEqualStrings("E0002", timeout.value.code.?);
}

test "cancellation is terminal and cannot be overwritten by late success" {
    var capture: SpanTestCapture = .{};
    var span = Span.start(capture.logger(), capture.clock(), @fromBackingInt(0x123));
    span.finish("test.root.completed", .{ .failure = .canceled }, .{});
    span.finish("test.root.completed", .success, .{});
    try testing.expectEqual(@as(usize, 1), capture.count);
    const canceled = try capture.parse(0);
    defer canceled.deinit();
    try testing.expectEqual(@as(?Terminal, .canceled), canceled.value.outcome);
    try testing.expectEqualStrings("E0001", canceled.value.code.?);
}
