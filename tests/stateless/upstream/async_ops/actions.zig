// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
//! Action dispatch, trigger filtering, guards, observers, and activation.
const std = @import("std");
const t = std.testing;
const Io = std.Io;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c };
const Event = enum { x, y, z };
const M = fsm.StateMachine(State, Event, Context, .{ .check_reachability = false });
const Definition = M.Definition;

const Context = struct {
    state: State = .b,
    writes: usize = 0,
    sync_calls: usize = 0,
    async_calls: usize = 0,
    event: ?Event = null,
    reason: ?fsm.FireResult = null,
    allowed: bool = true,
    rejection: ?M.Diagnostics = null,

    fn get(ctx: *const Context) State {
        return ctx.state;
    }

    fn set(ctx: *Context, state: State) void {
        ctx.state = state;
        ctx.writes += 1;
    }

    fn sync(ctx: *Context, _: *const M.Transition) void {
        ctx.sync_calls += 1;
    }

    fn work(ctx: *Context) fsm.CallbackError!void {
        ctx.async_calls += 1;
    }

    fn lifecycle(ctx: *Context, io: Io) M.Task {
        return io.async(work, .{ctx});
    }

    fn action(ctx: *Context, _: *const M.Transition, io: Io) M.Task {
        return ctx.lifecycle(io);
    }

    fn check(ctx: *const Context) fsm.CallbackError!bool {
        return ctx.allowed;
    }

    fn guard(ctx: *const Context, _: *const Event, io: Io) M.GuardTask {
        return io.async(check, .{ctx});
    }

    fn syncGuard(ctx: *const Context, _: *const Event) bool {
        return ctx.allowed;
    }

    fn record(ctx: *Context, event: Event, reason: fsm.FireResult) fsm.CallbackError!void {
        ctx.event = event;
        ctx.reason = reason;
        ctx.async_calls += 1;
    }

    fn unhandled(ctx: *Context, event: *const Event, reason: fsm.FireResult, io: Io) M.Task {
        return io.async(record, .{ ctx, event.*, reason });
    }

    fn unhandledWithoutReason(ctx: *Context, _: *const Event, _: fsm.FireResult, io: Io) M.Task {
        return ctx.lifecycle(io);
    }
};

// DIFF: Zig borrows the machine until await; the write count cannot be read before then.
test "AsyncActionsFixture.StateMutatorShouldBeCalledOnlyOnce" {
    var d = Definition.init(.b);
    try d.permit(.b, .x, .c);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.initWithAccessors(&d, &ctx, .{ .get = Context.get, .set = Context.set });
    var task = m.fireAsync(t.io, .x);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(.c, ctx.state);
    try t.expectEqual(1, ctx.writes);
}

const Hook = enum {
    entry,
    guarded_entry,
    exit,
    internal,
    transitioned,
    completed,
    mixed_transitioned,
    mixed_completed,
    entry_from_x,
};

fn checkAction(hook: Hook, mode: enum { sync, task }, event: Event) !void {
    var d = Definition.init(.a);
    switch (hook) {
        .internal => try d.internalAsync(.a, .x, Context.action),
        .guarded_entry => try d.permitIfAsync(.a, .x, .b, Context.guard),
        else => try d.permit(.a, .x, .b),
    }
    switch (hook) {
        .entry, .guarded_entry => try d.onEnterAsync(.b, Context.action),
        .exit => try d.onExitAsync(.a, Context.action),
        .internal => {},
        .transitioned, .mixed_transitioned => {
            if (hook == .mixed_transitioned) try d.onTransitioned(Context.sync);
            try d.onTransitionedAsync(Context.action);
        },
        .completed, .mixed_completed => {
            if (hook == .mixed_completed) try d.onTransitionCompleted(Context.sync);
            try d.onTransitionCompletedAsync(Context.action);
        },
        .entry_from_x => {
            try d.permit(.a, .y, .b);
            try d.onEnterFromAsync(.b, .x, Context.action);
        },
    }
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    const matches = hook != .entry_from_x or event == .x;
    if (mode == .sync and matches) {
        try t.expectError(error.AsyncRequired, m.fire(event));
        try t.expectEqual(0, ctx.async_calls);
        try t.expectEqual(0, ctx.sync_calls);
        return;
    }
    const result = if (mode == .sync) try m.fire(event) else blk: {
        var task = m.fireAsync(t.io, event);
        break :blk try task.await(t.io);
    };
    const internal = hook == .internal;
    try t.expectEqual(if (internal) fsm.FireResult.internal else .ok, result);
    try t.expectEqual(if (internal) State.a else .b, m.state());
    try t.expectEqual(@intFromBool(matches), ctx.async_calls);
    const mixed = hook == .mixed_transitioned or hook == .mixed_completed;
    try t.expectEqual(@intFromBool(mixed), ctx.sync_calls);
}

