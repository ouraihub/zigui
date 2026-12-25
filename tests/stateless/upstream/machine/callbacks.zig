// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c };
const Trigger = enum { x, y, z };
const Context = struct {
    fired: bool = false,
    order: [4]u8 = undefined,
    n: usize = 0,
};
const M = fsm.StateMachine(State, Trigger, Context, .{ .check_reachability = false });
fn mark(ctx: *Context, _: *const M.Transition) void {
    ctx.fired = true;
}
fn exitMark(ctx: *Context, _: *const M.Transition) void {
    ctx.order[ctx.n] = 'x';
    ctx.n += 1;
}
fn entryMark(ctx: *Context, _: *const M.Transition) void {
    ctx.order[ctx.n] = 'e';
    ctx.n += 1;
}
fn transitioned(ctx: *Context, _: *const M.Transition) void {
    ctx.order[ctx.n] = 't';
    ctx.n += 1;
}
fn completed(ctx: *Context, _: *const M.Transition) void {
    ctx.order[ctx.n] = 'c';
    ctx.n += 1;
}
fn ignored(ctx: *Context, event: *const Trigger, result: fsm.FireResult) void {
    ctx.fired = event.* == .z and result == .not_permitted;
}
fn verify(ctx: *Context, tr: *const M.Transition) void {
    ctx.fired = tr.from == .b and tr.to == .a and tr.event.* == .x;
}

test "StateMachineFixture.WhenTriggerIsIgnored_ActionsNotExecuted" {
    var d = M.Definition.init(.b);
    try d.onEnter(.b, mark);
    try d.ignore(.b, .x);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ignored, try m.fire(.x));
    try t.expect(!ctx.fired);
}

test "StateMachineFixture.IfSelfTransitionPermited_ActionsFire" {
    var d = M.Definition.init(.b);
    try d.onEnter(.b, mark);
    try d.permitReentry(.b, .x);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expect(ctx.fired);
}

test "StateMachineFixture.ImplicitReentryIsDisallowed" {
    var d = M.Definition.init(.b);
    try t.expectError(error.SelfTransition, d.permit(.b, .x, .b));
}

// CLR: Event parameter types are fixed by the union; incompatible values fail compilation.
test "StateMachineFixture.TriggerParametersAreImmutableOnceSet" {
    var d = PM.Definition.init(.b);
    try d.permit(.b, .x, .c);
    try d.onEnterFrom(.c, .x, paramEntry);
    try d.seal();
    try t.expectError(error.Frozen, d.ignore(.b, .x));
    var ctx: Context = .{};
    var m = try PM.init(&d, &ctx);
    _ = try m.fire(.{ .x = .{ .text = "something", .value = 42 } });
    try t.expect(ctx.fired);
}

test "StateMachineFixture.ExceptionThrownForInvalidTransition" {
    var d = M.Definition.init(.a);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.UnhandledTrigger, m.fire(.x));
}

fn no(_: *const Context, _: *const Trigger) bool {
    return false;
}
fn expectReasons(clauses: []const M.GuardClause) !void {
    var d = M.Definition.init(.a);
    try d.permitAll(.a, .x, .b, clauses);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.GuardRejected, m.fire(.x));
    const labels = m.lastRejection().?.unmet().?;
    try t.expectEqual(clauses.len, labels.len);
    for (clauses, labels) |clause, label| try t.expectEqualStrings(clause.description.?, label);
}
test "StateMachineFixture.ExceptionThrownForInvalidTransitionMentionsGuardDescriptionIfPresent" {
    try expectReasons(&.{.{ .condition = .{ .sync = no }, .description = "test" }});
}
test "StateMachineFixture.ExceptionThrownForInvalidTransitionMentionsMultiGuardGuardDescriptionIfPresent" {
    try expectReasons(&.{
        .{ .condition = .{ .sync = no }, .description = "test1" },
        .{ .condition = .{ .sync = no }, .description = "test2" },
    });
}

const Param = union(enum) { x: struct { text: []const u8, value: i32 }, y: void };
const PM = fsm.StateMachine(State, Param, Context, .{ .check_reachability = false });
fn paramEntry(ctx: *Context, tr: *const PM.Transition) void {
    if (tr.event.* == .x) {
        const p = tr.event.x;
        if (std.mem.eql(u8, p.text, "something") and p.value == 42) ctx.fired = true;
    }
}

test "StateMachineFixture.ParametersSuppliedToFireArePassedToEntryAction" {
    var d = PM.Definition.init(.b);
    try d.permit(.b, .x, .c);
    try d.onEnterFrom(.c, .x, paramEntry);
    try d.seal();
    var ctx: Context = .{};
    var m = try PM.init(&d, &ctx);
    _ = try m.fire(.{ .x = .{ .text = "something", .value = 42 } });
    try t.expect(ctx.fired);
}

test "StateMachineFixture.WhenAnUnhandledTriggerIsFired_TheProvidedHandlerIsCalledWithStateAndTrigger" {
    var d = M.Definition.init(.b);
    try d.onUnhandledTrigger(ignored);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.not_permitted, try m.fire(.z));
    try t.expect(ctx.fired);
    try t.expectEqual(.b, m.state());
}

test "StateMachineFixture.WhenATransitionOccurs_TheOnTransitionedEventFires" {
    var d = M.Definition.init(.b);
    try d.permit(.b, .x, .a);
    try d.onTransitioned(verify);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expect(ctx.fired);
}

test "StateMachineFixture.WhenATransitionOccurs_TheOnTransitionCompletedEventFires" {
    var d = M.Definition.init(.b);
    try d.permit(.b, .x, .a);
    try d.onTransitionCompleted(verify);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expect(ctx.fired);
}

test "StateMachineFixture.TheOnTransitionedEventFiresBeforeTheOnEntryEventAndOnTransitionCompletedFiresAfterwards" {
    var d = M.Definition.init(.b);
    try d.permit(.b, .x, .a);
    try d.onExit(.b, exitMark);
    try d.onEnter(.a, entryMark);
    try d.onTransitioned(transitioned);
    try d.onTransitionCompleted(completed);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqualSlices(u8, "xtec", ctx.order[0..4]);
}
