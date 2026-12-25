// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { A, B };
const One = struct { i32 };
const Two = struct { i32, []const u8 };
const Three = struct { i32, []const u8, bool };

// Record which guards the query evaluated, not an emulation of .NET's unmet-guard list.
const Trace = struct {
    names: [2][]const u8 = undefined,
    len: usize = 0,

    fn record(self: *Trace, name: []const u8) void {
        self.names[self.len] = name;
        self.len += 1;
    }
};

fn Query(comptime Args: type) type {
    const Event = union(enum) { X: Args };
    const M = fsm.StateMachine(State, Event, *Trace, .{});
    return struct {
        fn zero(_: *const *Trace, event: *const Event) bool {
            return event.X[0] == 0;
        }
        fn matches(_: *const *Trace, event: *const Event) bool {
            const args = event.X;
            return args[0] == 1 and (Args == One or std.mem.eql(u8, args[1], "X")) and
                (Args != Three or args[2]);
        }
        fn differs(_: *const *Trace, event: *const Event) bool {
            const args = event.X;
            return args[0] != 1 and (Args == One or std.mem.eql(u8, args[1], "Y")) and
                (Args != Three or !args[2]);
        }
        fn omitted(guard: M.Guard, expected: bool) !void {
            var d = M.Definition.init(.A);
            try d.permitIf(.A, .X, .B, guard);
            try d.seal();
            var trace: Trace = .{};
            var ctx = &trace;
            const m = try M.init(&d, &ctx);
            try t.expectEqual(expected, try m.canFireTag(.X));
        }
        fn check(guard: M.Guard, args: Args, expected: bool) !void {
            var d = M.Definition.init(.A);
            try d.permitIf(.A, .X, .B, guard);
            try d.seal();
            var trace: Trace = .{};
            var ctx = &trace;
            const m = try M.init(&d, &ctx);
            try t.expectEqual(expected, try m.canFire(.{ .X = args }));
            try t.expectEqual(.A, m.state());
        }

        // Both original predicates test X despite the second label saying Y. Neither uses b.
        fn first(ctx: *const *Trace, event: *const Event) bool {
            ctx.*.record(if (Args == One) "i equal to 1" else if (Args == Two)
                "i equal to 1 and s equal to 'X'"
            else
                "i equal to 1 and s equal to 'X' and boolean is true");
            return event.X[0] == 1 and (Args == One or std.mem.eql(u8, event.X[1], "X"));
        }
        fn second(ctx: *const *Trace, event: *const Event) bool {
            ctx.*.record(if (Args == One) "i equal to 2" else if (Args == Two)
                "i equal to 2 and s equal to 'Y'"
            else
                "i equal to 2 and s equal to 'Y' and boolean is true");
            return event.X[0] == 2 and (Args == One or std.mem.eql(u8, event.X[1], "X"));
        }
        fn alternatives(args: Args, expected: bool, names: [2][]const u8) !void {
            var d = M.Definition.init(.A);
            const left = [_]M.GuardClause{.{ .condition = .{ .sync = first }, .name = names[0] }};
            const right = [_]M.GuardClause{.{ .condition = .{ .sync = second }, .name = names[1] }};
            try d.permitAll(.A, .X, .B, &left);
            try d.permitAll(.A, .X, .B, &right);
            try d.seal();
            var trace: Trace = .{};
            var ctx = &trace;
            const m = try M.init(&d, &ctx);
            var report: M.Diagnostics = undefined;
            try t.expectEqual(expected, try m.canFireDetailed(.{ .X = args }, &report));
            const unmet = report.unmet().?;
            try t.expectEqual(if (expected) @as(usize, 0) else names.len, unmet.len);
            if (!expected) {
                for (names, unmet) |name, actual| try t.expectEqualStrings(name, actual);
            }
            try t.expectEqual(names.len, trace.len);
            for (names, trace.names) |name, actual| try t.expectEqualStrings(name, actual);
            try t.expectEqual(.A, m.state());
        }
    };
}

const Q1 = Query(One);
const Q2 = Query(Two);
const Q3 = Query(Three);

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_On_Default_Value_And_Trigger_Parameters_Are_Omitted_Returns_True" {
    try Q1.omitted(Q1.zero, true);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_On_Non_Default_Value_And_Trigger_Parameters_Are_Omitted_Returns_False" {
    try Q1.omitted(Q1.matches, false);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_And_One_Trigger_Parameter_Is_Used_And_Condition_Is_Met_Returns_True" {
    try Q1.check(Q1.matches, .{1}, true);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_And_One_Trigger_Parameter_Is_Used_And_Condition_Is_NotMet_Returns_False" {
    try Q1.check(Q1.differs, .{1}, false);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_And_Two_Trigger_Parameters_Are_Used_And_Condition_Is_Met_Returns_True" {
    try Q2.check(Q2.matches, .{ 1, "X" }, true);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_And_Two_Trigger_Parameters_Are_Used_And_Condition_Is_Not_Met_Returns_False" {
    try Q2.check(Q2.differs, .{ 1, "X" }, false);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_And_Three_Trigger_Parameters_Are_Used_And_Condition_Is_Met_Returns_True" {
    try Q3.check(Q3.matches, .{ 1, "X", true }, true);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Conditional_And_Three_Trigger_Parameters_Are_Used_And_Condition_Is_Not_Met_Returns_False" {
    try Q3.check(Q3.differs, .{ 1, "X", true }, false);
}

