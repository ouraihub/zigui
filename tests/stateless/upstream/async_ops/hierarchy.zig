// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
//! AsyncActionsFixture: inherited rules, initial transitions, and reentry.
const std = @import("std");
const t = std.testing;
const Io = std.Io;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c, d };
const Event = enum { x, y };
const M = fsm.StateMachine(State, Event, Context, .{ .check_reachability = false });

const Context = struct {
    machine: *M = undefined,
    nested: ?fsm.FireResult = null,
    calls: [12]u8 = undefined,
    len: usize = 0,

    fn append(ctx: *Context, label: u8) void {
        ctx.calls[ctx.len] = label;
        ctx.len += 1;
    }

    fn expect(ctx: *const Context, expected: []const u8) !void {
        try t.expectEqualStrings(expected, ctx.calls[0..ctx.len]);
    }

    fn fireY(ctx: *Context, _: *const M.Transition) void {
        ctx.append('B');
        ctx.nested = ctx.machine.fire(.y) catch return;
    }
};

// Uppercase letters mark entry; lowercase letters mark exit.
fn Hook(comptime label: u8) type {
    return struct {
        fn sync(ctx: *Context, _: *const M.Transition) void {
            ctx.append(label);
        }

        fn work(ctx: *Context) fsm.CallbackError!void {
            ctx.append(label);
        }

        fn action(ctx: *Context, _: *const M.Transition, io: Io) M.Task {
            return io.async(work, .{ctx});
        }
    };
}

fn fire(m: *M, event: Event, expected: fsm.FireResult) !void {
    var task = m.fireAsync(t.io, event);
    try t.expectEqual(expected, try task.await(t.io));
}

fn siblings(comptime asynchronous: bool) !void {
    var d = M.Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.initialTransition(.b, .c);
    try d.substateOf(.c, .b);
    try d.permit(.c, .y, .d);
    try d.substateOf(.d, .b);
    inline for (std.enums.values(State), "ABCD", "abcd") |state, enter, exit| {
        if (asynchronous) {
            try d.onEnterAsync(state, Hook(enter).action);
            try d.onExitAsync(state, Hook(exit).action);
        } else {
            try d.onEnter(state, Hook(enter).sync);
            try d.onExit(state, Hook(exit).sync);
        }
    }
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    for ([_]Event{ .x, .y }) |event| {
        if (asynchronous) {
            try fire(&m, event, .ok);
        } else {
            try t.expectEqual(.ok, try m.fire(event));
        }
    }
    try ctx.expect("aBCcD");
    try t.expectEqual(.d, m.state());
}

test "AsyncActionsFixture.SuperStateShouldNotExitOnSubStateTransition_WhenUsingAsyncTriggers" {
    try siblings(true);
}

test "AsyncActionsFixture.SuperStateShouldNotExitOnSubStateTransition_WhenUsingSyncTriggers" {
    try siblings(false);
}

fn allow() fsm.CallbackError!bool {
    return true;
}

fn guard(_: *const Context, _: *const Event, io: Io) M.GuardTask {
    return io.async(allow, .{});
}

fn inheritedReentry(guarded: bool) !void {
    var d = M.Definition.init(.a);
    try d.substateOf(.a, .b);
    try d.onExitAsync(.a, Hook('a').action);
    try d.onEnterAsync(.b, Hook('B').action);
    try d.onExitAsync(.b, Hook('b').action);
    if (guarded) {
        try d.permitReentryIfAsync(.b, .x, guard);
    } else {
        try d.permitReentry(.b, .x);
    }
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try fire(&m, .x, .ok);
    try t.expectEqual(.b, m.state());
    try ctx.expect("abB");
}

test "AsyncActionsFixture.IfSelfTransitionPermited_ActionsFire_InSubstate_async" {
    try inheritedReentry(false);
}

test "AsyncActionsFixture.IfSelfTransitionPermittedAsync_ActionsFire_InSubstate_async" {
    try inheritedReentry(true);
}

test "AsyncActionsFixture.TransitionToSuperstateDoesNotExitSuperstate" {
    var d = M.Definition.init(.b);
    try d.substateOf(.b, .a);
    try d.permit(.b, .y, .a);
    try d.onEnterAsync(.a, Hook('A').action);
    try d.onExitAsync(.a, Hook('a').action);
    try d.onExitAsync(.b, Hook('b').action);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try fire(&m, .y, .ok);
    try t.expectEqual(.a, m.state());
    try ctx.expect("b");
}

test "AsyncActionsFixture.IgnoredTriggerMustBeIgnoredAsync" {
    var d = M.Definition.init(.b);
    try d.permit(.a, .x, .c);
    try d.substateOf(.b, .a);
    try d.ignore(.b, .x);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try fire(&m, .x, .ignored);
    try t.expectEqual(.b, m.state());
}

// DIFF: State is checked after awaiting fireAsync, not immediately after starting it.
test "AsyncActionsFixture.VerifyNotEnterSuperstateWhenDoingInitialTransition" {
    var d = M.Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.initialTransition(.b, .c);
    try d.onEnter(.b, Context.fireY);
    try d.permit(.b, .y, .d);
    try d.substateOf(.c, .b);
    try d.permit(.c, .y, .d);
    try d.onEnter(.c, Hook('C').sync);
    try d.onEnter(.d, Hook('D').sync);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    ctx.machine = &m;
    try fire(&m, .x, .ok);
    try t.expectEqual(.queued, ctx.nested.?);
    try ctx.expect("BCD");
    try t.expectEqual(.d, m.state());
}

test "AsyncActionsFixture.WhenInSubstate_TriggerSuperStateTwiceToSameSubstate_DoesNotReenterSubstate_Async" {
    var d = M.Definition.init(.a);
    try d.substateOf(.b, .c);
    try d.onEnter(.b, Hook('B').sync);
    try d.substateOf(.a, .c);
    try d.permit(.c, .x, .b);
    try d.seal();
    var ctx: Context = .{};
    var m = try M.init(&d, &ctx);
    try fire(&m, .x, .ok);
    try fire(&m, .x, .ignored);
    try t.expectEqual(.b, m.state());
    try ctx.expect("B");
}
