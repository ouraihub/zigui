//! Windowless integration: real pipes, launch context, and job teardown on owner exit.
const std = @import("std");
const testing = std.testing;
const proc = @import("zigui_proc");
const fake_agent = @import("proc_test_options").fake_agent;
const io = testing.io;
const gpa = testing.allocator;
const Dir = std.Io.Dir;
const w = std.os.windows;

extern "kernel32" fn OpenProcess(
    access: u32,
    inherit: w.BOOL,
    pid: u32,
) callconv(.winapi) ?w.HANDLE;
extern "kernel32" fn WaitForSingleObject(w.HANDLE, timeout_ms: u32) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(w.HANDLE, code: u32) callconv(.winapi) w.BOOL;
extern "kernel32" fn CreateEventW(
    security: ?*const w.SECURITY_ATTRIBUTES,
    manual_reset: w.BOOL,
    initial_state: w.BOOL,
    name: ?w.LPCWSTR,
) callconv(.winapi) ?w.HANDLE;

const wait_ms = 5000;
const message_count = 10_000;

fn fixturePath() ![:0]u8 {
    return Dir.cwd().realPathFileAlloc(io, fake_agent, gpa);
}

test "fake Agent exchanges 10,000 JSONL frames and keeps stderr separate" {
    const exe = try fixturePath();
    defer gpa.free(exe);
    var child = try proc.Child.spawn(gpa, .{ .argv = &.{ exe, "echo" } });
    defer child.deinit();
    var tx_buffer: [256]u8 = undefined;
    var tx = child.stdinFile().?.writerStreaming(io, &tx_buffer);
    var rx_buffer: [258]u8 = undefined;
    var rx = child.stdoutFile().readerStreaming(io, &rx_buffer);
    var reader = try proc.JsonlReader.init(&rx.interface, 256);
    const text = "你好\\🚀\nnext";
    for (0..message_count) |seq| {
        try proc.writeJsonl(&tx.interface, .{ .seq = seq, .text = text });
        // The small request and reply fit in the pipes, so this mode can alternate safely.
        const expected = tx.interface.buffered();
        var expected_buf: [256]u8 = undefined;
        @memcpy(expected_buf[0..expected.len], expected);
        try tx.interface.flush();
        try testing.expectEqualStrings(expected_buf[0 .. expected.len - 1], (try reader.next()).?);
    }
    child.closeStdin();
    child.closeStdin();
    try testing.expectEqual(null, child.stdinFile());
    try testing.expectEqual(@as(?u32, 0), try child.waitTimeout(wait_ms));
    try testing.expectEqual(null, try reader.next());
    var stderr_buf: [64]u8 = undefined;
    var stderr = child.stderrFile().readerStreaming(io, &stderr_buf);
    try testing.expectEqualStrings("echoed 10000", (try stderr.interface.takeDelimiter('\n')).?);
    try testing.expectEqual(null, try stderr.interface.takeDelimiter('\n'));
}

test "spawn preserves quoted and Unicode arguments, cwd, and replacement environment" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [w.PATH_MAX_WIDE * 3]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const exe = try std.fs.path.join(gpa, &.{ cwd, "fake Agent 测试.exe" });
    defer gpa.free(exe);
    try Dir.cwd().copyFile(fake_agent, tmp.dir, std.fs.path.basename(exe), io, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "marker.txt", .data = "right cwd" });
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("ZIGUI_PROC_TEST", "環境 🚀 = value");

    const argv = [_][]const u8{ exe, "context", "", "a b\\", "a\\\"b", "\t", "测试🚀" };
    var child = try proc.Child.spawn(gpa, .{ .argv = &argv, .env = &env, .cwd = cwd });
    defer child.deinit();
    try testing.expectEqual(@as(?u32, 0), try child.waitTimeout(wait_ms));
    var buffer: [4098]u8 = undefined;
    var stdout = child.stdoutFile().readerStreaming(io, &buffer);
    var reader = try proc.JsonlReader.init(&stdout.interface, 4096);
    const Context = struct {
        exe: []const u8,
        args: []const []const u8,
        marker: []const u8,
        env: ?[]const u8,
    };
    const parsed = try std.json.parseFromSlice(Context, gpa, (try reader.next()).?, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(exe, parsed.value.exe);
    try testing.expectEqual(argv.len - 2, parsed.value.args.len);
    for (argv[2..], parsed.value.args) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqualStrings("right cwd", parsed.value.marker);
    try testing.expectEqualStrings("環境 🚀 = value", parsed.value.env.?);
}

