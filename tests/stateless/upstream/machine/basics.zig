// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c };
const Trigger = enum { x, y, z };
const M = fsm.StateMachine(State, Trigger, Context, .{ .check_reachability = false });
const Context = struct { state: State = .b, count: usize = 0 };

fn count(ctx: *Context, _: *const M.Transition) void {
    ctx.count += 1;
}
fn readState(ctx: *const Context) State {
    return ctx.state;
}
fn writeState(ctx: *Context, s: State) void {
    ctx.state = s;
    ctx.count += 1;
}

const simple = M.define(.a, struct {
    fn configure(d: *M.Definition) M.ConfigError!void {
        try d.permit(.a, .x, .b);
        try d.permit(.b, .x, .c);
        try d.substateOf(.b, .c);
        try d.ignore(.c, .y);
    }
}.configure);

// CLR: Zig requires enum markers, not reference-type states and triggers.
test "StateMachineFixture.CanUseReferenceTypeMarkers" {
    var ctx: Context = .{};
    var m = try M.init(&simple, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.b, m.state());
}

test "StateMachineFixture.CanUseValueTypeMarkers" {
    var ctx: Context = .{};
    var d = M.Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.seal();
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.b, m.state());
}

test "StateMachineFixture.InitialStateIsCurrent" {
    var ctx: Context = .{};
    const d = M.define(.b, struct {
        fn configure(_: *M.Definition) M.ConfigError!void {}
    }.configure);
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.b, m.state());
}

test "StateMachineFixture.StateCanBeStoredExternally" {
    var ctx: Context = .{ .state = .b };
    const d = M.define(.b, struct {
        fn configure(d: *M.Definition) M.ConfigError!void {
            try d.permit(.b, .x, .c);
        }
    }.configure);
    var m = try M.initExternal(&d, &ctx, &ctx.state);
    try t.expectEqual(.b, m.state());
    _ = try m.fire(.x);
    try t.expectEqual(.c, ctx.state);
}

test "StateMachineFixture.StateMutatorShouldBeCalledOnlyOnce" {
    var ctx: Context = .{};
    const d = M.define(.b, struct {
        fn configure(d: *M.Definition) M.ConfigError!void {
            try d.permit(.b, .x, .c);
        }
    }.configure);
    var m = try M.initWithAccessors(&d, &ctx, .{ .get = readState, .set = writeState });
    _ = try m.fire(.x);
    try t.expectEqual(.c, ctx.state);
    try t.expectEqual(1, ctx.count);
}

test "StateMachineFixture.SubstateIsIncludedInCurrentState" {
    var ctx: Context = .{};
    var d = M.Definition.init(.b);
    try d.substateOf(.b, .c);
    try d.seal();
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.b, m.state());
    try t.expect(m.isInState(.c));
}

test "StateMachineFixture.WhenInSubstate_TriggerIgnoredInSuperstate_RemainsInSubstate" {
    var ctx: Context = .{};
    const d = M.define(.b, struct {
        fn configure(d: *M.Definition) M.ConfigError!void {
            try d.substateOf(.b, .c);
            try d.ignore(.c, .x);
        }
    }.configure);
    var m = try M.init(&d, &ctx);
    try t.expectEqual(.ignored, try m.fire(.x));
    try t.expectEqual(.b, m.state());
}

test "StateMachineFixture.WhenInSubstate_TriggerSuperStateTwiceToSameSubstate_DoesNotReenterSubstate" {
    var ctx: Context = .{};
    const d = M.define(.a, struct {
        fn configure(d: *M.Definition) M.ConfigError!void {
            try d.substateOf(.a, .c);
            try d.substateOf(.b, .c);
            try d.onEnter(.b, count);
            try d.permit(.c, .x, .b);
        }
    }.configure);
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    _ = try m.fire(.x);
    try t.expectEqual(@as(usize, 1), ctx.count);
}
