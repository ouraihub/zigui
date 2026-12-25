// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const c = @import("common.zig");
const M = c.Machine;
fn pick(_: *const c.Context, e: *const c.Event, io: std.Io) M.SelectorTask {
    return io.async(struct {
        fn choose(x: i32) fsm.CallbackError!c.State {
            return if (x == 1) .c else .b;
        }
    }.choose, .{e.one});
}
fn permit(_: *const c.Context, _: *const c.Event) bool {
    return true;
}
fn run(event: c.Event, selector: M.AsyncSelector, guard: ?M.Guard, expected: c.State) !void {
    var d = M.Definition.init(.a);
    const tag = M.tag(&event);
    const clause: ?M.Condition = if (guard) |g| .{ .sync = g } else null;
    try d.select(.a, tag, .{ .task = selector }, clause);
    try d.onEnter(.a, c.countEntry);
    try d.onEnterFrom(.a, tag, c.countFromEntry);
    try d.onExit(.a, c.countExit);
    try d.seal();
    var ctx: c.Context = .{};
    var m = try M.init(&d, &ctx);
    var task = m.fireAsync(t.io, event);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(expected, m.state());
    try t.expectEqual(1, ctx.exits);
    try t.expectEqual(@intFromBool(expected == .a), ctx.entries);
    try t.expectEqual(ctx.entries, ctx.from_entries);
}
const one: c.Event = .{ .one = 1 };
const two: c.Event = .{ .two = .{ .first = 1, .second = 2 } };
const three: c.Event = .{ .three = .{ .first = 1, .second = 2, .third = 3 } };
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamic_Selects_Expected_State" {
    try run(.x, c.asyncB, null, .b);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamic_With_TriggerParameter_Selects_Expected_State" {
    try run(one, c.asyncOne, null, .b);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamic_Permits_Reentry" {
    try run(.x, c.asyncA, null, .a);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamic_Selects_Expected_State_Based_On_DestinationStateSelector_Function" {
    try run(.x, c.asyncByContext, null, .c);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamicIf_With_TriggerParameter_Permits_Transition_When_GuardCondition_Met" {
    try run(one, pick, c.guardOne, .c);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamicIf_With_2_TriggerParameters_Permits_Transition_When_GuardCondition_Met" {
    try run(two, c.asyncTwo, c.guardTwo, .c);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamicIf_With_3_TriggerParameters_Permits_Transition_When_GuardCondition_Met" {
    try run(three, c.asyncThree, c.guardThree, .c);
}
fn reject(_: *const c.Context, e: *const c.Event) bool {
    return switch (e.*) {
        .one => |i| i == 2,
        .two => |p| p.first == 2 and p.second == 3,
        .three => |p| p.first == 2 and p.second == 3 and p.third == 4,
        .x => false,
    };
}
fn denied(event: c.Event) !void {
    var d = M.Definition.init(.a);
    try d.select(.a, M.tag(&event), .{ .task = c.asyncFail }, .{ .sync = reject });
    try d.seal();
    var ctx: c.Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.GuardRejected, m.fire(event));
    try t.expectEqual(.a, m.state());
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamicIf_With_TriggerParameter_Throws_When_GuardCondition_Not_Met" {
    try denied(one);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamicIf_With_2_TriggerParameters_Throws_When_GuardCondition_Not_Met" {
    try denied(two);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamicIf_With_3_TriggerParameters_Throws_When_GuardCondition_Not_Met" {
    try denied(three);
}
test "DynamicAsyncTriggerBehaviourFixture.PermitDynamicIf_Permits_Reentry_When_GuardCondition_Met" {
    try run(.x, c.asyncA, permit, .a);
}
fn completed(ctx: *c.Context, _: *const M.Transition, io: std.Io) M.Task {
    return io.async(struct {
        fn work(context: *c.Context) fsm.CallbackError!void {
            context.completed += 1;
        }
    }.work, .{ctx});
}
fn syncDynamic(mode: enum { plain, entry, exit, both, parameter }) !void {
    var d = M.Definition.init(.a);
    if (mode == .parameter) {
        try d.select(.a, .one, .{ .task = c.asyncOne }, .{ .sync = c.guardOne });
    } else try d.permitDynamicAsync(.a, .x, c.asyncB);
    if (mode == .entry) try d.onEnterAsync(.b, c.asyncEntry);
    if (mode == .exit) try d.onExitAsync(.a, c.asyncExit) else try d.onExit(.a, c.countExit);
    if (mode == .both) {
        try d.onTransitionedAsync(c.asyncTransition);
        try d.onTransitionCompletedAsync(completed);
    } else {
        try d.onTransitioned(c.countTransition);
        try d.onTransitionCompleted(c.countCompleted);
    }
    try d.seal();
    var ctx: c.Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ok, try m.fire(if (mode == .parameter) one else .x));
    try t.expectEqual(.b, m.state());
    try t.expectEqual(1, ctx.exits);
    try t.expectEqual(@intFromBool(mode == .entry), ctx.entries);
    try t.expectEqual(1, ctx.transitioned);
    try t.expectEqual(1, ctx.completed);
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_TransitionsSynchronously_WhenSelectorAlreadyCompleted" {
    try syncDynamic(.plain);
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_RunsAsyncEntryAction_WhenSelectorAlreadyCompleted" {
    try syncDynamic(.entry);
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_RunsAsyncExitAction_WhenSelectorAlreadyCompleted" {
    try syncDynamic(.exit);
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_RunsAsyncTransitionCallbacks_WhenSelectorAlreadyCompleted" {
    try syncDynamic(.both);
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithParameterisedPermitDynamicIfAsync_Transitions_WhenGuardMetAndSelectorCompleted" {
    try syncDynamic(.parameter);
}
const Gate = struct {
    const Machine = fsm.StateMachine(enum { a, b }, enum { x }, Gate, .{});
    release: *std.Io.Event,
    entered: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    delayed_entry: bool,

    fn selector(g: *const Gate, _: *const Machine.Input, io: std.Io) Machine.SelectorTask {
        if (g.delayed_entry) return .{ .any_future = null, .result = .b };
        return io.concurrent(waitSelector, .{ g, io }) catch
            return .{ .any_future = null, .result = error.CallbackFailed };
    }
    fn waitSelector(g: *const Gate, io: std.Io) fsm.CallbackError!Machine.State {
        try g.release.wait(io);
        return .b;
    }
    fn entry(g: *Gate, _: *const Machine.Transition, io: std.Io) Machine.Task {
        return io.concurrent(waitEntry, .{ g, io }) catch
            return .{ .any_future = null, .result = error.CallbackFailed };
    }
    fn waitEntry(g: *Gate, io: std.Io) fsm.CallbackError!void {
        try g.release.wait(io);
        g.entered.set(io);
    }
    fn complete(g: *Gate, _: *const Machine.Transition) void {
        g.done.set(t.io);
    }
};
fn pending(entry: bool) !void {
    const Machine = Gate.Machine;
    var d = Machine.Definition.init(.a);
    try d.permitDynamicAsync(.a, .x, Gate.selector);
    try d.onEnterAsync(.b, Gate.entry);
    try d.onTransitionCompleted(Gate.complete);
    try d.seal();
    var gate: std.Io.Event = .unset;
    var g: Gate = .{ .delayed_entry = entry, .release = &gate };
    var m = try Machine.init(&d, &g);
    var call: Machine.SyncCall = .{};
    const immediate = try call.start(&m, t.io, .x);
    const before = g.done.isSet();
    // The worker has signalled suspension and cannot advance past the closed gate.
    const state_before_release = m.state();
    g.release.set(t.io);
    try t.expectEqual(.ok, try call.finish());
    try t.expect(immediate == null and !before);
    try t.expectEqual(if (entry) Machine.State.b else Machine.State.a, state_before_release);
    try t.expect(g.entered.isSet() and g.done.isSet());
    try t.expectEqual(.b, m.state());
    try t.expectError(error.NoPendingCall, call.finish());
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_TransitionsLater_WhenSelectorStillRunning" {
    try pending(false);
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_FinishesRunningAsyncEntryActionLater_WhenSelectorAlreadyCompleted" {
    try pending(true);
}
fn fail(_: *c.Context, _: *const M.Transition, _: std.Io) M.Task {
    return .{ .any_future = null, .result = error.CallbackFailed };
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_RethrowsSyncEntryActionException_WhenSelectorAlreadyCompleted" {
    var d = M.Definition.init(.a);
    try d.permitDynamicAsync(.a, .x, c.asyncB);
    try d.onEnterAsync(.b, fail);
    try d.seal();
    var ctx: c.Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.CallbackFailed, m.fire(.x));
    try t.expectEqual(.b, m.state());
}
test "DynamicAsyncTriggerBehaviourFixture.SyncFire_WithPermitDynamicAsync_DoesNotSwallowSelectorFaults" {
    var d = M.Definition.init(.a);
    try d.permitDynamicAsync(.a, .x, c.asyncFail);
    try d.seal();
    var ctx: c.Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.CallbackFailed, m.fire(.x));
    try t.expectEqual(.a, m.state());
}
test "DynamicAsyncTriggerBehaviourFixture.FireAsync_WithPermitDynamicAsync_StillTransitions" {
    try run(.x, c.asyncB, null, .b);
}