test "an unrelated inheritable handle is not passed to the child" {
    const security: w.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(w.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = .TRUE,
    };
    const event = CreateEventW(&security, .TRUE, .FALSE, null) orelse
        return error.CreateEventFailed;
    defer w.CloseHandle(event);
    var arg_buf: [32]u8 = undefined;
    const arg = try std.fmt.bufPrint(&arg_buf, "{d}", .{@intFromPtr(event)});
    const exe = try fixturePath();
    defer gpa.free(exe);
    var child = try proc.Child.spawn(gpa, .{ .argv = &.{ exe, "signal-if-inherited", arg } });
    defer child.deinit();
    try testing.expectEqual(@as(?u32, 0), try child.waitTimeout(wait_ms));
    try testing.expectEqual(@as(u32, 258), WaitForSingleObject(event, 0));
}

test "terminate closes the job without consuming the process handle" {
    const exe = try fixturePath();
    defer gpa.free(exe);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [w.PATH_MAX_WIDE * 3]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    var child = try proc.Child.spawn(gpa, .{ .argv = &.{ exe, "leaf" }, .cwd = cwd });
    defer child.deinit();
    try testing.expectEqual(null, try child.waitTimeout(0));
    child.terminate();
    child.terminate();
    try testing.expect((try child.waitTimeout(wait_ms)) != null);
}

test "launch failures unwind spawn allocations and reject ambiguous paths" {
    try testing.expectError(error.InvalidArgument, proc.Child.spawn(gpa, .{ .argv = &.{} }));
    try testing.expectError(error.InvalidArgument, proc.Child.spawn(gpa, .{
        .argv = &.{"cmd.exe"},
    }));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [w.PATH_MAX_WIDE * 3]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    const missing = try std.fs.path.join(gpa, &.{ cwd, "missing.exe" });
    defer gpa.free(missing);
    try testing.checkAllAllocationFailures(gpa, spawnMissing, .{missing});
}

fn spawnMissing(allocator: std.mem.Allocator, exe: []const u8) !void {
    const result = proc.Child.spawn(allocator, .{ .argv = &.{exe} });
    if (result) |child| {
        var unexpected = child;
        unexpected.deinit();
        return error.UnexpectedProcess;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
}

test "owner process exit without deinit kills both child and grandchild" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try fixturePath();
    defer gpa.free(exe);
    // Do not start the owner in a zigui job: only its own job handle should enforce teardown.
    var owner = try std.process.spawn(io, .{
        .argv = &.{ exe, "owner" },
        .cwd = .{ .dir = tmp.dir },
        .stdin = .pipe,
        .stdout = .ignore,
        .create_no_window = true,
    });
    defer owner.kill(io);
    const branch = try awaitProcess(tmp.dir, "branch.pid");
    defer w.CloseHandle(branch);
    errdefer _ = TerminateProcess(branch, 1);
    const leaf = try awaitProcess(tmp.dir, "leaf.pid");
    defer w.CloseHandle(leaf);
    errdefer _ = TerminateProcess(leaf, 1);
    try testing.expectEqual(@as(u32, 258), WaitForSingleObject(branch, 0));
    try testing.expectEqual(@as(u32, 258), WaitForSingleObject(leaf, 0));

    const stdin = owner.stdin.?;
    try stdin.writeStreamingAll(io, "!");
    try testing.expectEqual(@as(u32, 0), WaitForSingleObject(owner.id.?, wait_ms));
    try testing.expectEqual(std.process.Child.Term{ .exited = 23 }, try owner.wait(io));
    try testing.expectEqual(@as(u32, 0), WaitForSingleObject(branch, wait_ms));
    try testing.expectEqual(@as(u32, 0), WaitForSingleObject(leaf, wait_ms));
}

fn awaitProcess(dir: Dir, pid_file: []const u8) !w.HANDLE {
    for (0..wait_ms / 10) |_| {
        var buffer: [16]u8 = undefined;
        const data = dir.readFile(io, pid_file, &buffer) catch |err| switch (err) {
            error.FileNotFound, error.FileBusy => {
                try std.Io.sleep(io, .fromMilliseconds(10), .awake);
                continue;
            },
            else => return err,
        };
        if (data.len != 0 and data[data.len - 1] == '\n') {
            const pid = try std.fmt.parseInt(u32, data[0 .. data.len - 1], 10);
            // SYNCHRONIZE for assertions; PROCESS_TERMINATE for failure-only fixture cleanup.
            return OpenProcess(0x00100001, .FALSE, pid) orelse error.CannotOpenFixtureProcess;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.FixtureNotReady;
}
