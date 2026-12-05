//! Optional stderr mirror. The primary sink always receives the original record first.
const std = @import("std");
const base = @import("zigui_base");
const windows = std.os.windows;
const Record = base.log.Record;
const Writer = std.Io.Writer;

pub const Sink = struct {
    io: std.Io,
    primary: base.log.Sink,
    output: windows.HANDLE,
    color: bool,
    // Serializes stderr writes and protects the output-failure flag.
    mutex: std.Io.Mutex = .init,
    disconnected: bool = false,

    pub fn open(io: std.Io, mode: ?[]const u8, no_color: ?[]const u8, primary: base.log.Sink) ?Sink {
        if (!std.mem.eql(u8, mode orelse return null, "trace")) return null;
        const output = stderr() orelse blk: {
            // A GUI process may not inherit a console, even when launched from one.
            // Never create a console or replace an inherited redirection.
            const attach_parent_process = std.math.maxInt(u32);
            if (!AttachConsole(attach_parent_process).toBool()) return null;
            break :blk stderr() orelse return null;
        };
        const allow_color = if (no_color) |value| value.len == 0 else true;
        return init(io, primary, output, allow_color);
    }

    fn init(io: std.Io, primary: base.log.Sink, output: windows.HANDLE, allow_color: bool) Sink {
        return .{
            .io = io,
            .primary = primary,
            .output = output,
            .color = allow_color and usesVirtualTerminal(output),
        };
    }

    pub fn sink(self: *Sink) base.log.Sink {
        return .{ .ptr = self, .vtable = &.{ .write = write } };
    }

    fn write(ptr: *anyopaque, record: *const Record) void {
        const self: *Sink = @ptrCast(@alignCast(ptr));
        self.primary.write(record);
        var buf: [512]u8 = undefined;
        var writer: Writer = .fixed(&buf);
        format(&writer, record, self.color) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.disconnected) return;
        if (!writeAll(self.output, writer.buffered())) {
            // A closed pipe or detached terminal must not affect disk or the viewer.
            self.disconnected = true;
        }
    }
};

fn stderr() ?windows.HANDLE {
    const std_error_handle: u32 = @bitCast(@as(i32, -12));
    const handle = GetStdHandle(std_error_handle) orelse return null;
    return if (handle == windows.INVALID_HANDLE_VALUE) null else handle;
}

fn usesVirtualTerminal(handle: windows.HANDLE) bool {
    var mode: u32 = 0;
    return GetConsoleMode(handle, &mode).toBool() and
        mode & windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING != 0;
}

fn writeAll(handle: windows.HANDLE, bytes: []const u8) bool {
    var remaining = bytes;
    while (remaining.len != 0) {
        var written: u32 = 0;
        if (!WriteFile(handle, remaining.ptr, @intCast(remaining.len), &written, null).toBool() or
            written == 0) return false;
        remaining = remaining[written..];
    }
    return true;
}

fn format(writer: *Writer, record: *const Record, color: bool) Writer.Error!void {
    const second: u32 = @intCast(@mod(@divFloor(record.ts_ms, std.time.ms_per_s), std.time.s_per_day));
    const label, const ansi = switch (record.level) {
        .debug => .{ "DBG", "\x1b[36m" },
        .info => .{ "INF", "\x1b[32m" },
        .warn => .{ "WRN", "\x1b[33m" },
        .err => .{ "ERR", "\x1b[31m" },
    };
    try writer.print("[{d:0>2}:{d:0>2}:{d:0>2} {s}{s}{s}] ", .{
        second / 3600,           (second / 60) % 60, second % 60,
        if (color) ansi else "", label,              if (color) "\x1b[0m" else "",
    });
    for (record.fields) |field| {
        if (!std.mem.eql(u8, field.key, "trace")) continue;
        if (field.value == .trace and field.value.trace != .none) {
            try writer.print("TraceId:{x:0>16}|", .{@backingInt(field.value.trace)});
        }
        break;
    }
    try writer.writeAll(record.event);
    // Show only the known diagnostic labels, never arbitrary string fields.
    for (record.fields) |field| switch (field.value) {
        .span => |id| {
            if (id == .none) continue;
            const key = if (std.mem.eql(u8, field.key, "span")) "SpanId" else if (std.mem.eql(u8, field.key, "parent_span")) "ParentSpanId" else continue;
            try writer.print("|{s}:{x:0>16}", .{ key, @backingInt(id) });
        },
        .word => |word| {
            if (!std.mem.eql(u8, field.key, "outcome")) continue;
            if (std.meta.stringToEnum(Outcome, word)) |outcome|
                try writer.print("|Outcome:{s}", .{@tagName(outcome)});
        },
        .uint => |ms| if (std.mem.eql(u8, field.key, "elapsed_ms")) try writer.print("|Elapsed:{d}ms", .{ms}),
        .code => |code| if (std.mem.eql(u8, field.key, "code")) try writer.print("|Code:{f}", .{code}),
        else => {},
    };
    try writer.writeByte('\n');
}

