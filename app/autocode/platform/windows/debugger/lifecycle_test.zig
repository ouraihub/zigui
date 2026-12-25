//! Actual worker shutdown: a pending session must not keep a process or its handles alive.
const std = @import("std");
const t = std.testing;
const Io = std.Io;
const build = @import("build.zig");
const launch = @import("launch.zig");
const Session = @import("session.zig").Session;

fn wake(ptr: *anyopaque) void {
    const event: *Io.Event = @ptrCast(@alignCast(ptr));
    event.set(t.io);
}

fn wait(event: *Io.Event) !void {
    try event.waitTimeout(t.io, .{
        .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
    });
}

test "debugger lifecycle: repeated disconnect preserves the first deadline and blocks resume" {
    var signal: Io.Event = .unset;
    const input: launch.Preparation = .{
        .gpa = t.allocator,
        .io = t.io,
        .waker = .{ .ptr = &signal, .wakeFn = wake },
        .inode = 0,
        .root = "",
        .source = "",
        .target = "",
        .line = 0,
        .granularity = .line,
        .tcp_timeout = null,
    };
    // Exercise only the control path before any worker reads a prepared plan.
    var session: Session = .{ .p = &input, .plan = undefined, .paused_thread = 7 };
    session.disconnect();
    try t.expect(session.snapshot().stopping);
    try t.expect(session.snapshot().deadline != 0);
    session.progress.deadline = 1;
    session.disconnect();
    session.resumeTarget(.continue_target);
    try t.expectEqual(1, session.snapshot().deadline);
    try t.expect(session.queued_resume == null);
}

test "debugger lifecycle: canceling a ready build prevents launch and joins the worker" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "workspace", .default_dir);
    const root = try tmp.dir.openDir(t.io, "workspace", .{});
    defer root.close(t.io);
    var storage: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = storage[0..try root.realPath(t.io, &storage)];
    var wide: [260]u16 = undefined;
    const n = GetSystemDirectoryW(&wide, wide.len);
    if (n == 0 or n >= wide.len) return error.NoSystemDirectory;
    const system = try std.unicode.wtf16LeToWtf8Alloc(t.allocator, wide[0..n]);
    defer t.allocator.free(system);
    const command = try Io.Dir.path.join(t.allocator, &.{ system, "cmd.exe" });
    defer t.allocator.free(command);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var signal: Io.Event = .unset;
    const job = try build.Run.start(.{
        .gpa = t.allocator,
        .io = t.io,
        .config = tmp.dir,
        .exe = tmp.dir,
        .env = &env,
        .root = path,
        .root_inode = (try root.stat(t.io)).inode,
        .kind = .none,
        .task = .{
            .command = command,
            .label = "local marker",
            .args = &.{ "/d", "/c", "echo started > marker.txt" },
        },
        .waker = .{ .ptr = &signal, .wakeFn = wake },
    });
    defer job.deinit();
    try wait(&signal);
    try t.expectEqual(.ready, job.snapshot().status);
    signal.reset();
    job.cancel();
    job.begin();
    try wait(&signal);
    try t.expect(job.isDone());
    try t.expectEqual(.canceled, job.snapshot().status);
    try t.expectError(error.FileNotFound, root.statFile(t.io, "marker.txt", .{}));
}

extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
