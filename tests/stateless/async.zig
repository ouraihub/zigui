const std = @import("std");
const Io = std.Io;
const fsm = @import("zigui_stateless");
const t = std.testing;
const State = enum { ready, running, done };
const Event = enum { start, retry, finish, missing, audit };
const M = fsm.StateMachine(State, Event, Context, .{});
const Context = struct {
    allowed: bool = true,
    cancel: bool = false,
    fail: bool = false,
    actions: usize = 0,
    completed: usize = 0,
    reasons: ?fsm.FireResult = null,
    machine: *M = undefined,
};
fn check(ctx: *const Context, io: Io) fsm.CallbackError!bool {
    try io.sleep(.fromMilliseconds(1), .awake);
    if (ctx.cancel) return error.Canceled;
    return ctx.allowed;
}
fn guard(ctx: *const Context, _: *const Event, io: Io) M.GuardTask {
    return io.async(check, .{ ctx, io });
}
fn choose(_: *const Context, _: *const Event, io: Io) M.SelectorTask {
    return io.async(struct {
        fn run(scheduler: Io) fsm.CallbackError!State {
            try scheduler.checkCancel();
            return .done;
        }
    }.run, .{io});
}
fn onEnter(ctx: *Context, _: *const M.Transition, io: Io) M.Task {
    return io.async(struct {
        fn run(c: *Context) fsm.CallbackError!void {
            c.actions += 1;
            const result = c.machine.fire(.audit) catch return error.CallbackFailed;
            if (result != .queued or c.fail) return error.CallbackFailed;
        }
    }.run, .{ctx});
}
fn audit(ctx: *Context, _: *const M.Transition, io: Io) M.Task {
    return io.async(struct {
        fn run(c: *Context) fsm.CallbackError!void {
            if (c.completed != c.actions) return error.CallbackFailed;
            c.actions += 100;
        }
    }.run, .{ctx});
}
fn completed(ctx: *Context, _: *const M.Transition) void {
    ctx.completed += 1;
}
fn unhandled(ctx: *Context, _: *const Event, reason: fsm.FireResult, io: Io) M.Task {
    return io.async(struct {
        fn run(c: *Context, r: fsm.FireResult) fsm.CallbackError!void {
            c.reasons = r;
        }
    }.run, .{ ctx, reason });
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permitIfAsync(.ready, .start, .running, guard);
    try d.permitReentryIfAsync(.running, .retry, guard);
    try d.permitDynamicAsync(.running, .finish, choose);
    try d.onEnterAsync(.running, onEnter);
    try d.internalAsync(.running, .audit, audit);
    try d.onTransitionCompleted(completed);
    try d.onUnhandledTriggerAsync(unhandled);
}
const rules = M.define(.ready, configure);

test "async guard queries agree with dispatch and distinguish cancellation from rejection" {
    var ctx: Context = .{ .allowed = false };
    var m = try M.init(&rules, &ctx);
    ctx.machine = &m;
    try t.expectError(error.AsyncRequired, m.canFire(.start));
    try t.expectError(error.AsyncRequired, m.fire(.start));
    try t.expectEqual(.ready, m.state());
    var can = m.canFireAsync(t.io, .start);
    try t.expect(!try can.await(t.io));
    var denied = m.tryFireAsync(t.io, .start);
    try t.expectEqual(.guard_rejected, try denied.await(t.io));
    try t.expectEqual(.guard_rejected, ctx.reasons.?);
    ctx.cancel = true;
    var canceled = m.fireAsync(t.io, .start);
    try t.expectError(error.Canceled, canceled.await(t.io));
    try t.expectEqual(.ready, m.state());
    ctx.allowed = true;
    ctx.cancel = false;
    var buf: [5]Event = undefined;
    var list = m.permittedTriggersAsync(t.io, &buf);
    try t.expectEqualSlices(Event, &.{.start}, try list.await(t.io));
    var start = m.fireAsync(t.io, .start);
    try t.expectEqual(.ok, try start.await(t.io));
    try t.expectEqual(101, ctx.actions);
    try t.expectEqual(1, ctx.completed);
    var finish = m.fireAsync(t.io, .finish);
    try t.expectEqual(.ok, try finish.await(t.io));
    try t.expectEqual(.done, m.state());
    var unknown = m.fireAsync(t.io, .missing);
    try t.expectEqual(.not_permitted, try unknown.await(t.io));
    try t.expectEqual(.not_permitted, ctx.reasons.?);
}

test "failed asynchronous entry retains committed state, skips completion and clears FIFO" {
    var ctx: Context = .{ .fail = true };
    var m = try M.init(&rules, &ctx);
    ctx.machine = &m;
    var start = m.fireAsync(t.io, .start);
    try t.expectError(error.CallbackFailed, start.await(t.io));
    try t.expectEqual(.running, m.state());
    try t.expectEqual(0, ctx.completed);
    try t.expectEqual(1, ctx.actions);
    ctx.fail = false;
    ctx.actions = 0;
    var retry = m.fireAsync(t.io, .retry);
    try t.expectEqual(.ok, try retry.await(t.io));
    try t.expectEqual(101, ctx.actions);
    try t.expectEqual(1, ctx.completed);
}
