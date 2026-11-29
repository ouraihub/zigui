//! Runs a package-manager executable directly; its entire process tree belongs to one job.
const std = @import("std");
const proc = @import("zigui_proc");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Capture = struct {
    bytes: [64 * 1024]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,
    failed: bool = false,

    fn drain(self: *Capture, io: Io, file: Io.File) void {
        var buffer: [4096]u8 = undefined;
        var reader = file.readerStreaming(io, &buffer);
        while (true) {
            const data = reader.interface.peekGreedy(1) catch |err| {
                self.failed = err != error.EndOfStream;
                return;
            };
            const n = @min(data.len, self.bytes.len - self.len);
            @memcpy(self.bytes[self.len..][0..n], data[0..n]);
            self.len += n;
            self.overflow = self.overflow or n != data.len;
            reader.interface.toss(data.len);
        }
    }
};

fn discard(io: Io, file: Io.File) void {
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    while (true) {
        const data = reader.interface.peekGreedy(1) catch return;
        reader.interface.toss(data.len);
    }
}

/// Caller owns stdout. Stderr is drained but never exposed to UI or logs.
pub fn run(a: Allocator, io: Io, argv: []const []const u8, cwd: ?[]const u8, env: ?*const std.process.Environ.Map, timeout_ms: u32) ![]u8 {
    if (argv.len == 0 or !std.ascii.endsWithIgnoreCase(argv[0], ".exe")) return error.InvalidExecutable;
    var child = try proc.Child.spawn(a, .{ .argv = argv, .cwd = cwd, .env = env });
    defer child.deinit();
    child.closeStdin();
    var capture: Capture = .{};
    const stdout = try std.Thread.spawn(.{}, Capture.drain, .{ &capture, io, child.stdoutFile() });
    const stderr = std.Thread.spawn(.{}, discard, .{ io, child.stderrFile() }) catch |err| {
        child.terminate();
        stdout.join();
        return err;
    };
    const result = child.waitTimeout(timeout_ms);
    child.terminate();
    stdout.join();
    stderr.join();
    const code = (try result) orelse return error.ManagerTimeout;
    if (code != 0) return error.ManagerFailed;
    if (capture.failed) return error.ManagerOutputFailed;
    if (capture.overflow) return error.ManagerOutputTooLarge;
    return a.dupe(u8, capture.bytes[0..capture.len]);
}
