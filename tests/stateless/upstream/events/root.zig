// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");

comptime {
    _ = @import("internal.zig");
    _ = @import("subscriptions.zig");
    _ = @import("triggers.zig");
}

const State = enum { a, b, c };
const Event = enum { x, y };
const Log = struct {
    bytes: [32]u8 = undefined,
    len: usize = 0,

    fn add(log: *Log, c: u8) void {
        log.bytes[log.len] = c;
        log.len += 1;
    }
    fn expect(log: *const Log, expected: []const u8) !void {
        try t.expectEqualStrings(expected, log.bytes[0..log.len]);
    }
};
const M = fsm.StateMachine(State, Event, Log, .{ .check_reachability = false });
fn life(comptime code: u8) M.LifecycleAction {
    return struct {
        fn record(log: *Log) void {
            log.add(code);
        }
    }.record;
}
fn action(comptime code: u8) M.Action {
    return struct {
        fn record(log: *Log, _: *const M.Transition) void {
            log.add(code);
        }
    }.record;
}

fn lifecycle(activate: bool, deactivate: bool) !M.Definition {
    var d = M.Definition.init(.a);
    try d.substateOf(.a, .c);
    if (activate) {
        try d.onActivate(.a, life('A'));
        try d.onActivate(.c, life('C'));
    }
    if (deactivate) {
        try d.onDeactivate(.a, life('a'));
        try d.onDeactivate(.c, life('c'));
    }
    try d.onTransitioned(action('T'));
    try d.onTransitionCompleted(action('D'));
    try d.seal();
    return d;
}

test "ActiveStatesFixture.WhenActivate" {
    const d = try lifecycle(true, false);
    var log: Log = .{};
    var m = try M.init(&d, &log);
    try m.activate();
    try log.expect("CA");
}

// The upstream case calls Activate once, despite its name.
test "ActiveStatesFixture.WhenActivateIsIdempotent" {
    const d = try lifecycle(true, false);
    var log: Log = .{};
    var m = try M.init(&d, &log);
    try m.activate();
    try t.expectEqual(2, log.len);
}

test "ActiveStatesFixture.WhenDeactivate" {
    const d = try lifecycle(false, true);
    var log: Log = .{};
    var m = try M.init(&d, &log);
    try m.activate();
    try m.deactivate();
    try log.expect("ac");
}

test "ActiveStatesFixture.WhenDeactivateIsIdempotent" {
    const d = try lifecycle(false, true);
    var log: Log = .{};
    var m = try M.init(&d, &log);
    try m.activate();
    try m.deactivate();
    try log.expect("ac");
    log.len = 0;
    try m.activate();
    try log.expect("");
}

fn roundTrip(siblings: bool) !void {
    var d = M.Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.permit(.b, .y, .a);
    inline for ([_]State{ .a, .b, .c }, "ABC", "abc") |s, up, down| {
        try d.onActivate(s, life(up));
        try d.onDeactivate(s, life(down));
    }
    if (siblings) {
        try d.substateOf(.a, .c);
        try d.substateOf(.b, .c);
    } else {
        try d.onEnter(.a, action('1'));
        try d.onExit(.a, action('x'));
        try d.onEnter(.b, action('2'));
        try d.onExit(.b, action('y'));
        try d.onTransitioned(action('T'));
        try d.onTransitionCompleted(action('D'));
    }
    try d.seal();
    var log: Log = .{};
    var m = try M.init(&d, &log);
    try m.activate();
    _ = try m.fire(.x);
    _ = try m.fire(.y);
    try log.expect(if (siblings) "CA" else "AxT2DyT1D");
}

test "ActiveStatesFixture.WhenTransitioning" {
    try roundTrip(false);
}
test "ActiveStatesFixture.WhenTransitioningWithinSameSuperstate" {
    try roundTrip(true);
}

fn nested(comptime immediate: bool, comptime advance: bool, expected: []const u8) !void {
    const Ctx = struct {
        const Self = @This();
        const Machine = fsm.StateMachine(State, Event, Self, .{
            .firing_mode = if (immediate) .immediate else .queued,
            .check_reachability = false,
        });
        log: Log = .{},
        machine: *Machine = undefined,
        err: ?fsm.FireError = null,
        fn mark(comptime c: u8) Machine.Action {
            return struct {
                fn run(ctx: *Self, _: *const Machine.Transition) void {
                    ctx.log.add(c);
                }
            }.run;
        }
        fn enterB(ctx: *Self, _: *const Machine.Transition) void {
            if (advance) ctx.log.add('B');
            _ = ctx.machine.fire(if (advance) .x else .y) catch |err| {
                ctx.err = err;
                return;
            };
            if (!advance) ctx.log.add('B');
        }
    };
    var d = Ctx.Machine.Definition.init(.a);
    try d.onEnter(.a, Ctx.mark('A'));
    try d.onExit(.a, Ctx.mark('a'));
    try d.permit(.a, .x, .b);
    try d.onEnter(.b, Ctx.enterB);
    try d.onExit(.b, Ctx.mark('b'));
    if (advance) {
        try d.permit(.b, .x, .c);
        try d.onEnter(.c, Ctx.mark('C'));
        try d.onExit(.c, Ctx.mark('c'));
        try d.permit(.c, .x, .a);
    } else try d.permit(.b, .y, .a);
    try d.seal();
    var ctx: Ctx = .{};
    var m = try Ctx.Machine.init(&d, &ctx);
    ctx.machine = &m;
    _ = try m.fire(.x);
    if (ctx.err) |err| return err;
    try ctx.log.expect(expected);
    try t.expectEqual(if (advance) State.c else State.a, m.state());
}

test "FiringModesFixture.ImmediateEntryAProcessedBeforeEnterB" {
    try nested(true, false, "abAB");
}
test "FiringModesFixture.QueuedEntryAProcessedAfterEnterB" {
    try nested(false, false, "aBbA");
}
test "FiringModesFixture.ImmediateFiringOnEntryEndsUpInCorrectState" {
    try nested(true, true, "aBbC");
}
