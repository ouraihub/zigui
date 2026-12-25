// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const State = enum { A, B, C };
const Trigger = enum { X, Y, Z };
const Event = union(enum) { X: ?[]const u8, Y, Z };
const Rule = enum { permit, internal, conditional };
const Query = enum { can_fire, sync, task };
const options: fsm.Options = .{ .check_reachability = false };
const M = fsm.StateMachine(State, Trigger, usize, options);
const WithString = fsm.StateMachine(State, Event, usize, options);

fn record(calls: *usize, _: *const M.Transition) void {
    calls.* += 1;
}
fn recordString(calls: *usize, _: *const WithString.Transition) void {
    calls.* += 1;
}
fn allowed(_: *const usize, event: *const Event) bool {
    return event.X == null;
}

fn triggers(m: *const M, buf: *[3]Trigger, query: Query) ![]const Trigger {
    if (query == .sync) return m.permittedTriggers(buf);
    var task = m.permittedTriggersAsync(t.io, buf);
    return task.await(t.io);
}

fn plain(rule: Rule, query: Query) !void {
    var d = M.Definition.init(.A);
    switch (rule) {
        .permit => try d.permit(.A, .X, .B),
        .internal => try d.internal(.A, .X, record),
        .conditional => unreachable,
    }
    try d.seal();
    var calls: usize = 0;
    const m = try M.init(&d, &calls);
    if (query == .can_fire) {
        try t.expect(try m.canFire(.X));
    } else {
        var buf: [3]Trigger = undefined;
        try t.expectEqualSlices(Trigger, &.{.X}, try triggers(&m, &buf, query));
    }
    try t.expectEqual(0, calls);
    try t.expectEqual(.A, m.state());
}

fn parameterized(rule: Rule, query: Query) !void {
    var d = WithString.Definition.init(.A);
    switch (rule) {
        .permit => try d.permit(.A, .X, .B),
        .internal => try d.internal(.A, .X, recordString),
        .conditional => try d.permitIf(.A, .X, .B, allowed),
    }
    try d.seal();
    var calls: usize = 0;
    const m = try WithString.init(&d, &calls);
    if (query == .can_fire) {
        try t.expect(try m.canFireTag(.X));
    } else {
        var buf: [3]WithString.Trigger = undefined;
        const tags = if (query == .sync) try m.permittedTriggers(&buf) else blk: {
            var task = m.permittedTriggersAsync(t.io, &buf);
            break :blk try task.await(t.io);
        };
        try t.expectEqualSlices(WithString.Trigger, &.{.X}, tags);
    }
    try t.expectEqual(0, calls);
    try t.expectEqual(.A, m.state());
}

test "StateMachineFixture.WhenConfigurePermittedTransitionOnTriggerWithoutParameters_ThenStateMachineCanFireTrigger" {
    try plain(.permit, .can_fire);
}

test "StateMachineFixture.WhenConfigurePermittedTransitionOnTriggerWithoutParameters_ThenStateMachineCanEnumeratePermittedTriggers" {
    try plain(.permit, .task);
}

test "StateMachineFixture.WhenConfigurePermittedTransitionOnTriggerWithoutParameters_ThenStateMachineCanEnumeratePermittedTriggersLegacy" {
    try plain(.permit, .sync);
}

test "StateMachineFixture.WhenConfigurePermittedTransitionOnTriggerWithParameters_ThenStateMachineCanFireTrigger" {
    try parameterized(.permit, .can_fire);
}

test "StateMachineFixture.WhenConfigurePermittedTransitionOnTriggerWithParameters_ThenStateMachineCanEnumeratePermittedTriggers" {
    try parameterized(.permit, .task);
}

test "StateMachineFixture.WhenConfigurePermittedTransitionOnTriggerWithParameters_ThenStateMachineCanEnumeratePermittedTriggersLegacy" {
    try parameterized(.permit, .sync);
}

test "StateMachineFixture.WhenConfigureInternalTransitionOnTriggerWithoutParameters_ThenStateMachineCanFireTrigger" {
    try plain(.internal, .can_fire);
}

test "StateMachineFixture.WhenConfigureInternalTransitionOnTriggerWithoutParameters_ThenStateMachineCanEnumeratePermittedTriggers" {
    try plain(.internal, .task);
}

