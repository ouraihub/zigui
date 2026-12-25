// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const sync = @import("transition.zig");
test "AsyncTransitionTests.GivenTriggerHandledOnSuperStateAndSubState_WhenTriggerFiredAsync_ThenShouldUseSubstateTransitionAsync" {
    try sync.substate(true, null);
}
test "AsyncTransitionTests.GivenTriggerHandledOnSuperStateAndSubState_WhenSubstateTransitionGuardBlocked_ThenShouldUseSuperstateTransitionAsync" {
    try sync.substate(true, false);
}
test "AsyncTransitionTests.GivenTriggerHandledOnSuperStateAndSubState_WhenSubstateTransitionGuardIsOpen_ThenShouldUseSubstateTransitionAsync" {
    try sync.substate(true, true);
}
test "AsyncTransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsedAsync#1" {
    try sync.layered(true, .{ false, false, true }, .grandchild_target);
}
test "AsyncTransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsedAsync#2" {
    try sync.layered(true, .{ false, true, false }, .child_target);
}
test "AsyncTransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsedAsync#3" {
    try sync.layered(true, .{ false, true, true }, .grandchild_target);
}
test "AsyncTransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsedAsync#4" {
    try sync.layered(true, .{ true, false, false }, .parent_target);
}
test "AsyncTransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsedAsync#5" {
    try sync.layered(true, .{ true, false, true }, .grandchild_target);
}
test "AsyncTransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsedAsync#6" {
    try sync.layered(true, .{ true, true, false }, .child_target);
}
test "AsyncTransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsedAsync#7" {
    try sync.layered(true, .{ true, true, true }, .grandchild_target);
}

const Ctx = struct { local: bool, deferred: bool, reason: ?fsm.FireResult = null };
const State = enum { a, b, c, d };
const E = enum { x };
const M = fsm.StateMachine(State, E, Ctx, .{ .check_reachability = false });
fn guard(c: *const Ctx, _: *const E) bool {
    return c.local;
}
fn evaluate(c: *const Ctx) fsm.CallbackError!bool {
    return c.deferred;
}
fn later(c: *const Ctx, _: *const E, io: std.Io) M.GuardTask {
    return io.async(evaluate, .{c});
}
fn reject(c: *Ctx, _: *const E, report: *const M.Diagnostics, io: std.Io) M.Task {
    return io.async(struct {
        fn run(ctx: *Ctx, r: *const M.Diagnostics) fsm.CallbackError!void {
            const labels = r.unmet() orelse return error.CallbackFailed;
            if (labels.len != 2 or !std.mem.eql(u8, labels[0], "sync path closed") or
                !std.mem.eql(u8, labels[1], "async path closed")) return error.CallbackFailed;
            ctx.reason = .guard_rejected;
        }
    }.run, .{ c, report });
}
fn mixed(local: bool, deferred: bool, expected: State) !void {
    var d = M.Definition.init(.a);
    // Async is deliberately registered first: evaluation and priority are by handler group.
    try d.permitAll(.a, .x, .c, &.{.{
        .condition = .{ .task = later },
        .description = "async path closed",
    }});
    try d.permitAll(.a, .x, .b, &.{.{
        .condition = .{ .sync = guard },
        .description = "sync path closed",
    }});
    try d.onUnhandledDetailedAsync(reject);
    try d.seal();
    var ctx: Ctx = .{ .local = local, .deferred = deferred };
    var m = try M.init(&d, &ctx);
    var task = m.fireAsync(t.io, .x);
    const result = try task.await(t.io);
    if (expected == .a) {
        try t.expectEqual(.guard_rejected, result);
        try t.expectEqual(.guard_rejected, ctx.reason.?);
    } else try t.expectEqual(.ok, result);
    try t.expectEqual(expected, m.state());
}
test "AsyncTransitionTests.FireAsync_UsesOpenAsyncHandler_WhenSyncHandlerGuardFails" {
    try mixed(false, true, .c);
}
test "AsyncTransitionTests.FireAsync_UsesOpenSyncHandler_WhenAsyncHandlerGuardFails" {
    try mixed(true, false, .b);
}
test "AsyncTransitionTests.FireAsync_OpenLocalAsyncHandler_TakesPrecedenceOverSuperstate_WhenLocalSyncHandlerGuardFails" {
    var d = M.Definition.init(.b);
    try d.substateOf(.b, .a);
    try d.permit(.a, .x, .d);
    try d.permitIf(.b, .x, .a, guard);
    try d.permitIfAsync(.b, .x, .c, later);
    try d.seal();
    var ctx: Ctx = .{ .local = false, .deferred = true };
    var m = try M.init(&d, &ctx);
    var task = m.fireAsync(t.io, .x);
    _ = try task.await(t.io);
    try t.expectEqual(.c, m.state());
}
test "AsyncTransitionTests.FireAsync_UsesSyncHandler_WhenSyncAndAsyncHandlersAreBothOpen" {
    try mixed(true, true, .b);
}
test "AsyncTransitionTests.FireAsync_Throws_WhenTwoSyncHandlersAreOpen_EvenWithAsyncHandlerPresent" {
    var d = M.Definition.init(.a);
    try d.permitIf(.a, .x, .b, guard);
    try d.permitIf(.a, .x, .c, guard);
    try d.permitIfAsync(.a, .x, .d, later);
    try d.seal();
    var ctx: Ctx = .{ .local = true, .deferred = false };
    var m = try M.init(&d, &ctx);
    var task = m.fireAsync(t.io, .x);
    try t.expectError(error.AmbiguousTransition, task.await(t.io));
    try t.expectEqual(.a, m.state());
}
test "AsyncTransitionTests.FireAsync_ReportsUnmetGuardDescriptionsFromSyncAndAsyncHandlers_WhenAllGuardsFail" {
    try mixed(false, false, .a);
}
