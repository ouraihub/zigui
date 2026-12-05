//! Windows panic output never enters the ordinary logger, its locks, or the allocator.
const std = @import("std");
const w = std.os.windows;
const base = @import("zigui_base");

pub const Panic = std.debug.FullPanic(handle);
const filename = "autocode.panic.jsonl";
var output: std.atomic.Value(usize) = .init(0);
var writer_thread: std.atomic.Value(u32) = .init(0);

pub fn install(io: std.Io, dir: std.Io.Dir, gpa: std.mem.Allocator) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buf) catch return;
    const path = std.Io.Dir.path.join(gpa, &.{ buf[0..len], filename }) catch return;
    defer gpa.free(path);
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, path) catch return;
    defer gpa.free(wide);
    const append_data = 4;
    const share_read_write = 3;
    const open_always = 4;
    const open_reparse_point = 0x00200000;
    const file = CreateFileW(wide, append_data, share_read_write, null, open_always, open_reparse_point, null);
    if (file == w.INVALID_HANDLE_VALUE) return;
    // Process-owned: a panic can occur while shutdown is in progress.
    output.store(@intFromPtr(file), .release);
}

fn handle(_: []const u8, _: ?usize) noreturn {
    const tid = GetCurrentThreadId();
    if (writer_thread.cmpxchgStrong(0, tid, .acq_rel, .acquire)) |owner| {
        if (owner != tid) Sleep(1000);
        std.process.abort();
    }
    const file = output.load(.acquire);
    if (file != 0) {
        var now: w.FILETIME = undefined;
        GetSystemTimeAsFileTime(&now);
        const ticks = (@as(u64, now.dwHighDateTime) << 32) | now.dwLowDateTime;
        const trace = base.TraceId.currentPanic();
        const fields = [_]base.log.Field{
            .{ .key = "code", .value = .{ .code = .internal } },
            .{ .key = "trace", .value = .{ .trace = trace } },
        };
        const record: base.log.Record = .{
            .ts_ms = @as(i64, @intCast(ticks / 10_000)) - 11_644_473_600_000,
            .level = .err,
            .event = "app.panic.unhandled",
            .fields = if (trace == .none) fields[0..1] else &fields,
        };
        var buf: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        base.log.writeJson(&record, &writer) catch std.process.abort();
        writer.writeByte('\n') catch std.process.abort();
        const line = writer.buffered();
        var written: u32 = 0;
        _ = WriteFile(@ptrFromInt(file), line.ptr, @intCast(line.len), &written, null);
    }
    std.process.abort();
}

extern "kernel32" fn CreateFileW(w.LPCWSTR, u32, u32, ?*const w.SECURITY_ATTRIBUTES, u32, u32, ?w.HANDLE) callconv(.winapi) w.HANDLE;
extern "kernel32" fn WriteFile(w.HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) w.BOOL;
extern "kernel32" fn GetSystemTimeAsFileTime(*w.FILETIME) callconv(.winapi) void;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
