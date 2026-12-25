//! Integration consumer: neither package imports the other.
const std = @import("std");
const t = std.testing;
const base = @import("zigui_base");
const fsm = @import("zigui_stateless");
const Reply = struct { value: i32, worker: std.Thread.Id };
const Outcome = base.CancelToken.Error!Reply;
const Event = union(enum) { loaded: i32, failed };
const Machine = fsm.StateMachine(enum { loading, ready, failed }, Event, Host, .{});
const Tasks = base.HostTasks(Host, i32, Outcome, 1);
const Host = struct {
    machine: *Machine = undefined,
    tasks: *Tasks = undefined,
    changed_on: ?std.Thread.Id = null,
    worker: ?std.Thread.Id = null,
    amount: i32 = 0,
    err: ?fsm.FireError = null,
    reentrant: bool = false,

    fn loaded(h: *Host, tr: *const Machine.Transition) void {
        h.changed_on = std.Thread.getCurrentId();
        h.amount = tr.event.loaded;
    }
    fn complete(h: *Host, result: Outcome) void {
        const input: Event = if (result) |reply| blk: {
            h.worker = reply.worker;
            break :blk .{ .loaded = reply.value };
        } else |_| .failed;
        _ = h.machine.fire(input) catch |err| {
            h.err = err;
            return;
        };
        _ = h.tasks.drain() catch |err| {
            h.reentrant = err == error.Reentrant;
            return;
        };
    }
};
fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permit(.loading, .loaded, .ready);
    try d.permit(.loading, .failed, .failed);
    try d.onEnter(.ready, Host.loaded);
}
fn work(io: std.Io, value: i32, token: *const base.CancelToken) Outcome {
    try token.check(io);
    return .{ .value = value * 2, .worker = std.Thread.getCurrentId() };
}
fn wake(ptr: *anyopaque) void {
    const event: *std.Io.Event = @ptrCast(@alignCast(ptr));
    event.set(t.io);
}

test "worker posts a value; the owner drains it and alone transitions the machine" {
    var pool: base.TaskPool = undefined;
    try pool.init(t.allocator, t.io, 1, 2);
    defer pool.deinit();
    var host: Host = .{};
    const rules = Machine.define(.loading, configure);
    var m = try Machine.init(&rules, &host);
    host.machine = &m;
    var event: std.Io.Event = .unset;
    var tasks: Tasks = undefined;
    tasks.init(&pool, &host, .{ .ptr = &event, .wakeFn = wake }, null);
    defer tasks.deinit();
    host.tasks = &tasks;
    const owner = std.Thread.getCurrentId();
    _ = try tasks.run(21, work, Host.complete);
    try event.waitTimeout(t.io, .{
        .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
    });
    try t.expectEqual(.loading, m.state());
    try t.expectEqual(1, try tasks.drain());
    if (host.err) |err| return err;
    try t.expect(host.reentrant);
    try t.expect(owner != host.worker.?);
    try t.expectEqual(owner, host.changed_on.?);
    try t.expectEqual(.ready, m.state());
    try t.expectEqual(42, host.amount);
    try t.expectEqual(0, try tasks.drain());
}
