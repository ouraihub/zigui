// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
//! Nested synchronous and asynchronous dispatch during entry.
const std = @import("std");
const t = std.testing;
const Io = std.Io;
const fsm = @import("zigui_stateless");
const State = enum { a, b, c, d };
const Event = enum { x, y, z };

fn Fixture(comptime immediate: bool) type {
    return struct {
        const Self = @This();
        const M = fsm.StateMachine(State, Event, Self, .{
            .check_reachability = false,
            .firing_mode = if (immediate) .immediate else .queued,
        });
        machine: *M,
        calls: [8]u8 = undefined,
        len: usize = 0,
        nested: ?fsm.FireResult = null,
        after_nested: ?State = null,

        fn append(ctx: *Self, label: u8) void {
            ctx.calls[ctx.len] = label;
            ctx.len += 1;
        }

        // Uppercase letters mark entry; lowercase letters mark exit.
        fn entry(ctx: *Self, change: *const M.Transition) void {
            ctx.append(std.ascii.toUpper(@tagName(change.to)[0]));
        }

        fn exit(ctx: *Self, change: *const M.Transition) void {
            ctx.append(@tagName(change.from)[0]);
        }

        fn fireY(ctx: *Self, change: *const M.Transition) void {
            if (immediate) ctx.entry(change);
            var task = ctx.machine.fireAsync(t.io, .y);
            ctx.nested = task.await(t.io) catch return;
            ctx.after_nested = ctx.machine.state();
            if (!immediate) ctx.entry(change);
        }

        fn fireX(ctx: *Self, change: *const M.Transition) void {
            ctx.entry(change);
            ctx.nested = ctx.machine.fire(.x) catch return;
            ctx.after_nested = ctx.machine.state();
        }

        fn chain(ctx: *Self, change: *const M.Transition, io: Io) M.Task {
            return io.async(next, .{ ctx, change.to, io });
        }

        fn next(ctx: *Self, state: State, io: Io) fsm.CallbackError!void {
            var task = ctx.machine.fireAsync(io, if (state == .b) .y else .z);
            const result = task.await(io) catch return error.CallbackFailed;
            if (result != .ok) return error.CallbackFailed;
        }

        fn asyncEntry(ctx: *Self, change: *const M.Transition, io: Io) M.Task {
            return io.async(record, .{ ctx, change });
        }

        fn record(ctx: *Self, change: *const M.Transition) fsm.CallbackError!void {
            ctx.entry(change);
        }

        fn run(ctx: *Self, d: *M.Definition, expected: []const u8, final: State) !void {
            try d.seal();
            ctx.machine.* = try M.init(d, ctx);
            var task = ctx.machine.fireAsync(t.io, .x);
            try t.expectEqual(.ok, try task.await(t.io));
            try t.expectEqualStrings(expected, ctx.calls[0..ctx.len]);
            try t.expectEqual(final, ctx.machine.state());
        }

        fn roundTrip() !void {
            var d = M.Definition.init(.a);
            try d.onEnter(.a, entry);
            try d.permit(.a, .x, .b);
            try d.onExit(.a, exit);
            try d.onEnter(.b, fireY);
            try d.permit(.b, .y, .a);
            try d.onExit(.b, exit);
            var m: M = undefined;
            var ctx: Self = .{ .machine = &m };
            try ctx.run(&d, "aBbA", .a);
            try t.expectEqual(if (immediate) fsm.FireResult.ok else .queued, ctx.nested.?);
            try t.expectEqual(if (immediate) State.a else .b, ctx.after_nested.?);
        }
    };
}

const Immediate = Fixture(true);
const Queued = Fixture(false);

// DIFF: Await nested fireAsync before reusing the Zig machine; upstream discards the task.
test "AsyncFiringModesFixture.ImmediateEntryAProcessedBeforeEnterB" {
    try Immediate.roundTrip();
}

// DIFF: Await the nested enqueue result before returning from the sync entry action.
test "AsyncFiringModesFixture.QueuedEntryAProcessedAfterEnterB" {
    try Queued.roundTrip();
}

test "AsyncFiringModesFixture.ImmediateFiringOnEntryEndsUpInCorrectState" {
    var d = Immediate.M.Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.permit(.b, .x, .c);
    try d.permit(.c, .x, .a);
    try d.onEnter(.a, Immediate.entry);
    try d.onEnter(.b, Immediate.fireX);
    try d.onEnter(.c, Immediate.entry);
    for ([_]State{ .a, .b, .c }) |state| try d.onExit(state, Immediate.exit);
    var m: Immediate.M = undefined;
    var ctx: Immediate = .{ .machine = &m };
    try ctx.run(&d, "aBbC", .c);
    try t.expectEqual(.ok, ctx.nested.?);
    try t.expectEqual(.c, ctx.after_nested.?);
}

test "AsyncFiringModesFixture.ImmediateModeTransitionsAreInCorrectOrderWithAsyncDriving" {
    var d = Immediate.M.Definition.init(.a);
    try d.onTransitioned(Immediate.entry);
    try d.permit(.a, .x, .b);
    try d.permit(.b, .y, .c);
    try d.onEnterAsync(.b, Immediate.chain);
    try d.permit(.c, .z, .a);
    try d.onEnterAsync(.c, Immediate.chain);
    var m: Immediate.M = undefined;
    var ctx: Immediate = .{ .machine = &m };
    try ctx.run(&d, "BCA", .a);
}

test "AsyncFiringModesFixture.EntersSubStateofSubstateAsyncOnEntryCountAndOrder" {
    var d = Queued.M.Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.initialTransition(.b, .c);
    try d.substateOf(.c, .b);
    try d.initialTransition(.c, .d);
    try d.substateOf(.d, .c);
    for (std.enums.values(State)) |state| try d.onEnterAsync(state, Queued.asyncEntry);
    var m: Queued.M = undefined;
    var ctx: Queued = .{ .machine = &m };
    try ctx.run(&d, "BCD", .d);
}
