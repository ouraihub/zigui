// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c };
const Trigger = enum { x, y };
const Context = struct { log: [4]u8 = undefined, len: usize = 0 };
const M = fsm.StateMachine(State, Trigger, Context, .{ .check_reachability = false });
fn notify(comptime Payload: type, payload: Payload, completed: bool) !void {
    const Notice = union(enum) { x: Payload };
    const Machine = fsm.StateMachine(enum { a, b }, Notice, ?Notice, .{});
    const Capture = struct {
        fn run(ctx: *?Notice, tr: *const Machine.Transition) void {
            if (tr.from == .b and tr.to == .a) ctx.* = tr.event.*;
        }
    };
    var d = Machine.Definition.init(.b);
    try d.permit(.b, .x, .a);
    if (completed) try d.onTransitionCompleted(Capture.run) else try d.onTransitioned(Capture.run);
    try d.seal();
    var result: ?Notice = null;
    var m = try Machine.init(&d, &result);
    _ = try m.fire(.{ .x = payload });
    try t.expectEqualDeep(payload, result.?.x);
}
const Triple = struct { []const u8, i32, bool };
test "StateMachineFixture.WhenATransitionOccurs_WithAParameterizedTrigger_TheOnTransitionedEventFires" {
    try notify([]const u8, "the parameter", false);
}
test "StateMachineFixture.WhenATransitionOccurs_WithAParameterizedTrigger_TheOnTransitionCompletedEventFires" {
    try notify([]const u8, "the parameter", true);
}
test "StateMachineFixture.WhenATransitionOccurs_WithAParameterizedTrigger_WithMultipleParameters_TheOnTransitionedEventFires" {
    try notify(Triple, .{ "the parameter", 99, true }, false);
}
test "StateMachineFixture.WhenATransitionOccurs_WithAParameterizedTrigger_WithMultipleParameters_TheOnTransitionCompletedEventFires" {
    try notify(Triple, .{ "the parameter", 99, true }, true);
}

test "StateMachineFixture.DirectCyclicConfigurationDetected" {
    var d = M.Definition.init(.a);
    try t.expectError(error.HierarchyCycle, d.substateOf(.a, .a));
}

test "StateMachineFixture.NestedCyclicConfigurationDetected" {
    var d = M.Definition.init(.a);
    try d.substateOf(.b, .a);
    try t.expectError(error.HierarchyCycle, d.substateOf(.a, .b));
}

test "StateMachineFixture.NestedTwoLevelsCyclicConfigurationDetected" {
    var d = M.Definition.init(.a);
    try d.substateOf(.b, .a);
    try d.substateOf(.c, .b);
    try t.expectError(error.HierarchyCycle, d.substateOf(.a, .c));
}

test "StateMachineFixture.DelayedNestedCyclicConfigurationDetected" {
    var d = M.Definition.init(.a);
    try d.substateOf(.b, .a);
    try d.substateOf(.a, .c);
    try t.expectError(error.HierarchyCycle, d.substateOf(.c, .b));
}

fn mark(comptime code: u8) M.Action {
    return struct {
        fn run(c: *Context, _: *const M.Transition) void {
            c.log[c.len] = code;
            c.len += 1;
        }
    }.run;
}
fn ignoreVsReentry(filtered: bool) !void {
    var d = M.Definition.init(.a);
    if (filtered) {
        try d.onEnterFrom(.a, .x, mark('X'));
        try d.onEnterFrom(.a, .y, mark('Y'));
    } else try d.onEnter(.a, mark('X'));
    try d.permitReentry(.a, .x);
    try d.ignore(.a, .y);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.ignored, try m.fire(.y));
    try t.expectEqualStrings("X", ctx.log[0..ctx.len]);
}
test "StateMachineFixture.IgnoreVsPermitReentry" {
    try ignoreVsReentry(false);
}
test "StateMachineFixture.IgnoreVsPermitReentryFrom" {
    try ignoreVsReentry(true);
}
test "StateMachineFixture.IfSelfTransitionPermited_ActionsFire_InSubstate" {
    var d = M.Definition.init(.a);
    try d.substateOf(.a, .b);
    try d.onEnter(.b, mark('B'));
    try d.onExit(.b, mark('b'));
    try d.onExit(.a, mark('a'));
    try d.permitReentry(.b, .x);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.b, m.state());
    try t.expectEqualStrings("abB", ctx.log[0..ctx.len]);
}
const Input = union(enum) { x: i32 };
const PM = fsm.StateMachine(enum { a, b }, Input, void, .{});
fn params(comptime compare: i32, comptime multiple: bool) !void {
    var d = PM.Definition.init(.a);
    const Test = struct {
        fn check(_: *const void, e: *const Input) bool {
            return e.x == compare;
        }
        fn negative(_: *const void, e: *const Input) bool {
            return e.x != 3;
        }
    };
    if (multiple) {
        try d.permitAll(.a, .x, .b, &.{
            .{ .condition = .{ .sync = Test.check }, .name = "Positive Guard" },
            .{ .condition = .{ .sync = Test.negative }, .name = "Negative Guard" },
        });
    } else try d.permitIf(.a, .x, .b, Test.check);
    try d.seal();
    var ctx: void = {};
    var m = try PM.init(&d, &ctx);
    if (compare == 2) {
        _ = try m.fire(.{ .x = 2 });
        try t.expectEqual(.b, m.state());
    } else try t.expectError(error.GuardRejected, m.fire(.{ .x = 2 }));
}
test "StateMachineFixture.TransitionWhenParameterizedGuardTrue" {
    try params(2, false);
}
test "StateMachineFixture.ExceptionWhenParameterizedGuardFalse" {
    try params(3, false);
}
test "StateMachineFixture.TransitionWhenBothParameterizedGuardClausesTrue" {
    try params(2, true);
}
