// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const S = enum { A, B, C, D };
const E = enum { x, y };
const M = fsm.StateMachine(S, E, C, .{ .check_reachability = false });
const C = struct {
    log: [32]u8 = undefined,
    len: usize = 0,
    machine: *M = undefined,
    queued: bool = false,
    fn mark(c: *C, byte: u8) void {
        c.log[c.len] = byte;
        c.len += 1;
    }
};
fn action(comptime code: u8) M.Action {
    return struct {
        fn run(c: *C, tr: *const M.Transition) void {
            c.mark(code);
            if (code == '>' or code == '=') {
                c.mark(@tagName(tr.from)[0]);
                c.mark(@tagName(tr.to)[0]);
            }
        }
    }.run;
}
fn deferAction(comptime code: u8) M.AsyncAction {
    return struct {
        fn run(c: *C, tr: *const M.Transition, io: std.Io) M.Task {
            return io.async(work, .{ c, tr });
        }
        fn work(c: *C, tr: *const M.Transition) fsm.CallbackError!void {
            action(code)(c, tr);
        }
    }.run;
}
fn chain(expected: S, asynchronous: bool, notify: bool) !void {
    var d = M.Definition.init(.A);
    try d.permit(.A, .x, .B);
    try d.substateOf(.C, .B);
    try d.substateOf(.D, .C);
    if (expected != .B) try d.initialTransition(.B, .C);
    if (expected != .C) try d.initialTransition(.C, .D);
    inline for ([_]S{ .A, .B, .C, .D }, "ABCD") |s, code| try d.onEnter(s, action(code));
    if (notify) {
        try d.onExit(.A, action('a'));
        if (asynchronous) {
            try d.onTransitionedAsync(deferAction('>'));
            try d.onTransitionCompletedAsync(deferAction('='));
        } else {
            try d.onTransitioned(action('>'));
            try d.onTransitionCompleted(action('='));
        }
    }
    try d.seal();
    var ctx: C = .{};
    var m = try M.init(&d, &ctx);
    if (asynchronous) {
        var future = m.fireAsync(t.io, .x);
        _ = try future.await(t.io);
    } else _ = try m.fire(.x);
    try t.expectEqual(expected, m.state());
    const events: []const u8 = if (notify) "a>ABB>BCC=AC" else switch (expected) {
        .B => "B",
        .C => "BC",
        .D => "BCD",
        .A => unreachable,
    };
    try t.expectEqualStrings(events, ctx.log[0..ctx.len]);
}
test "InitialTransitionFixture.EntersSubState" {
    try chain(.C, false, false);
}
test "InitialTransitionFixture.EntersSubStateofSubstate" {
    try chain(.D, false, false);
}
test "InitialTransitionFixture.DoesNotEnterSubStateofSubstate" {
    try chain(.B, false, false);
}
test "InitialTransitionFixture.EntersSubStateAsync" {
    try chain(.C, true, false);
}
test "InitialTransitionFixture.EntersSubStateofSubstateAsync" {
    try chain(.D, true, false);
}
test "InitialTransitionFixture.DoesNotEnterSubStateofSubstateAsync" {
    try chain(.B, true, false);
}
test "InitialTransitionFixture.DoNotAllowTransitionToSelf" {
    var d = M.Definition.init(.A);
    try t.expectError(error.InvalidInitialTransition, d.initialTransition(.A, .A));
}
fn invalid() !void {
    var d = M.Definition.init(.A);
    try d.permit(.A, .x, .B);
    try d.initialTransition(.B, .A);
    try t.expectError(error.InvalidInitialTransition, d.seal());
}
// DIFF: Zig validates at seal, before the invalid transition can be fired.
test "InitialTransitionFixture.DoNotAllowTransitionToAnotherSuperstate" {
    try invalid();
}
// DIFF: The same validation blocks async dispatch before constructing an instance.
test "InitialTransitionFixture.DoNotAllowTransitionToAnotherSuperstateAsync" {
    try invalid();
}
test "InitialTransitionFixture.DoNotAllowMoreThanOneInitialTransition" {
    var d = M.Definition.init(.A);
    try d.permit(.A, .x, .B);
    try d.initialTransition(.B, .C);
    try t.expectError(error.DuplicateInitialTransition, d.initialTransition(.B, .A));
}
test "InitialTransitionFixture.Transition_with_reentry_Test" {
    var d = M.Definition.init(.A);
    try d.initialTransition(.A, .B);
    try d.substateOf(.B, .A);
    try d.permitReentry(.A, .x);
    try d.onEnter(.A, action('A'));
    try d.onEnter(.B, action('B'));
    try d.onExit(.A, action('a'));
    try d.onExit(.B, action('b'));
    try d.seal();
    var ctx: C = .{};
    var m = try M.init(&d, &ctx);
    _ = try m.fire(.x);
    try t.expectEqual(.B, m.state());
    try t.expectEqualStrings("aAB", ctx.log[0..ctx.len]);
}
fn schedule(c: *C, _: *const M.Transition) void {
    c.mark('B');
    if (c.len == 1) c.queued = (c.machine.fire(.y) catch return) == .queued;
}
test "InitialTransitionFixture.VerifyNotEnterSuperstateWhenDoingInitialTransition" {
    var d = M.Definition.init(.A);
    try d.permit(.A, .x, .B);
    try d.onEnter(.B, schedule);
    try d.initialTransition(.B, .C);
    try d.substateOf(.C, .B);
    try d.permit(.B, .y, .D);
    try d.permit(.C, .y, .D);
    try d.seal();
    var ctx: C = .{};
    var m = try M.init(&d, &ctx);
    ctx.machine = &m;
    _ = try m.fire(.x);
    try t.expectEqual(.D, m.state());
    try t.expect(ctx.queued);
    try t.expectEqualStrings("B", ctx.log[0..ctx.len]);
}
test "InitialTransitionFixture.SubStateOfSubstateOnEntryCountAndOrder" {
    try chain(.D, false, false);
}
test "InitialTransitionFixture.TransitionEvents_OrderingWithInitialTransition" {
    try chain(.C, false, true);
}
test "InitialTransitionFixture.AsyncTransitionEvents_OrderingWithInitialTransition" {
    try chain(.C, true, true);
}
