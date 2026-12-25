// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const S = enum { a, b };
const E = enum { x, y };
const Context = struct {
    allowed: bool = true,
    count: usize = 0,
    from: ?S = null,
    to: ?S = null,
    handled: ?S = null,
};
const M = fsm.StateMachine(S, E, Context, .{ .check_reachability = false });
fn record(c: *Context, change: *const M.Transition) void {
    c.count += 1;
    c.from = change.from;
    c.to = change.to;
}
fn increment(c: *Context, _: *const M.Transition) void {
    c.count += 1;
}
fn permitted(c: *const Context, _: *const E) bool {
    return c.allowed;
}
fn stay(mode: enum { one, two, parent, child }, with_transition: bool) !void {
    const nested = mode == .parent or mode == .child;
    const initial: S = if (nested) .b else .a;
    var d = M.Definition.init(initial);
    const owner: S = if (mode == .child) .b else .a;
    const action: M.Action = if (with_transition) record else increment;
    try d.internal(owner, .x, action);
    if (nested) {
        try d.substateOf(.b, .a);
        if (!with_transition) try d.internal(owner, .y, action);
    }
    if (mode == .two) {
        try d.internal(.b, .x, action);
        try d.permit(.a, .y, .b);
        try d.permit(.b, .y, .a);
    }
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(initial, m.state());
    try t.expectEqual(.internal, try m.fire(.x));
    try t.expectEqual(initial, m.state());
    try t.expectEqual(1, ctx.count);
    if (with_transition) {
        try t.expectEqual(initial, ctx.from.?);
        try t.expectEqual(initial, ctx.to.?);
    }
    if (mode == .two) {
        try t.expectEqual(.ok, try m.fire(.y));
        try t.expectEqual(.b, m.state());
        try t.expectEqual(.internal, try m.fire(.x));
    } else if (nested and !with_transition) {
        try t.expectEqual(.internal, try m.fire(.y));
    } else return;
    try t.expectEqual(.b, m.state());
    try t.expectEqual(2, ctx.count);
}

test "InternalTransitionFixture.StayInSameStateOneState_Transition" {
    try stay(.one, true);
}
test "InternalTransitionFixture.StayInSameStateTwoStates_Transition" {
    try stay(.two, true);
}
test "InternalTransitionFixture.StayInSameSubStateTransitionInSuperstate_Transition" {
    try stay(.parent, true);
}
test "InternalTransitionFixture.StayInSameSubStateTransitionInSubstate_Transition" {
    try stay(.child, true);
}
test "InternalTransitionFixture.StayInSameStateOneState_Action" {
    try stay(.one, false);
}
test "InternalTransitionFixture.StayInSameStateTwoStates_Action" {
    try stay(.two, false);
}
test "InternalTransitionFixture.StayInSameSubStateTransitionInSuperstate_Action" {
    try stay(.parent, false);
}
test "InternalTransitionFixture.StayInSameSubStateTransitionInSubstate_Action" {
    try stay(.child, false);
}

fn permittedList(asynchronous: bool) !void {
    var d = M.Definition.init(.a);
    try d.internalIf(.a, .x, increment, permitted);
    try d.seal();
    var ctx: Context = .{};
    const m = try M.init(&d, &ctx);
    var buf: [2]E = undefined;
    for ([_]bool{ true, false }) |allow| {
        ctx.allowed = allow;
        const list = if (asynchronous) blk: {
            var pending = m.permittedTriggersAsync(t.io, &buf);
            break :blk try pending.await(t.io);
        } else try m.permittedTriggers(&buf);
        try t.expectEqualSlices(E, if (allow) &.{.x} else &.{}, list);
    }
    try t.expectEqual(0, ctx.count);
}
test "InternalTransitionFixture.ConditionalInternalTransition_ShouldBeReflectedInPermittedTriggersLegacy" {
    try permittedList(false);
}
test "InternalTransitionFixture.ConditionalInternalTransition_ShouldBeReflectedInPermittedTriggers" {
    try permittedList(true);
}
fn handler(comptime owner: S) M.Action {
    return struct {
        fn run(ctx: *Context, _: *const M.Transition) void {
            ctx.count += 1;
            ctx.handled = owner;
        }
    }.run;
}
fn onlyOne(initial: S) !void {
    var d = M.Definition.init(initial);
    try d.substateOf(.b, .a);
    try d.internal(.a, .x, handler(.a));
    try d.internal(.b, .x, handler(.b));
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(initial, ctx.handled.?);
    try t.expectEqual(1, ctx.count);
}
test "InternalTransitionFixture.InternalTriggerHandledOnlyOnceInSuper" {
    try onlyOne(.a);
}
test "InternalTransitionFixture.InternalTriggerHandledOnlyOnceInSub" {
    try onlyOne(.b);
}
test "InternalTransitionFixture.OnlyOneHandlerExecuted" {
    var d = M.Definition.init(.a);
    try d.internal(.a, .x, increment);
    try d.internal(.a, .y, increment);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(1, ctx.count);
    _ = try m.fire(.y);
    try t.expectEqual(2, ctx.count);
}
test "InternalTransitionFixture.AsyncHandlesNonAsyndActionAsync" {
    var d = M.Definition.init(.a);
    try d.internal(.a, .y, increment);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    var task = m.fireAsync(t.io, .y);
    try t.expectEqual(.internal, try task.await(t.io));
    try t.expectEqual(1, ctx.count);
}