test "StateMachineFixture.WhenConfigureInternalTransitionOnTriggerWithoutParameters_ThenStateMachineCanEnumeratePermittedTriggersLegacy" {
    try plain(.internal, .sync);
}

test "StateMachineFixture.WhenConfigureInternalTransitionOnTriggerWithParameters_ThenStateMachineCanFireTrigger" {
    try parameterized(.internal, .can_fire);
}

test "StateMachineFixture.WhenConfigureInternalTransitionOnTriggerWithParameters_ThenStateMachineCanEnumeratePermittedTriggers" {
    try parameterized(.internal, .task);
}

test "StateMachineFixture.WhenConfigureInternalTransitionOnTriggerWithParameters_ThenStateMachineCanEnumeratePermittedTriggersLegacy" {
    try parameterized(.internal, .sync);
}

test "StateMachineFixture.WhenConfigureConditionallyPermittedTransitionOnTriggerWithParameters_ThenStateMachineCanFireTrigger" {
    try parameterized(.conditional, .can_fire);
}

test "StateMachineFixture.WhenConfigureConditionallyPermittedTransitionOnTriggerWithParameters_ThenStateMachineCanEnumeratePermittedTriggers" {
    try parameterized(.conditional, .task);
}

test "StateMachineFixture.WhenConfigureConditionallyPermittedTransitionOnTriggerWithParameters_ThenStateMachineCanEnumeratePermittedTriggersLegacy" {
    try parameterized(.conditional, .sync);
}

fn allDefined(query: Query) !void {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.internal(.A, .Y, record);
    try d.ignore(.A, .Z);
    try d.seal();
    var calls: usize = 0;
    const m = try M.init(&d, &calls);
    var buf: [3]Trigger = undefined;
    const list = try triggers(&m, &buf, query);
    for ([_]Trigger{ .X, .Y, .Z }) |trigger| {
        try t.expect(std.mem.findScalar(Trigger, list, trigger) != null);
    }
    try t.expectEqual(0, calls);
}

test "StateMachineFixture.PermittedTriggersIncludeAllDefinedTriggers" {
    try allDefined(.task);
}

test "StateMachineFixture.PermittedTriggersIncludeAllDefinedTriggersLegacy" {
    try allDefined(.sync);
}

test "StateMachineFixture.PermittedTriggersExcludeAllUndefinedTriggers" {
    try plain(.permit, .task);
}

test "StateMachineFixture.PermittedTriggersExcludeAllUndefinedTriggersLegacy" {
    try plain(.permit, .sync);
}

fn inherited(query: Query) !void {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .C);
    try d.substateOf(.B, .A);
    try d.permit(.B, .Y, .C);
    try d.seal();
    var calls: usize = 0;
    const parent = try M.init(&d, &calls);
    var child = try M.init(&d, &calls);
    child.setState(.B);
    var sub_buf: [3]Trigger = undefined;
    var super_buf: [3]Trigger = undefined;
    const sub = try triggers(&child, &sub_buf, query);
    const super = try triggers(&parent, &super_buf, query);
    for (super) |trigger| try t.expect(std.mem.findScalar(Trigger, sub, trigger) != null);
    try t.expect(std.mem.findScalar(Trigger, sub, .X) != null);
    try t.expect(std.mem.findScalar(Trigger, super, .X) != null);
    try t.expect(std.mem.findScalar(Trigger, sub, .Y) != null);
    try t.expect(std.mem.findScalar(Trigger, super, .Y) == null);
}

test "StateMachineFixture.PermittedTriggersIncludeAllInheritedTriggers" {
    try inherited(.task);
}

test "StateMachineFixture.PermittedTriggersIncludeAllInheritedTriggersLegacy" {
    try inherited(.sync);
}

fn allow() fsm.CallbackError!bool {
    return true;
}
fn asyncGuard(_: *const usize, _: *const Trigger, io: std.Io) M.GuardTask {
    return io.async(allow, .{});
}
fn destination() fsm.CallbackError!State {
    return .B;
}
fn asyncSelector(_: *const usize, _: *const Trigger, io: std.Io) M.SelectorTask {
    return io.async(destination, .{});
}

