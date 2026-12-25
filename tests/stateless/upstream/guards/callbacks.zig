// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const t = @import("std").testing;
const fsm = @import("zigui_stateless");
const State = enum { A, B, C };
const Trigger = enum { X, Y };
const M = fsm.StateMachine(State, Trigger, Context, .{ .check_reachability = false });
const Context = struct {
    i: i32 = 0,
    calls: ?*usize = null,
    unhandled: ?fsm.FireResult = null,
    enter_a: usize = 0,
    leave_a: usize = 0,
    enter_b: usize = 0,
    leave_b: usize = 0,
};

fn count(ctx: *const Context, _: *const Trigger) bool {
    ctx.calls.?.* += 1;
    return true;
}

test "StateMachineFixture.GuardClauseCalledOnlyOnce" {
    var d = M.Definition.init(.A);
    try d.permitIf(.A, .X, .B, count);
    try d.seal();
    var calls: usize = 0;
    var ctx: Context = .{ .calls = &calls };
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ok, try m.fire(.X));
    try t.expectEqual(1, calls);
    try t.expectEqual(.B, m.state());
}

fn isTwo(ctx: *const Context, _: *const Trigger) bool {
    return ctx.i == 2;
}
fn isOne(ctx: *const Context, _: *const Trigger) bool {
    return ctx.i == 1;
}
fn unhandled(ctx: *Context, _: *const Trigger, result: fsm.FireResult) void {
    ctx.unhandled = result;
}

test "StateMachineFixture.NoExceptionWhenPermitIfHasMultipleExclusiveGuardsBothFalse" {
    var d = M.Definition.init(.A);
    try d.onUnhandledTrigger(unhandled);
    try d.permitIf(.A, .X, .B, isTwo);
    try d.permitIf(.A, .X, .C, isOne);
    try d.seal();
    var ctx: Context = .{ .i = 0 };
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.guard_rejected, try m.fire(.X));
    try t.expectEqual(.guard_rejected, ctx.unhandled.?);
    try t.expectEqual(.A, m.state());
}

fn enterA(ctx: *Context, _: *const M.Transition) void {
    ctx.enter_a += 1;
}
fn leaveA(ctx: *Context, _: *const M.Transition) void {
    ctx.leave_a += 1;
}
fn enterB(ctx: *Context, _: *const M.Transition) void {
    ctx.enter_b += 1;
}
fn leaveB(ctx: *Context, _: *const M.Transition) void {
    ctx.leave_b += 1;
}

test "StateMachineFixture.TransitionToSuperstateDoesNotExitSuperstate" {
    var d = M.Definition.init(.B);
    try d.onEnter(.A, enterA);
    try d.onExit(.A, leaveA);
    try d.substateOf(.B, .A);
    try d.permit(.B, .Y, .A);
    try d.onExit(.B, leaveB);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ok, try m.fire(.Y));
    try t.expectEqual(.A, m.state());
    try t.expectEqual(1, ctx.leave_b);
    try t.expectEqual(0, ctx.enter_a);
    try t.expectEqual(0, ctx.leave_a);
}

test "StateMachineFixture.OnExitFiresOnlyOnceReentrySubstate" {
    var d = M.Definition.init(.A);
    try d.substateOf(.A, .B);
    try d.onEnter(.A, enterA);
    try d.permitReentry(.A, .X);
    try d.onExit(.A, leaveA);
    try d.onEnter(.B, enterB);
    try d.onExit(.B, leaveB);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ok, try m.fire(.X));
    try t.expectEqual(.A, m.state());
    try t.expectEqual(0, ctx.leave_b);
    try t.expectEqual(0, ctx.enter_b);
    try t.expectEqual(1, ctx.leave_a);
    try t.expectEqual(1, ctx.enter_a);
}
