// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const t = @import("std").testing;
const fsm = @import("zigui_stateless");
const c = @import("common.zig");
const M = fsm.StateMachine(c.State, c.Event, c.Context, .{});
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permitDynamicAsync(.a, .x, c.asyncB);
    try d.select(.a, .one, .{ .task = c.asyncOne }, .{ .sync = c.guardOne });
    try d.select(.a, .two, .{ .task = c.asyncTwo }, .{ .sync = c.guardTwo });
    try d.select(.a, .three, .{ .task = c.asyncThree }, .{ .sync = c.guardThree });
}
const rules = M.define(.a, configure);
fn fire(event: c.Event, expected: c.State) !void {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, event);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(expected, m.state());
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamic_Selects_Expected_State_Async" {
    try fire(.x, .b);
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamic_With_TriggerParameter_Selects_Expected_State_Async" {
    try fire(.{ .one = 1 }, .b);
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamic_Permits_Reentry_Async" {
    const Re = fsm.StateMachine(c.State, c.Event, c.Context, .{ .check_reachability = false });
    const rules_re = Re.define(.a, struct {
        fn make(d: *Re.Definition) Re.ConfigError!void {
            try d.permitDynamicAsync(.a, .x, c.asyncA);
            try d.onExit(.a, c.countExit);
            try d.onEnter(.a, c.countEntry);
        }
    }.make);
    var ctx: c.Context = .{};
    var m = try Re.init(&rules_re, &ctx);
    var task = m.fireAsync(t.io, .x);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(1, ctx.exits);
    try t.expectEqual(1, ctx.entries);
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamic_Selects_Expected_State_Based_On_DestinationStateSelector_Function_Async" {
    try fire(.x, .b);
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamicIf_With_TriggerParameter_Permits_Transition_When_GuardCondition_Met_Async" {
    try fire(.{ .one = 1 }, .b);
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamicIf_With_2_TriggerParameters_Permits_Transition_When_GuardCondition_Met_Async" {
    try fire(.{ .two = .{ .first = 1, .second = 2 } }, .c);
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamicIf_With_3_TriggerParameters_Permits_Transition_When_GuardCondition_Met_Async" {
    try fire(.{ .three = .{ .first = 1, .second = 2, .third = 3 } }, .c);
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamicIf_With_TriggerParameter_Throws_When_GuardCondition_Not_Met_Async" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, .{ .one = 2 });
    try t.expectError(error.GuardRejected, task.await(t.io));
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamicIf_With_2_TriggerParameters_Throws_When_GuardCondition_Not_Met_Async" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, .{ .two = .{ .first = 1, .second = 3 } });
    try t.expectError(error.GuardRejected, task.await(t.io));
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamicIf_With_3_TriggerParameters_Throws_When_GuardCondition_Not_Met_Async" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, .{ .three = .{ .first = 1, .second = 2, .third = 4 } });
    try t.expectError(error.GuardRejected, task.await(t.io));
}
test "DynamicAsyncTriggerBehaviourAsyncFixture.PermitDynamicIf_Permits_Reentry_When_GuardCondition_Met_Async" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, .x);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(.b, m.state());
}