test "AsyncActionsFixture.CanFireAsyncEntryAction" {
    try checkAction(.entry, .task, .x);
}

test "AsyncActionsFixture.CanFireAsyncEntryActionPermitIfAsync" {
    try checkAction(.guarded_entry, .task, .x);
}

test "AsyncActionsFixture.WhenSyncFireAsyncEntryAction" {
    try checkAction(.entry, .sync, .x);
}

test "AsyncActionsFixture.CanFireAsyncExitAction" {
    try checkAction(.exit, .task, .x);
}

test "AsyncActionsFixture.WhenSyncFireAsyncExitAction" {
    try checkAction(.exit, .sync, .x);
}

test "AsyncActionsFixture.CanFireInternalAsyncAction" {
    try checkAction(.internal, .task, .x);
}

test "AsyncActionsFixture.WhenSyncFireInternalAsyncAction" {
    try checkAction(.internal, .sync, .x);
}

test "AsyncActionsFixture.CanInvokeOnTransitionedAsyncAction" {
    try checkAction(.transitioned, .task, .x);
}

test "AsyncActionsFixture.CanInvokeOnTransitionCompletedAsyncAction" {
    try checkAction(.completed, .task, .x);
}

test "AsyncActionsFixture.WillInvokeSyncOnTransitionedIfRegisteredAlongWithAsyncAction" {
    try checkAction(.mixed_transitioned, .task, .x);
}

test "AsyncActionsFixture.WillInvokeSyncOnTransitionCompletedIfRegisteredAlongWithAsyncAction" {
    try checkAction(.mixed_completed, .task, .x);
}

test "AsyncActionsFixture.WhenSyncFireAsyncOnTransitionedAction" {
    try checkAction(.transitioned, .sync, .x);
}

test "AsyncActionsFixture.WhenSyncFireAsyncOnTransitionCompletedAction" {
    try checkAction(.completed, .sync, .x);
}

test "AsyncActionsFixture.OnEntryFromAsync_WhenTriggeredSynchronously_Throws" {
    try checkAction(.entry_from_x, .sync, .x);
}

test "AsyncActionsFixture.OnEntryFromAsync_WhenTriggered_InvokesAction" {
    try checkAction(.entry_from_x, .task, .x);
}

test "AsyncActionsFixture.OnEntryFromAsync_WhenEnteringByAnotherTriggerSynchronously_DoesNotThrow" {
    try checkAction(.entry_from_x, .sync, .y);
}

test "AsyncActionsFixture.OnEntryFromAsync_WhenEnteringByAnotherTrigger_InvokesAction" {
    try checkAction(.entry_from_x, .task, .y);
}

fn checkUnhandled(d: *Definition, event: Event, expected: fsm.FireResult) !void {
    try d.onUnhandledTriggerAsync(Context.unhandled);
    try d.seal();
    var ctx: Context = .{ .allowed = false };
    var m = try M.init(d, &ctx);
    const initial = m.state();
    var task = m.fireAsync(t.io, event);
    try t.expectEqual(expected, try task.await(t.io));
    try t.expectEqual(initial, m.state());
    try t.expectEqual(1, ctx.async_calls);
    try t.expectEqual(event, ctx.event.?);
    try t.expectEqual(expected, ctx.reason.?);
}

test "AsyncActionsFixture.CanInvokeOnUnhandledTriggerAsyncAction" {
    var d = Definition.init(.a);
    try d.permit(.a, .x, .b);
    try checkUnhandled(&d, .z, .not_permitted);
}