const Data = union(enum) {
    payment,
    one: i32,
    two: struct { i32, []const u8 },
    three: struct { i32, []const u8, bool },
};
const Capture = struct {
    calls: *usize,
    guarded: *?Data,
    action: ?Data = null,
};
const P = fsm.StateMachine(S, Data, Capture, .{ .check_reachability = false });
fn guard(ctx: *const Capture, data: *const Data) bool {
    ctx.guarded.* = data.*;
    ctx.calls.* += 1;
    return true;
}
fn legacy(ctx: *const Capture, _: *const Data) bool {
    ctx.calls.* += 1;
    return true;
}
fn capture(ctx: *Capture, tr: *const P.Transition) void {
    ctx.action = tr.event.*;
}
fn store(ctx: *Capture, tr: *const P.Transition) fsm.CallbackError!void {
    capture(ctx, tr);
}
fn storeAsync(ctx: *Capture, tr: *const P.Transition, io: std.Io) P.Task {
    return io.async(store, .{ ctx, tr });
}
fn parameterized(data: Data, mode: enum { sync, current, deprecated }) !void {
    const initial: S = if (mode == .sync) .b else .a;
    var d = P.Definition.init(initial);
    const event = std.meta.activeTag(data);
    if (mode == .sync) {
        try d.internal(initial, event, capture);
    } else {
        const check: P.Guard = if (mode == .deprecated) legacy else guard;
        try d.handle(initial, event, .{ .task = storeAsync }, .{ .sync = check });
    }
    try d.seal();
    var seen: ?Data = null;
    var calls: usize = 0;
    var ctx: Capture = .{ .calls = &calls, .guarded = &seen };
    var m = try P.init(&d, &ctx);
    if (mode == .sync) {
        try t.expectEqual(.internal, try m.fire(data));
    } else {
        var task = m.fireAsync(t.io, data);
        try t.expectEqual(.internal, try task.await(t.io));
        try t.expectEqual(1, calls);
        if (mode == .current) try t.expectEqualDeep(data, seen.?);
    }
    try t.expectEqualDeep(data, ctx.action.?);
    try t.expectEqual(initial, m.state());
}

test "InternalTransitionFixture.AllowTriggerWithTwoParameters" {
    try parameterized(.{ .two = .{ 5, "Five" } }, .sync);
}
test "InternalTransitionFixture.AllowTriggerWithThreeParameters" {
    try parameterized(.{ .three = .{ 5, "Five", true } }, .sync);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_AllowGuardWithParameter" {
    try parameterized(.{ .one = 5 }, .current);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_AllowGuardWithTwoParameters" {
    try parameterized(.{ .two = .{ 5, "5" } }, .current);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_AllowGuardWithThreeParameters" {
    try parameterized(.{ .three = .{ 5, "5", true } }, .current);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_DeprecatedOverload_AllowGuardWithoutParameter" {
    try parameterized(.{ .one = 5 }, .deprecated);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_DeprecatedOverload_AllowGuardWithParameter" {
    try parameterized(.{ .one = 5 }, .deprecated);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_DeprecatedOverload_AllowGuardWithTwoParameters" {
    try parameterized(.{ .two = .{ 5, "5" } }, .deprecated);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_DeprecatedOverload_AllowGuardWithThreeParameters" {
    try parameterized(.{ .three = .{ 5, "5", true } }, .deprecated);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_DeprecatedOverload_GuardExecutedOnlyOnce" {
    try parameterized(.payment, .deprecated);
}
test "InternalTransitionAsyncFixture.InternalTransitionAsyncIf_GuardExecutedOnlyOnce" {
    try parameterized(.payment, .current);
}
