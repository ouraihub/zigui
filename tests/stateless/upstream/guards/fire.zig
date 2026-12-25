// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { A, B, C, D };
const Event = union(enum) { X: i32 };
const M = fsm.StateMachine(State, Event, void, .{ .check_reachability = false });

fn two(_: *const void, e: *const Event) bool {
    return e.X == 2;
}
fn three(_: *const void, e: *const Event) bool {
    return e.X == 3;
}
fn even(_: *const void, e: *const Event) bool {
    return @rem(e.X, 2) == 0;
}
fn notThree(ctx: *const void, e: *const Event) bool {
    return !three(ctx, e);
}
test "StateMachineFixture.ExceptionWhenBothParameterizedGuardClausesFalse" {
    var d = M.Definition.init(.A);
    try d.permitAll(.A, .X, .B, &.{
        .{ .condition = .{ .sync = two }, .description = "Positive Guard" },
        .{ .condition = .{ .sync = notThree }, .description = "Negative Guard" },
    });
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.GuardRejected, m.fire(.{ .X = 3 }));
    const reasons = m.lastRejection().?.unmet().?;
    try t.expectEqual(2, reasons.len);
    try t.expectEqualStrings("Positive Guard", reasons[0]);
    try t.expectEqualStrings("Negative Guard", reasons[1]);
    try t.expectEqual(.A, m.state());
}

const Pair = union(enum) { X: struct { []const u8, i32 } };
const PairMachine = fsm.StateMachine(enum { A, B }, Pair, void, .{});
fn bothThree(_: *const void, e: *const Pair) bool {
    return std.mem.eql(u8, e.X[0], "3") and e.X[1] == 3;
}
fn configurePair(d: *PairMachine.Definition) fsm.ConfigError!void {
    try d.permitIf(.A, .X, .B, bothThree);
}
const pair_rules = PairMachine.define(.A, configurePair);

test "StateMachineFixture.TransitionWhenGuardReturnsTrueOnTriggerWithMultipleParameters" {
    var ctx: void = {};
    var m = try PairMachine.init(&pair_rules, &ctx);
    try t.expectEqual(.ok, try m.fire(.{ .X = .{ "3", 3 } }));
    try t.expectEqual(.B, m.state());
}

test "StateMachineFixture.ExceptionWhenGuardFalseOnTriggerWithMultipleParameters" {
    var ctx: void = {};
    var m = try PairMachine.init(&pair_rules, &ctx);
    try t.expectEqual(.A, m.state());
    for ([_]Pair{
        .{ .X = .{ "2", 2 } },
        .{ .X = .{ "3", 2 } },
        .{ .X = .{ "2", 3 } },
    }) |event| {
        try t.expectError(error.GuardRejected, m.fire(event));
        try t.expectEqual(.A, m.state());
    }
}

test "StateMachineFixture.TransitionWhenPermitIfHasMultipleExclusiveGuards" {
    var d = M.Definition.init(.A);
    try d.permitIf(.A, .X, .B, three);
    try d.permitIf(.A, .X, .C, two);
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ok, try m.fire(.{ .X = 3 }));
    try t.expectEqual(.B, m.state());
}

test "StateMachineFixture.ExceptionWhenPermitIfHasMultipleNonExclusiveGuards" {
    var d = M.Definition.init(.A);
    try d.permitIf(.A, .X, .B, even);
    try d.permitIf(.A, .X, .C, two);
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.AmbiguousTransition, m.fire(.{ .X = 2 }));
    try t.expectEqual(.A, m.state());
}

fn threeOrFive(_: *const void, e: *const Event) bool {
    return e.X == 3 or e.X == 5;
}
fn twoOrFour(_: *const void, e: *const Event) bool {
    return e.X == 2 or e.X == 4;
}
fn selectThree(_: *const void, e: *const Event) State {
    return if (e.X == 3) .B else .C;
}
fn selectFour(_: *const void, e: *const Event) State {
    return if (e.X == 4) .B else .C;
}
fn selectTwo(_: *const void, e: *const Event) State {
    return if (e.X == 2) .C else .D;
}
fn asTask(comptime pick: M.Selector) M.AsyncSelector {
    return struct {
        fn result(state: State) fsm.CallbackError!State {
            return state;
        }
        fn run(ctx: *const void, event: *const Event, io: std.Io) M.SelectorTask {
            return io.async(result, .{pick(ctx, event)});
        }
    }.run;
}

