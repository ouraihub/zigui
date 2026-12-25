// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const t = @import("std").testing;
const fsm = @import("zigui_stateless");
const State = enum { parent, child, grandchild, parent_target, child_target, grandchild_target };
const Event = enum { go };
const Context = struct {
    flags: [3]bool = @splat(false),
    hits: usize = 0,
    reentry: ?bool = null,
};
const M = fsm.StateMachine(State, Event, Context, .{ .check_reachability = false });
fn flag(comptime i: usize) M.Guard {
    return struct {
        fn check(ctx: *const Context, _: *const Event) bool {
            return ctx.flags[i];
        }
    }.check;
}
fn send(m: *M, asynchronous: bool) !void {
    if (asynchronous) {
        var task = m.fireAsync(t.io, .go);
        _ = try task.await(t.io);
    } else _ = try m.fire(.go);
}
pub fn substate(asynchronous: bool, guard: ?bool) !void {
    var d = M.Definition.init(if (guard == null) .parent else .child);
    try d.substateOf(.child, .parent);
    if (guard != null) {
        try d.permit(.parent, .go, .parent_target);
        try d.permitIf(.child, .go, .child_target, flag(0));
    } else {
        try d.permit(.parent, .go, .child);
        try d.permit(.child, .go, .child_target);
    }
    try d.seal();
    var ctx: Context = .{ .flags = .{ guard orelse true, false, false } };
    var m = try M.init(&d, &ctx);
    if (guard == null) {
        try send(&m, asynchronous);
        try t.expectEqual(.child, m.state());
    }
    try send(&m, asynchronous);
    const expected: State = if (guard orelse true) .child_target else .parent_target;
    try t.expectEqual(expected, m.state());
}
pub fn layered(asynchronous: bool, flags: [3]bool, expected: State) !void {
    var d = M.Definition.init(.grandchild);
    try d.substateOf(.child, .parent);
    try d.substateOf(.grandchild, .child);
    try d.permitIf(.parent, .go, .parent_target, flag(0));
    try d.permitIf(.child, .go, .child_target, flag(1));
    try d.permitIf(.grandchild, .go, .grandchild_target, flag(2));
    try d.seal();
    var ctx: Context = .{ .flags = flags };
    var m = try M.init(&d, &ctx);
    try send(&m, asynchronous);
    try t.expectEqual(expected, m.state());
}
fn inspect(ctx: *Context, tr: *const M.Transition) void {
    ctx.reentry = tr.isReentry();
}
fn checkReentry(same: bool) !void {
    var d = M.Definition.init(.parent);
    if (same) try d.permitReentry(.parent, .go) else try d.permit(.parent, .go, .child);
    try d.onTransitioned(inspect);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.go);
    try t.expectEqual(same, ctx.reentry.?);
}
test "TransitionTests.IsReentry_ShouldBeTrue_WhenSourceAndDestinationAreEqual" {
    try checkReentry(true);
}
test "TransitionTests.IsReentry_ShouldBeFalse_WhenSourceAndDestinationDiffer" {
    try checkReentry(false);
}
test "TransitionTests.InternalTransitionIf_ShouldExecuteOnlyFirstMatchingAction" {
    var d = M.Definition.init(.parent);
    try d.internalIf(.parent, .go, struct {
        fn run(c: *Context, _: *const M.Transition) void {
            c.hits += 1;
        }
    }.run, flag(0));
    try d.internalIf(.parent, .go, struct {
        fn run(c: *Context, _: *const M.Transition) void {
            c.hits += 10;
        }
    }.run, flag(1));
    try d.seal();
    var ctx: Context = .{ .flags = .{ true, false, false } };
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.go);
    try t.expectEqual(1, ctx.hits);
}
test "TransitionTests.GivenTriggerHandledOnSuperStateAndSubState_WhenTriggerFiredSync_ThenShouldUseSubstateTransition" {
    try substate(false, null);
}
test "TransitionTests.GivenTriggerHandledOnSuperStateAndSubState_WhenSubstateTransitionGuardBlocked_ThenShouldUseSuperstateTransition" {
    try substate(false, false);
}
test "TransitionTests.GivenTriggerHandledOnSuperStateAndSubState_WhenSubstateTransitionGuardOpen_ThenShouldUseSubstateTransition" {
    try substate(false, true);
}
test "TransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsed#1" {
    try layered(false, .{ false, false, true }, .grandchild_target);
}
test "TransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsed#2" {
    try layered(false, .{ false, true, false }, .child_target);
}
test "TransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsed#3" {
    try layered(false, .{ false, true, true }, .grandchild_target);
}
test "TransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsed#4" {
    try layered(false, .{ true, false, false }, .parent_target);
}
test "TransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsed#5" {
    try layered(false, .{ true, false, true }, .grandchild_target);
}
test "TransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsed#6" {
    try layered(false, .{ true, true, false }, .child_target);
}
test "TransitionTests.GivenMultiLayerSubstates_AndGuardConditionIsClosed_OpenTransitionOnClosestAncestorIsUsed#7" {
    try layered(false, .{ true, true, true }, .grandchild_target);
}