// DIFF: AsyncRequired carries no message mentioning state 'B' or GetPermittedTriggersAsync.
test "StateMachineFixture.PermittedTriggersWithAsyncGuardsInSuperstateThrowSynchronously" {
    var d = M.Definition.init(.B);
    try d.substateOf(.B, .C);
    try d.permit(.B, .Y, .A);
    try d.permitIfAsync(.C, .X, .A, asyncGuard);
    try d.seal();
    var calls: usize = 0;
    const m = try M.init(&d, &calls);
    var buf: [3]Trigger = undefined;
    try t.expectError(error.AsyncRequired, m.permittedTriggers(&buf));
    try t.expectEqual(.B, m.state());
    const list = try triggers(&m, &buf, .task);
    try t.expect(std.mem.findScalar(Trigger, list, .X) != null);
    try t.expect(std.mem.findScalar(Trigger, list, .Y) != null);
}

test "StateMachineFixture.PermittedTriggersIgnoreAsyncGuardsOutsideCurrentStateHierarchy" {
    var d = M.Definition.init(.A);
    try d.permit(.A, .X, .B);
    try d.permitIfAsync(.B, .Y, .C, asyncGuard);
    try d.seal();
    var calls: usize = 0;
    const m = try M.init(&d, &calls);
    var buf: [3]Trigger = undefined;
    try t.expectEqualSlices(Trigger, &.{.X}, try m.permittedTriggers(&buf));
}

test "StateMachineFixture.PermittedTriggersSupportAsyncDynamicDestinationsWithSynchronousGuards" {
    var d = M.Definition.init(.A);
    try d.permitDynamicAsync(.A, .X, asyncSelector);
    try d.seal();
    var calls: usize = 0;
    const m = try M.init(&d, &calls);
    var buf: [3]Trigger = undefined;
    try t.expectEqualSlices(Trigger, &.{.X}, try m.permittedTriggers(&buf));
}

test "StateMachineFixture.ToString_WhenAsyncGuardsArePresent_DoesNotThrow" {
    var d = M.Definition.init(.A);
    try d.permitIfAsync(.A, .X, .B, asyncGuard);
    try d.seal();
    var calls: usize = 0;
    const m = try M.init(&d, &calls);
    var buf: [3]Trigger = undefined;
    try t.expectEqual(.A, m.state());
    try t.expectEqualSlices(Trigger, &.{.X}, try triggers(&m, &buf, .task));
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try m.writeDescription(t.io, &writer);
    const expected = "StateMachine { State = A, PermittedTriggers = { X }}";
    try t.expectEqualStrings(expected, writer.buffered());
}

test "StateMachineFixture.GetDetailedPermittedTriggers_ReturnsTriggerWithoutParameters" {
    var d = M.Definition.init(.B);
    try d.permit(.B, .X, .A);
    try d.seal();
    var calls: usize = 0;
    const m = try M.init(&d, &calls);
    var buf: [3]M.Info.TriggerInfo = undefined;
    var task = m.getDetailedPermittedTriggers(t.io, &buf);
    const list = try task.await(t.io);
    try t.expectEqual(1, list.len);
    try t.expectEqual(.X, list[0].value);
    try t.expect(!list[0].hasParameters());
}
test "StateMachineFixture.GetDetailedPermittedTriggers_ReturnsTriggerWithParameters" {
    const Input = union(enum) { X: i32, Y, Z };
    const WithInt = fsm.StateMachine(State, Input, void, options);
    var d = WithInt.Definition.init(.B);
    try d.permit(.B, .X, .A);
    try d.seal();
    var ctx: void = {};
    const m = try WithInt.init(&d, &ctx);
    var buf: [3]WithInt.Info.TriggerInfo = undefined;
    var task = m.getDetailedPermittedTriggers(t.io, &buf);
    const details = try task.await(t.io);
    try t.expectEqual(1, details.len);
    const info = details[0];
    try t.expectEqual(.X, info.value);
    try t.expect(info.hasParameters());
    try t.expectEqual(1, info.parameterTypes().len);
    try t.expectEqualStrings("i32", info.parameterTypes()[0]);
}