const Outcome = enum { ok, failed, canceled, timeout };

extern "kernel32" fn AttachConsole(u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn GetConsoleMode(windows.HANDLE, *u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WriteFile(windows.HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) windows.BOOL;

test "trace console keeps full chain IDs and only known diagnostic fields" {
    var buf: [512]u8 = undefined;
    var writer: Writer = .fixed(&buf);
    try format(&writer, &.{
        .ts_ms = (std.time.s_per_day + 10 * 3600 + 42 * 60 + 7) * std.time.ms_per_s,
        .level = .err,
        .event = "app.search.failed",
        .fields = &.{
            .{ .key = "trace", .value = .{ .trace = @fromBackingInt(0x05b287fe7fd7d54b) } },
            .{ .key = "span", .value = .{ .span = @fromBackingInt(2) } },
            .{ .key = "parent_span", .value = .{ .span = @fromBackingInt(1) } },
            .{ .key = "outcome", .value = .{ .word = "failed" } },
            .{ .key = "elapsed_ms", .value = .{ .uint = 37 } },
            .{ .key = "code", .value = .{ .code = .network } },
            .{ .key = "detail", .value = .{ .word = "not a console field" } },
        },
    }, false);
    try std.testing.expectEqualStrings("[10:42:07 ERR] TraceId:05b287fe7fd7d54b|app.search.failed|SpanId:0000000000000002|ParentSpanId:0000000000000001|Outcome:failed|Elapsed:37ms|Code:E0008\n", writer.buffered());
}

test "trace console colors only the level and omits unset IDs" {
    var buf: [512]u8 = undefined;
    var writer: Writer = .fixed(&buf);
    try format(&writer, &.{
        .ts_ms = 0,
        .level = .info,
        .event = "app.workbench.started",
        .fields = &.{
            .{ .key = "trace", .value = .{ .trace = .none } },
            .{ .key = "outcome", .value = .{ .word = "\x1b[2J\n" } },
        },
    }, true);
    try std.testing.expectEqualStrings("[00:00:00 \x1b[32mINF\x1b[0m] app.workbench.started\n", writer.buffered());
}

test "trace console redirection stays plain and keeps the primary JSONL unchanged" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const output = try dir.dir.createFile(t.io, "stderr", .{});
    defer output.close(t.io);
    var primary: base.MemorySink = .init(t.allocator, t.io);
    defer primary.deinit();
    var console = Sink.init(t.io, primary.sink(), output.handle, true);
    const log: base.Logger = .{ .sink = console.sink() };
    log.debug("app.logging.debug_enabled", .{});
    log.warn("app.logging.invalid_level", .{ .code = base.Code.invalid_input });
    const text = try dir.dir.readFileAlloc(t.io, "stderr", t.allocator, .limited(512));
    defer t.allocator.free(text);
    try t.expectEqualStrings("[00:00:00 WRN] app.logging.invalid_level|Code:E0003\n", text);
    try t.expectEqual(@as(usize, 1), primary.lines.items.len);
    try t.expectEqualStrings("{\"ts\":0,\"level\":\"warn\",\"event\":\"app.logging.invalid_level\",\"code\":\"E0003\"}", primary.lines.items[0]);
}

test "trace console write failure does not interrupt primary logging" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    const file = try dir.dir.createFile(t.io, "stderr", .{});
    file.close(t.io);
    const read_only = try dir.dir.openFile(t.io, "stderr", .{});
    defer read_only.close(t.io);
    var primary: base.MemorySink = .init(t.allocator, t.io);
    defer primary.deinit();
    var console = Sink.init(t.io, primary.sink(), read_only.handle, true);
    const log: base.Logger = .{ .sink = console.sink() };
    log.info("app.workbench.started", .{});
    log.info("app.workbench.closed", .{});
    try t.expect(console.disconnected);
    try t.expectEqual(@as(usize, 2), primary.lines.items.len);
    try t.expectEqualStrings("{\"ts\":0,\"level\":\"info\",\"event\":\"app.workbench.closed\"}", primary.lines.items[1]);
}
