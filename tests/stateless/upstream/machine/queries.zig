// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c };
const Trigger = enum { x, y, z };
const Context = struct { first: bool = true, second: bool = false };
const M = fsm.StateMachine(State, Trigger, Context, .{ .check_reachability = false });
fn denied(c: *const Context, _: *const Trigger) bool {
    return c.second;
}
fn allowed(c: *const Context, _: *const Trigger) bool {
    return c.first;
}
const closed = [_]M.GuardClause{
    .{ .condition = .{ .sync = allowed }, .name = "1" },
    .{ .condition = .{ .sync = denied }, .name = "2" },
};
fn future(c: *const Context, _: *const Trigger, io: std.Io) M.GuardTask {
    return io.async(struct {
        fn run(ctx: *const Context) fsm.CallbackError!bool {
            return ctx.first;
        }
    }.run, .{c});
}
const Query = enum { parent, duplicate, guard, multi, closed, open, mixed };
fn query(kind: Query, asynchronous: bool, expected: []const Trigger) !void {
    var d = M.Definition.init(.b);
    var ctx: Context = .{};
    switch (kind) {
        .parent, .duplicate => {
            try d.permit(.a, .z, .b);
            try d.substateOf(.b, .c);
            try d.permit(.b, .x, .a);
            if (kind == .parent) try d.permit(.c, .y, .a) else try d.permit(.c, .x, .b);
        },
        .guard => try d.permitIf(.b, .x, .a, denied),
        .multi => try d.permitAll(.b, .x, .a, &closed),
        .closed, .open, .mixed => {
            ctx.first = kind != .closed;
            try d.permitIfAsync(.b, .x, .a, future);
            if (kind == .mixed) try d.permitIf(.b, .y, .c, denied);
        },
    }
    try d.seal();
    const m = try M.init(&d, &ctx);
    var buf: [3]Trigger = undefined;
    if (asynchronous) {
        var result = m.permittedTriggersAsync(t.io, &buf);
        try t.expectEqualSlices(Trigger, expected, try result.await(t.io));
    } else if (kind == .closed or kind == .open or kind == .mixed) {
        try t.expectError(error.AsyncRequired, m.permittedTriggers(&buf));
    } else try t.expectEqualSlices(Trigger, expected, try m.permittedTriggers(&buf));
}
test "StateMachineFixture.PermittedTriggersIncludeSuperstatePermittedTriggers" {
    try query(.parent, true, &.{ .x, .y });
}
test "StateMachineFixture.PermittedTriggersIncludeSuperstatePermittedTriggersLegacy" {
    try query(.parent, false, &.{ .x, .y });
}
test "StateMachineFixture.PermittedTriggersAreDistinctValues" {
    try query(.duplicate, true, &.{.x});
}
test "StateMachineFixture.PermittedTriggersAreDistinctValuesLegacy" {
    try query(.duplicate, false, &.{.x});
}
test "StateMachineFixture.AcceptedTriggersRespectGuards" {
    try query(.guard, true, &.{});
}
test "StateMachineFixture.AcceptedTriggersRespectGuardsLegacy" {
    try query(.guard, false, &.{});
}
test "StateMachineFixture.AcceptedAsyncTriggersRespectGuards" {
    try query(.closed, true, &.{});
}
// DIFF: Typed AsyncRequired replaces the exception message naming GetPermittedTriggersAsync.
test "StateMachineFixture.AcceptedAsyncTriggersRespectGuardsLegacy" {
    try query(.closed, false, &.{});
}
test "StateMachineFixture.AcceptedValidAsyncTriggersRespectGuards" {
    try query(.open, true, &.{.x});
}
// DIFF: Typed AsyncRequired replaces the exception message naming GetPermittedTriggersAsync.
test "StateMachineFixture.AcceptedValidAsyncTriggersRespectGuardsLegacy" {
    try query(.open, false, &.{});
}
test "StateMachineFixture.AcceptedOneValidAsyncAndSyncTriggersRespectGuards" {
    try query(.mixed, true, &.{.x});
}
// DIFF: Typed AsyncRequired replaces the exception message naming GetPermittedTriggersAsync.
test "StateMachineFixture.AcceptedOneValidAsyncAndSyncTriggersRespectGuardsLegacy" {
    try query(.mixed, false, &.{});
}
test "StateMachineFixture.AcceptedTriggersRespectMultipleGuards" {
    try query(.multi, true, &.{});
}
test "StateMachineFixture.AcceptedTriggersRespectMultipleGuardsLegacy" {
    try query(.multi, false, &.{});
}
fn choose(one: M.Guard, two: M.Guard) !void {
    var d = M.Definition.init(.b);
    try d.permitIf(.b, .x, .a, one);
    try d.permitIf(.b, .x, .c, two);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.c, m.state());
}
test "StateMachineFixture.WhenDiscriminatedByGuard_ChoosesPermitedTransition" {
    try choose(denied, allowed);
}
test "StateMachineFixture.WhenDiscriminatedByMultiConditionGuard_ChoosesPermitedTransition" {
    var d = M.Definition.init(.b);
    try d.permitAll(.b, .x, .a, &closed);
    try d.permitAll(.b, .x, .c, &.{
        .{ .condition = .{ .sync = allowed }, .name = "1" },
        .{ .condition = .{ .sync = allowed }, .name = "2" },
    });
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.c, m.state());
}
