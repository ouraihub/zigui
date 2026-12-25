// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const t = @import("std").testing;
const fsm = @import("zigui_stateless");
const Event = enum { x, y };
const M = fsm.StateMachine(enum { a, b, c }, Event, []const bool, .{
    .check_reachability = false,
});
fn all(values: *const []const bool, _: *const Event) bool {
    for (values.*) |ok| if (!ok) return false;
    return true;
}
fn guarded(ignore: bool, values: []const bool, expected: bool) !void {
    var d = M.Definition.init(.a);
    if (values.len == 2) {
        const Pair = struct {
            fn first(v: *const []const bool, _: *const Event) bool {
                return v.*[0];
            }
            fn second(v: *const []const bool, _: *const Event) bool {
                return v.*[1];
            }
        };
        try d.permitAll(.a, .x, .c, &.{
            .{ .condition = .{ .sync = Pair.first }, .name = "1" },
            .{ .condition = .{ .sync = Pair.second }, .name = "2" },
        });
    } else if (ignore) try d.ignoreIf(.a, .x, all) else try d.permitIf(.a, .x, .c, all);
    try d.seal();
    var ctx = values;
    var m = try M.init(&d, &ctx);
    try t.expectEqual(expected, try m.canFire(.x));
    if (expected) {
        const result = try m.fire(.x);
        try t.expectEqual(if (ignore) fsm.FireResult.ignored else fsm.FireResult.ok, result);
    } else try t.expectError(error.GuardRejected, m.fire(.x));
    try t.expectEqual(if (expected and !ignore) M.State.c else M.State.a, m.state());
}
fn identify(ignore: bool) !void {
    var d = M.Definition.init(.a);
    if (ignore) try d.ignore(.a, .x) else try d.permit(.a, .x, .c);
    try d.seal();
    try t.expectEqual(.x, d.rules()[0].trigger);
    var ctx: []const bool = &.{};
    const m = try M.init(&d, &ctx);
    var buf: [2]Event = undefined;
    try t.expectEqualSlices(Event, &.{.x}, try m.permittedTriggers(&buf));
}

test "TriggerBehaviourFixture.ExposesCorrectUnderlyingTrigger" {
    try identify(false);
}
test "TriggerBehaviourFixture.WhenGuardConditionFalse_GuardConditionsMetIsFalse" {
    try guarded(false, &.{false}, false);
}
test "TriggerBehaviourFixture.WhenGuardConditionTrue_GuardConditionsMetIsTrue" {
    try guarded(false, &.{true}, true);
}

// The upstream body actually supplies true,true. Exercise the named negative case too.
test "TriggerBehaviourFixture.WhenOneOfMultipleGuardConditionsFalse_GuardConditionsMetIsFalse" {
    try guarded(false, &.{ true, true }, true);
    try guarded(false, &.{ true, false }, false);
}

test "TriggerBehaviourFixture.WhenAllMultipleGuardConditionsFalse_IsGuardConditionsMetIsFalse" {
    try guarded(false, &.{ false, false }, false);
}

test "TriggerBehaviourFixture.WhenAllGuardConditionsTrue_GuardConditionsMetIsTrue" {
    try guarded(false, &.{ true, true }, true);
}

test "TransitioningTriggerBehaviourFixture.TransitionsToDestinationState" {
    var d = M.Definition.init(.a);
    try d.permit(.a, .x, .c);
    try d.seal();
    try t.expectEqual(.c, d.rules()[0].effect.external);
    var ctx: []const bool = &.{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.c, m.state());
}

test "IgnoredTriggerBehaviourFixture.StateRemainsUnchanged" {
    var d = M.Definition.init(.a);
    try d.ignore(.a, .x);
    try d.seal();
    var ctx: []const bool = &.{};
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ignored, try m.fire(.x));
    try t.expectEqual(.a, m.state());
}
test "IgnoredTriggerBehaviourFixture.ExposesCorrectUnderlyingTrigger" {
    try identify(true);
}
test "IgnoredTriggerBehaviourFixture.WhenGuardConditionFalse_IsGuardConditionMetIsFalse" {
    try guarded(true, &.{false}, false);
}
test "IgnoredTriggerBehaviourFixture.WhenGuardConditionTrue_IsGuardConditionMetIsTrue" {
    try guarded(true, &.{true}, true);
}

fn inherited(guard: ?bool, expected: M.State) !void {
    var d = M.Definition.init(.b);
    try d.permit(.a, .x, .c);
    try d.substateOf(.b, .a);
    if (guard != null) try d.ignoreIf(.b, .x, all) else try d.ignore(.b, .x);
    try d.seal();
    var ctx: []const bool = &.{guard orelse false};
    var m = try M.init(&d, &ctx);
    const result = try m.fire(.x);
    try t.expectEqual(expected, m.state());
    try t.expectEqual(if (expected == .b) fsm.FireResult.ignored else fsm.FireResult.ok, result);
}

test "IgnoredTriggerBehaviourFixture.IgnoredTriggerMustBeIgnoredSync" {
    try inherited(null, .b);
}
test "IgnoredTriggerBehaviourFixture.IgnoreIfTrueTriggerMustBeIgnored" {
    try inherited(true, .b);
}
test "IgnoredTriggerBehaviourFixture.IgnoreIfFalseTriggerMustNotBeIgnored" {
    try inherited(false, .c);
}
