// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const fsm = @import("zigui_stateless");
pub const State = enum { A, B, C, D };
pub const Event = union(enum) { X: i32, Y: []const u8, Z };
pub const M = fsm.StateMachine(State, Event, usize, .{ .check_reachability = false });
pub const Scenario = enum {
    empty,
    simple,
    two,
    anonymous,
    described,
    named,
    overridden,
    dynamic,
    dynamic_async,
    parameter,
    parameter_async,
    hints,
    hints_async,
    ignore,
    entry,
    group,
};
fn always(_: *const usize, _: *const Event) bool {
    return true;
}
fn pick(_: *const usize, _: *const Event) State {
    return .B;
}
fn parameter(_: *const usize, event: *const Event) State {
    return if (event.X == 1) .B else .C;
}
fn task(comptime selector: M.Selector) M.AsyncSelector {
    return struct {
        fn run(ctx: *const usize, event: *const Event, io: std.Io) M.SelectorTask {
            return io.async(result, .{selector(ctx, event)});
        }
        fn result(value: State) fsm.CallbackError!State {
            return value;
        }
    }.run;
}
pub fn enter(ctx: *usize, _: *const M.Transition) void {
    ctx.* += 1;
}
pub fn definition(scenario: Scenario) !M.Definition {
    var d = M.Definition.init(.A);
    switch (scenario) {
        .empty => {},
        .simple => try d.permit(.A, .X, .B),
        .two, .group => {
            try d.permit(.A, .X, .B);
            try d.permit(.A, .Y, .C);
            if (scenario == .group) {
                try d.substateOf(.B, .D);
                try d.substateOf(.C, .D);
                try d.onEnter(.A, enter);
                try d.describeHook(.{ .description = "EnterA" });
                try d.onExit(.A, enter);
                try d.describeHook(.{ .description = "ExitA" });
                try d.onEnter(.D, enter);
                try d.describeHook(.{ .description = "EnterD" });
            }
        },
        .anonymous => try d.permitIf(.A, .X, .B, always),
        .described => try d.permitAll(.A, .X, .B, &.{.{
            .condition = .{ .sync = always },
            .description = "description",
        }}),
        .named => try d.permitAll(.A, .X, .B, &.{.{
            .condition = .{ .sync = always },
            .name = "IsTrue",
        }}),
        .overridden => try d.permitAll(.A, .X, .B, &.{.{
            .condition = .{ .sync = always },
            .name = "IsTrue",
            .description = "description",
        }}),
        .dynamic => try d.permitDynamic(.A, .X, pick),
        .dynamic_async => try d.permitDynamicAsync(.A, .X, task(pick)),
        .parameter => try d.permitDynamic(.A, .X, parameter),
        .parameter_async => try d.permitDynamicAsync(.A, .X, task(parameter)),
        .hints, .hints_async => {
            if (scenario == .hints) {
                try d.permitDynamic(.A, .X, pick);
            } else try d.permitDynamicAsync(.A, .X, task(pick));
            try d.describeRule(.{
                .name = if (scenario == .hints) "DestinationSelector" else "Function",
                .destinations = &.{
                    .{ .state = .B, .criterion = "ChoseB" },
                    .{ .state = .C, .criterion = "ChoseC" },
                },
            });
        },
        .ignore => {
            try d.ignore(.A, .Y);
            try d.permit(.A, .X, .B);
        },
        .entry => {
            try d.onEnter(.A, enter);
            try d.describeHook(.{ .description = "OnEntry" });
            try d.permit(.A, .X, .B);
            try d.permitAll(.A, .Y, .C, &.{.{
                .condition = .{ .sync = always },
                .description = "IsTriggerY",
            }});
            try d.permitAll(.A, .Z, .B, &.{.{
                .condition = .{ .sync = always },
                .description = "IsTriggerZ",
            }});
            try d.onEnterFrom(.B, .X, enter);
            try d.describeHook(.{ .description = "BX" });
            try d.onEnterFrom(.C, .Y, enter);
            try d.describeHook(.{ .name = "TestEntryActionString" });
        },
    }
    try d.seal();
    return d;
}