const one_labels = [2][]const u8{ "i equal to 1", "i equal to 2" };
const two_labels = [2][]const u8{
    "i equal to 1 and s equal to 'X'",
    "i equal to 2 and s equal to 'Y'",
};
const three_labels = [2][]const u8{
    "i equal to 1 and s equal to 'X' and boolean is true",
    "i equal to 2 and s equal to 'Y' and boolean is true",
};

test "StateMachineFixture.CanFire_When_Transition_Is_Contidional_And_Has_One_Trigger_Parameter_And_A_Guard_Condition_Is_Met_Returns_Empty_Collection" {
    try Q1.alternatives(.{1}, true, one_labels);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Contidional_And_Has_One_Trigger_Parameter_And_No_Guard_Conditions_Are_Met_Returns_Guard_Conditions" {
    try Q1.alternatives(.{3}, false, one_labels);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Contidional_And_Has_Two_Trigger_Parameters_And_A_Guard_Condition_Is_Met_Returns_Empty_Collection" {
    try Q2.alternatives(.{ 1, "X" }, true, two_labels);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Contidional_And_Has_Two_Trigger_Parameters_And_No_Guard_Conditions_Are_Met_Returns_Guard_Conditions" {
    try Q2.alternatives(.{ 3, "Z" }, false, two_labels);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Contidional_And_Has_Three_Trigger_Parameters_And_A_Guard_Condition_Is_Met_Returns_Empty_Collection" {
    try Q3.alternatives(.{ 1, "X", true }, true, three_labels);
}

test "StateMachineFixture.CanFire_When_Transition_Is_Contidional_And_Has_Three_Trigger_Parameters_And_No_Guard_Conditions_Are_Met_Returns_Guard_Conditions" {
    try Q3.alternatives(.{ 3, "Z", false }, false, three_labels);
}

const Trigger = enum { X };
const Plain = fsm.StateMachine(State, Trigger, void, .{ .check_reachability = false });
fn fails(_: *const void, _: *const Trigger) bool {
    return false;
}
fn passes(_: *const void, _: *const Trigger) bool {
    return true;
}

test "StateMachineFixture.CanFire_GetUnmetGuardDescriptionsIfGuardFails" {
    var d = Plain.Definition.init(.A);
    try d.permitAll(.A, .X, .B, &.{.{
        .condition = .{ .sync = fails },
        .description = "Guard failed",
    }});
    try d.seal();
    var ctx: void = {};
    var m = try Plain.init(&d, &ctx);
    var report: Plain.Diagnostics = undefined;
    try t.expect(!try m.canFireDetailed(.X, &report));
    try t.expectEqualStrings("Guard failed", report.unmet().?[0]);
    try t.expectEqual(.guard_rejected, try m.tryFire(.X));
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.CanFire_GetNullUnmetGuardDescriptionsIfInvalidTrigger" {
    var d = Plain.Definition.init(.A);
    try d.seal();
    var ctx: void = {};
    var m = try Plain.init(&d, &ctx);
    var report: Plain.Diagnostics = undefined;
    try t.expect(!try m.canFireDetailed(.X, &report));
    try t.expect(report.unmet() == null);
    try t.expectEqual(.not_permitted, try m.tryFire(.X));
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.CanFire_GetEmptyUnmetGuardDescriptionsIfValidTrigger" {
    var d = Plain.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.seal();
    var ctx: void = {};
    const m = try Plain.init(&d, &ctx);
    var report: Plain.Diagnostics = undefined;
    try t.expect(try m.canFireDetailed(.X, &report));
    try t.expectEqual(0, report.unmet().?.len);
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.CanFire_GetEmptyUnmetGuardDescriptionsIfGuardPasses" {
    var d = Plain.Definition.init(.A);
    try d.permitAll(.A, .X, .B, &.{.{ .condition = .{ .sync = passes }, .name = "Guard passed" }});
    try d.seal();
    var ctx: void = {};
    const m = try Plain.init(&d, &ctx);
    var report: Plain.Diagnostics = undefined;
    try t.expect(try m.canFireDetailed(.X, &report));
    try t.expectEqual(0, report.unmet().?.len);
    try t.expectEqual(.A, m.state());
}
