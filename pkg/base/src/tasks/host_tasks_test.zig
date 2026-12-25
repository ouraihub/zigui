const std = @import("std");
const t = std.testing;
const base = @import("../root.zig");
const Io = std.Io;
const Outcome = error{ Canceled, Timeout, Failed }!usize;
const Input = struct {
    value: usize,
    started: ?*Io.Event = null,
    release: ?*Io.Event = null,
    fail: bool = false,
};
const Host = struct {
    seen: [8]usize = undefined,
    count: usize = 0,
    failures: usize = 0,
    canceled: usize = 0,
    discarded: usize = 0,
    woke: Io.Event = .unset,

    fn wake(ptr: *anyopaque) void {
        const h: *Host = @ptrCast(@alignCast(ptr));
        h.woke.set(t.io);
    }
    fn waker(h: *Host) base.Waker {
        return .{ .ptr = h, .wakeFn = wake };
    }
    fn complete(h: *Host, outcome: Outcome) void {
        const value = outcome catch |err| {
            if (err == error.Canceled) h.canceled += 1 else h.failures += 1;
            return;
        };
        h.seen[h.count] = value;
        h.count += 1;
    }
    fn discard(h: *Host, outcome: Outcome) void {
        h.discarded += 1;
        _ = outcome catch |err| {
            if (err == error.Canceled) h.canceled += 1;
            return;
        };
    }
};
const Tasks = base.HostTasks(Host, Input, Outcome, 2);
fn work(io: Io, in: Input, token: *const base.CancelToken) Outcome {
    if (in.started) |event| event.set(io);
    if (in.release) |event| event.waitUncancelable(io);
    try token.check(io);
    if (in.fail) return error.Failed;
    return in.value;
}
fn wait(event: *Io.Event) !void {
    try event.waitTimeout(t.io, .{
        .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
    });
}

test "HostTasks reserves completions, drops stale results and protects reused tickets" {
    var pool: base.TaskPool = undefined;
    try pool.init(t.allocator, t.io, 2, 4);
    defer pool.deinit();
    var host: Host = .{};
    var tasks: Tasks = undefined;
    tasks.init(&pool, &host, host.waker(), Host.discard);
    defer tasks.deinit();
    var started: Io.Event = .unset;
    var release: Io.Event = .unset;
    defer release.set(t.io);
    const old = try tasks.runLatest(.{
        .value = 11,
        .started = &started,
        .release = &release,
    }, work, Host.complete);
    try wait(&started);
    _ = try tasks.runLatest(.{ .value = 22 }, work, Host.complete);
    try wait(&host.woke);
    try t.expectError(error.Full, tasks.runLatest(.{ .value = 33 }, work, Host.complete));
    try t.expectEqual(0, host.count);
    try t.expectEqual(1, try tasks.drain());
    try t.expectEqualSlices(usize, &.{22}, host.seen[0..host.count]);
    host.woke.reset();
    release.set(t.io);
    try wait(&host.woke);
    try t.expectEqual(1, try tasks.drain());
    try t.expectEqual(1, host.discarded);
    host.woke.reset();
    _ = try tasks.run(.{ .value = 44 }, work, Host.complete);
    try t.expect(!try tasks.cancel(old));
    try wait(&host.woke);
    _ = try tasks.drain();
    try t.expectEqualSlices(usize, &.{ 22, 44 }, host.seen[0..host.count]);
}

test "HostTasks cancellation and work failure are distinct completions" {
    var pool: base.TaskPool = undefined;
    try pool.init(t.allocator, t.io, 1, 2);
    defer pool.deinit();
    var host: Host = .{};
    var tasks: Tasks = undefined;
    tasks.init(&pool, &host, host.waker(), Host.discard);
    defer tasks.deinit();
    var gate: Io.Event = .unset;
    defer gate.set(t.io);
    const ticket = try tasks.run(.{ .value = 1, .release = &gate }, work, Host.complete);
    try t.expect(try tasks.cancel(ticket));
    gate.set(t.io);
    try wait(&host.woke);
    _ = try tasks.drain();
    try t.expectEqual(1, host.canceled);
    host.woke.reset();
    _ = try tasks.run(.{ .value = 2, .fail = true }, work, Host.complete);
    try wait(&host.woke);
    _ = try tasks.drain();
    try t.expectEqual(1, host.failures);
    try t.expectEqual(0, host.count);
}

test "HostTasks closes only its group and disposes every admitted result exactly once" {
    var pool: base.TaskPool = undefined;
    try pool.init(t.allocator, t.io, 1, 2);
    defer pool.deinit();
    var host: Host = .{};
    var gate: Io.Event = .unset;
    var tasks: Tasks = undefined;
    tasks.init(&pool, &host, host.waker(), Host.discard);
    {
        defer tasks.deinit();
        defer gate.set(t.io);
        _ = try tasks.run(.{ .value = 1 }, work, Host.complete);
        try wait(&host.woke);
        _ = try tasks.run(.{ .value = 2, .release = &gate }, work, Host.complete);
        tasks.close();
        try t.expectError(error.Closed, tasks.run(.{ .value = 3 }, work, Host.complete));
    }
    try t.expectEqual(0, host.count);
    try t.expectEqual(2, host.discarded);
    try t.expectEqual(1, host.canceled);
    host.woke.reset();
    tasks.init(&pool, &host, host.waker(), Host.discard);
    defer tasks.deinit();
    _ = try tasks.run(.{ .value = 4 }, work, Host.complete);
    try wait(&host.woke);
    _ = try tasks.drain();
    try t.expectEqualSlices(usize, &.{4}, host.seen[0..host.count]);
    pool.close();
    try t.expectError(error.Closed, tasks.run(.{ .value = 5 }, work, Host.complete));
}

test "HostTasks rejects attempts to drain or submit from another thread" {
    const Probe = struct {
        tasks: *Tasks,
        rejected: usize = 0,
        fn attempt(p: *@This()) void {
            _ = p.tasks.drain() catch |err| blk: {
                if (err == error.WrongThread) p.rejected += 1;
                break :blk 0;
            };
            _ = p.tasks.run(.{ .value = 9 }, work, Host.complete) catch |err| {
                if (err == error.WrongThread) p.rejected += 1;
                return;
            };
        }
    };
    var pool: base.TaskPool = undefined;
    try pool.init(t.allocator, t.io, 1, 1);
    defer pool.deinit();
    var host: Host = .{};
    var tasks: Tasks = undefined;
    tasks.init(&pool, &host, null, Host.discard);
    defer tasks.deinit();
    var p: Probe = .{ .tasks = &tasks };
    const thread = try std.Thread.spawn(.{}, Probe.attempt, .{&p});
    thread.join();
    try t.expectEqual(2, p.rejected);
    try t.expectEqual(0, try tasks.drain());
}