test "StateMachineFixture.TransitionWhenPermitDyanmicIfHasMultipleExclusiveGuards" {
    var d = M.Definition.init(.A);
    try d.permitDynamicIf(.A, .X, selectThree, threeOrFive);
    try d.permitDynamicIf(.A, .X, selectTwo, twoOrFour);
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ok, try m.fire(.{ .X = 3 }));
    try t.expectEqual(.B, m.state());
}

test "StateMachineFixture.TransitionWhenPermitDyanmicIfAsyncHasMultipleExclusiveGuards" {
    var d = M.Definition.init(.A);
    try d.select(.A, .X, .{ .task = asTask(selectThree) }, .{ .sync = threeOrFive });
    try d.select(.A, .X, .{ .task = asTask(selectTwo) }, .{ .sync = twoOrFour });
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    var task = m.fireAsync(t.io, .{ .X = 3 });
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(.B, m.state());
}

test "StateMachineFixture.ExceptionWhenPermitDyanmicIfHasMultipleNonExclusiveGuards" {
    var d = M.Definition.init(.A);
    try d.permitDynamicIf(.A, .X, selectFour, even);
    try d.permitDynamicIf(.A, .X, selectTwo, two);
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    try t.expectError(error.AmbiguousTransition, m.fire(.{ .X = 2 }));
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.ExceptionWhenPermitDyanmicIfAsyncHasMultipleNonExclusiveGuards" {
    var d = M.Definition.init(.A);
    try d.select(.A, .X, .{ .task = asTask(selectFour) }, .{ .sync = even });
    try d.select(.A, .X, .{ .task = asTask(selectTwo) }, .{ .sync = two });
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    // The original uses synchronous Fire: ambiguity must win over async dispatch.
    try t.expectError(error.AmbiguousTransition, m.fire(.{ .X = 2 }));
    try t.expectEqual(.A, m.state());
}

fn expectInherited(value: i32, expected: State) !void {
    var d = M.Definition.init(.B);
    try d.permitIf(.A, .X, .D, three);
    try d.substateOf(.B, .A);
    try d.permitIf(.B, .X, .C, two);
    try d.seal();
    var ctx: void = {};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ok, try m.fire(.{ .X = value }));
    try t.expectEqual(expected, m.state());
}

test "StateMachineFixture.TransitionWhenPermitIfHasMultipleExclusiveGuardsWithSuperStateTrue" {
    try expectInherited(3, .D);
}

test "StateMachineFixture.TransitionWhenPermitIfHasMultipleExclusiveGuardsWithSuperStateFalse" {
    try expectInherited(2, .C);
}

fn reentry(d: *M.Definition) fsm.ConfigError!void {
    try d.permitReentryIf(.A, .X, three);
}
fn ignore(d: *M.Definition) fsm.ConfigError!void {
    try d.ignoreIf(.A, .X, three);
}
const reentry_rules = M.define(.A, reentry);
const ignore_rules = M.define(.A, ignore);

test "StateMachineFixture.TransitionWhenPermitReentryIfParameterizedGuardTrue" {
    var ctx: void = {};
    var m = try M.init(&reentry_rules, &ctx);
    try t.expectEqual(.ok, try m.fire(.{ .X = 3 }));
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.TransitionWhenPermitReentryIfParameterizedGuardFalse" {
    var ctx: void = {};
    var m = try M.init(&reentry_rules, &ctx);
    try t.expectError(error.GuardRejected, m.fire(.{ .X = 2 }));
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.NoTransitionWhenIgnoreIfParameterizedGuardTrue" {
    var ctx: void = {};
    var m = try M.init(&ignore_rules, &ctx);
    try t.expectEqual(.ignored, try m.fire(.{ .X = 3 }));
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.ExceptionWhenIgnoreIfParameterizedGuardFalse" {
    var ctx: void = {};
    var m = try M.init(&ignore_rules, &ctx);
    try t.expectError(error.GuardRejected, m.fire(.{ .X = 2 }));
    try t.expectEqual(.A, m.state());
}
