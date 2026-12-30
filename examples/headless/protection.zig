//! Only a synthetic binary value and an isolated directory are used here.
const std = @import("std");
const base = @import("zigui_base");
const secrets = @import("zigui_secrets");
const t = std.testing;

fn readCredential(dir: std.Io.Dir, scope: []const u8) !secrets.Owned {
    const lock = try base.file_lock.acquire(t.io, dir, "sample.lock");
    defer lock.close(t.io);
    var buffer: [4096]u8 = undefined;
    const bytes = try dir.readFile(t.io, "sample.bin", &buffer);
    return secrets.open(bytes, scope);
}

test "a denied credential read releases the lock and logs only a failure code" {
    const marker = "synthetic-test-value";
    if (comptime @import("builtin").os.tag != .windows) {
        try t.expectError(error.Unsupported, secrets.seal(marker, "example"));
        return;
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var sealed = try secrets.seal(marker, "example");
    defer sealed.deinit();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sample.bin", .data = sealed.bytes });
    var logs = base.MemorySink.init(t.allocator, t.io);
    defer logs.deinit();
    const io = t.io;
    var span = base.Span.start(
        .{ .sink = logs.sink(), .min_level = .err },
        base.log.ioMonotonicClock(&io),
        @fromBackingInt(42),
    );
    if (readCredential(tmp.dir, "other")) |value| {
        var unexpected = value;
        unexpected.deinit();
        return error.WrongPurposeAccepted;
    } else |err| switch (err) {
        error.ProtectionFailed => span.finish("example.vault.open", .{
            .failure = .unauthorized,
        }, .{}),
        else => return err,
    }
    try t.expectEqual(1, logs.lines.items.len);
    const log = logs.lines.items[0];
    try t.expect(std.mem.find(u8, log, "E0005") != null);
    try t.expect(std.mem.find(u8, log, marker) == null);
    try t.expect(std.mem.find(u8, log, "sample.bin") == null);
    var opened = try readCredential(tmp.dir, "example");
    defer opened.deinit();
    try t.expect(std.mem.eql(u8, opened.bytes, marker));
}