fn detailed(ctx: *Context, _: *const Event, r: *const M.Diagnostics, io: Io) M.Task {
    return io.async(struct {
        fn save(c: *Context, report: *const M.Diagnostics) fsm.CallbackError!void {
            c.rejection = report.*;
        }
    }.save, .{ ctx, r });
}
fn rejected(condition: M.Condition, desc: []const u8, inherited: bool, custom: bool) !void {
    const initial: State = if (inherited) .b else .a;
    var d = Definition.init(initial);
    const clauses = [_]M.GuardClause{.{ .condition = condition, .description = desc }};
    try d.permitAll(.a, .x, .c, &clauses);
    if (inherited) try d.substateOf(.b, .a);
    if (custom) try d.onUnhandledDetailedAsync(detailed);
    try d.seal();
    var ctx: Context = .{ .allowed = false };
    var m = try M.init(&d, &ctx);
    var task = m.fireAsync(t.io, .x);
    if (custom) {
        try t.expectEqual(.guard_rejected, try task.await(t.io));
    } else try t.expectError(error.GuardRejected, task.await(t.io));
    const report = if (custom) &ctx.rejection.? else m.lastRejection().?;
    try t.expectEqual(initial, report.source);
    try t.expectEqual(.a, report.declared_in.?);
    try t.expectEqual(.x, report.trigger);
    try t.expectEqual(1, report.unmet().?.len);
    try t.expectEqualStrings(desc, report.unmet().?[0]);
    try t.expectEqual(initial, m.state());
}
test "AsyncActionsFixture.CanInvokeOnUnhandledTriggerAsyncActionWithUnmetGuardDescriptions" {
    try rejected(.{ .task = Context.guard }, "Guard failed", false, true);
}
test "AsyncActionsFixture.OnUnhandledTriggerAsync_ReceivesUnmetGuardDescriptions_WhenSyncGuardFails" {
    try rejected(.{ .sync = Context.syncGuard }, "Sync guard failed", false, true);
}
test "AsyncActionsFixture.OnUnhandledTriggerAsync_ReceivesUnmetGuardDescriptions_FromSuperstate" {
    try rejected(.{ .task = Context.guard }, "Superstate guard failed", true, true);
}
test "AsyncActionsFixture.FireAsyncThrowsGuardDescriptionsWhenGuardFails" {
    try rejected(.{ .task = Context.guard }, "Guard failed", false, false);
}

fn syncUnhandled(observer: M.AsyncObserver) !void {
    var d = Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.onUnhandledTriggerAsync(observer);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.AsyncRequired, m.fire(.z));
    try t.expectEqual(0, ctx.async_calls);
}

// DIFF: Zig has one observer signature; the callback ignores the extra reason argument.
test "AsyncActionsFixture.WhenSyncFireOnUnhandledTriggerAsyncTask" {
    try syncUnhandled(Context.unhandledWithoutReason);
}

test "AsyncActionsFixture.WhenSyncFireOnUnhandledTriggerAsyncAction" {
    try syncUnhandled(Context.unhandled);
}

test "AsyncActionsFixture.WhenActivateAsync" {
    var d = Definition.init(.a);
    try d.onActivateAsync(.a, Context.lifecycle);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    var task = m.activateAsync(t.io);
    try task.await(t.io);
    try t.expectEqual(1, ctx.async_calls);
}

test "AsyncActionsFixture.WhenDeactivateAsync" {
    var d = Definition.init(.a);
    try d.onDeactivateAsync(.a, Context.lifecycle);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    var activate = m.activateAsync(t.io);
    try activate.await(t.io);
    try t.expectEqual(0, ctx.async_calls);
    var deactivate = m.deactivateAsync(t.io);
    try deactivate.await(t.io);
    try t.expectEqual(1, ctx.async_calls);
}

test "AsyncActionsFixture.WhenSyncActivateAsyncOnActivateAction" {
    var d = Definition.init(.a);
    try d.onActivateAsync(.a, Context.lifecycle);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.AsyncRequired, m.activate());
    try t.expectEqual(0, ctx.async_calls);
}

test "AsyncActionsFixture.WhenSyncDeactivateAsyncOnDeactivateAction" {
    var d = Definition.init(.a);
    try d.onDeactivateAsync(.a, Context.lifecycle);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try m.activate();
    try t.expectError(error.AsyncRequired, m.deactivate());
    try t.expectEqual(0, ctx.async_calls);
}
