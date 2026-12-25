// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const c = @import("common.zig");
const M = fsm.StateMachine(c.State, c.Event, c.Context, .{});

fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permitDynamic(.a, .x, c.chooseB);
    try d.permitDynamicIf(.a, .one, c.chooseOne, c.guardOne);
    try d.permitDynamicIf(.a, .two, c.chooseTwo, c.guardTwo);
    try d.permitDynamicIf(.a, .three, c.chooseThree, c.guardThree);
}
const rules = M.define(.a, configure);

test "DynamicTriggerBehaviourFixture.PermitDynamic_Selects_Expected_State" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.b, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamic_With_TriggerParameter_Selects_Expected_State" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    _ = try m.fire(.{ .one = 1 });
    try t.expectEqual(.b, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamic_Permits_Reentry" {
    const Re = fsm.StateMachine(c.State, c.Event, c.Context, .{ .check_reachability = false });
    const reentry = Re.define(.a, struct {
        fn make(d: *Re.Definition) Re.ConfigError!void {
            try d.permitReentry(.a, .x);
            try d.onExit(.a, c.countExit);
            try d.onEnter(.a, c.countEntry);
            try d.onEnterFrom(.a, .x, c.countFromEntry);
        }
    }.make);
    var ctx: c.Context = .{};
    var m = try Re.init(&reentry, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.a, m.state());
    try t.expectEqual(1, ctx.exits);
    try t.expectEqual(1, ctx.entries);
    try t.expectEqual(1, ctx.from_entries);
}

test "DynamicTriggerBehaviourFixture.PermitDynamic_Selects_Expected_State_Based_On_DestinationStateSelector_Function" {
    const Selected = fsm.StateMachine(c.State, c.Event, c.Context, .{});
    const selected = Selected.define(.a, struct {
        fn make(d: *Selected.Definition) Selected.ConfigError!void {
            try d.permitDynamic(.a, .x, c.chooseByContext);
        }
    }.make);
    var ctx: c.Context = .{};
    var m = try Selected.init(&selected, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.c, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamicIf_With_TriggerParameter_Permits_Transition_When_GuardCondition_Met" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    _ = try m.fire(.{ .one = 1 });
    try t.expectEqual(.b, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamicIf_With_2_TriggerParameters_Permits_Transition_When_GuardCondition_Met" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    _ = try m.fire(.{ .two = .{ .first = 1, .second = 2 } });
    try t.expectEqual(.c, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamicIf_With_3_TriggerParameters_Permits_Transition_When_GuardCondition_Met" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    _ = try m.fire(.{ .three = .{ .first = 1, .second = 2, .third = 3 } });
    try t.expectEqual(.c, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamicIf_With_TriggerParameter_Throws_When_GuardCondition_Not_Met" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    try t.expectError(error.GuardRejected, m.fire(.{ .one = 2 }));
    try t.expectEqual(.a, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamicIf_With_2_TriggerParameters_Throws_When_GuardCondition_Not_Met" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    try t.expectError(error.GuardRejected, m.fire(.{ .two = .{ .first = 1, .second = 3 } }));
    try t.expectEqual(.a, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamicIf_With_3_TriggerParameters_Throws_When_GuardCondition_Not_Met" {
    var ctx: c.Context = .{};
    var m = try M.init(&rules, &ctx);
    const event: c.Event = .{ .three = .{ .first = 1, .second = 2, .third = 4 } };
    try t.expectError(error.GuardRejected, m.fire(event));
    try t.expectEqual(.a, m.state());
}

test "DynamicTriggerBehaviourFixture.PermitDynamicIf_Permits_Reentry_When_GuardCondition_Met" {
    const Re = fsm.StateMachine(c.State, c.Event, c.Context, .{ .check_reachability = false });
    const reentry = Re.define(.a, struct {
        fn make(d: *Re.Definition) Re.ConfigError!void {
            try d.permitReentryIf(.a, .x, struct {
                fn yes(_: *const c.Context, _: *const c.Event) bool {
                    return true;
                }
            }.yes);
            try d.onExit(.a, c.countExit);
            try d.onEnter(.a, c.countEntry);
            try d.onEnterFrom(.a, .x, c.countFromEntry);
        }
    }.make);
    var ctx: c.Context = .{};
    var m = try Re.init(&reentry, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(1, ctx.exits);
    try t.expectEqual(1, ctx.entries);
    try t.expectEqual(1, ctx.from_entries);
}
