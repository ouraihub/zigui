const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const S = enum { a, b, c };
const T = enum { next, reset };
const M = fsm.StateMachine(S, T, void, .{ .max_transitions = 2 });
const Dynamic = fsm.StateMachine(S, T, void, .{ .mode = .dynamic });

fn noop(_: *void, _: *const M.Transition) void {}

test "configuration rejects conflicts without losing earlier rules" {
    var d = M.Definition.init(.a);
    var ctx: void = {};
    try t.expectError(error.NotSealed, M.init(&d, &ctx));
    try t.expectError(error.SelfTransition, d.permit(.a, .next, .a));
    try d.onEnter(.b, noop);
    try d.permit(.a, .next, .b);
    try t.expectError(error.DuplicateRule, d.ignore(.a, .next));
    try t.expectError(error.UnreachableState, d.seal());
    try d.permit(.b, .next, .c);
    try t.expectError(error.TableFull, d.permit(.c, .reset, .a));
    try d.seal();
    try t.expectError(error.Frozen, d.ignore(.c, .reset));
    try t.expectError(error.Frozen, d.onExit(.c, noop));
    try t.expectError(error.Frozen, d.substateOf(.a, .b));
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.next);
    _ = try m.fire(.next);
    try t.expectEqual(.c, m.state());
    try t.expectEqual(.not_permitted, try m.tryFire(.reset));
}

test "single parent and cycle checks preserve the tree" {
    var d = M.Definition.init(.a);
    try d.substateOf(.a, .b);
    try d.substateOf(.b, .c);
    try t.expectError(error.DuplicateParent, d.substateOf(.a, .c));
    try t.expectError(error.HierarchyCycle, d.substateOf(.c, .a));
    try t.expectError(error.HierarchyCycle, d.substateOf(.c, .c));
    try d.seal();
    var ctx: void = {};
    const m = try M.init(&d, &ctx);
    try t.expect(m.isInState(.b) and m.isInState(.c));
}

test "dynamic definition is shared without sharing state" {
    var d = Dynamic.Definition.initDynamic(.a, t.allocator);
    defer d.deinit();
    try d.permit(.a, .next, .b);
    try d.permit(.b, .next, .c);
    try d.permit(.c, .reset, .a);
    try d.seal();
    var ctx: void = {};
    var m = try Dynamic.init(&d, &ctx);
    const other = try Dynamic.init(&d, &ctx);
    _ = try m.fire(.next);
    try t.expectEqual(.b, m.state());
    try t.expectEqual(.a, other.state());
    _ = try m.fire(.next);
    try t.expectEqual(.ok, try m.fire(.reset));
    try t.expectEqual(.a, m.state());
}

test "allocation failure never links a nonexistent rule" {
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var d = Dynamic.Definition.initDynamic(.a, failing.allocator());
    defer d.deinit();
    try t.expectError(error.OutOfMemory, d.permit(.a, .next, .b));
    try d.substateOf(.a, .b);
    try d.substateOf(.b, .c);
    try d.seal();
    var ctx: void = {};
    var m = try Dynamic.init(&d, &ctx);
    try t.expectEqual(.not_permitted, try m.tryFire(.next));
}
