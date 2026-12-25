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

fn fired(event: c.Event, expected: c.State) !void {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, event);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(expected, m.state());
}

test "DynamicTriggerBehaviourAsyncFixture.PermitDynamic_Selects_Expected_State_Async" {
    try fired(.x, .b);
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamic_With_TriggerParameter_Selects_Expected_State_Async" {
    try fired(.{ .one = 1 }, .b);
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamic_Permits_Reentry_Async" {
    const Re = fsm.StateMachine(c.State, c.Event, c.Context, .{ .check_reachability = false });
    const reentry = Re.define(.a, struct {
        fn make(d: *Re.Definition) Re.ConfigError!void {
            try d.select(.a, .x, .{ .task = c.asyncA }, null);
            try d.onExit(.a, c.countExit);
            try d.onEnter(.a, c.countEntry);
            try d.onEnterFrom(.a, .x, c.countFromEntry);
        }
    }.make);
    var ctx: c.Context = .{};
    var m = try Re.init(&reentry, &ctx);
    var task = m.fireAsync(t.io, .x);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(.a, m.state());
    try t.expectEqual(1, ctx.exits);
    try t.expectEqual(1, ctx.entries);
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamic_Selects_Expected_State_Based_On_DestinationStateSelector_Function_Async" {
    const Selected = fsm.StateMachine(c.State, c.Event, c.Context, .{});
    const selected = Selected.define(.a, struct {
        fn make(d: *Selected.Definition) Selected.ConfigError!void {
            try d.permitDynamicAsync(.a, .x, c.asyncByContext);
        }
    }.make);
    var ctx: c.Context = .{};
    var m = try Selected.init(&selected, &ctx);
    var task = m.fireAsync(t.io, .x);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(.c, m.state());
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamicIf_With_TriggerParameter_Permits_Transition_When_GuardCondition_Met_Async" {
    try fired(.{ .one = 1 }, .b);
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamicIf_With_2_TriggerParameters_Permits_Transition_When_GuardCondition_Met_Async" {
    try fired(.{ .two = .{ .first = 1, .second = 2 } }, .c);
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamicIf_With_3_TriggerParameters_Permits_Transition_When_GuardCondition_Met_Async" {
    try fired(.{ .three = .{ .first = 1, .second = 2, .third = 3 } }, .c);
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamicIf_With_TriggerParameter_Throws_When_GuardCondition_Not_Met_Async" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, .{ .one = 2 });
    try t.expectError(error.GuardRejected, task.await(t.io));
    try t.expectEqual(.a, m.state());
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamicIf_With_2_TriggerParameters_Throws_When_GuardCondition_Not_Met_Async" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, .{ .two = .{ .first = 1, .second = 3 } });
    try t.expectError(error.GuardRejected, task.await(t.io));
    try t.expectEqual(.a, m.state());
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamicIf_With_3_TriggerParameters_Throws_When_GuardCondition_Not_Met_Async" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    var task = m.fireAsync(t.io, .{ .three = .{ .first = 1, .second = 2, .third = 4 } });
    try t.expectError(error.GuardRejected, task.await(t.io));
    try t.expectEqual(.a, m.state());
}
test "DynamicTriggerBehaviourAsyncFixture.PermitDynamicIf_Permits_Reentry_When_GuardCondition_Met_Async" {
    const Re = fsm.StateMachine(c.State, c.Event, c.Context, .{ .check_reachability = false });
    const reentry = Re.define(.a, struct {
        fn make(d: *Re.Definition) Re.ConfigError!void {
            try d.select(.a, .x, .{ .task = c.asyncA }, null);
            try d.onExit(.a, c.countExit);
            try d.onEnter(.a, c.countEntry);
            try d.onEnterFrom(.a, .x, c.countFromEntry);
        }
    }.make);
    var ctx: c.Context = .{};
    var m = try Re.init(&reentry, &ctx);
    var task = m.fireAsync(t.io, .x);
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqual(.a, m.state());
}
