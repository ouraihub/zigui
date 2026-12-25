// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
//! Zig passes a scheduler explicitly; it does not restore an ambient SynchronizationContext.
const std = @import("std");
const t = std.testing;
const Io = std.Io;
const fsm = @import("zigui_stateless");
const M = fsm.StateMachine(enum { a, b, c }, enum { x, y }, Context, .{
    .check_reachability = false,
});
const Definition = M.Definition;

// Only one task owns the context at a time. Each await hands it back to the dispatcher.
const Context = struct {
    machine: *M,
    scheduler: Io,
    caller: std.Thread.Id,
    calls: [3]u8 = undefined,
    len: usize = 0,

    fn append(ctx: *Context, label: u8) void {
        ctx.calls[ctx.len] = label;
        ctx.len += 1;
    }

    fn sync(ctx: *Context, _: *const M.Transition) void {
        ctx.append(if (std.Thread.getCurrentId() == ctx.caller) 's' else '!');
    }

    fn capture(ctx: *Context, label: u8, io: Io) M.Task {
        const caller = std.Thread.getCurrentId();
        return io.concurrent(work, .{ ctx, label, io, caller }) catch
            return .{ .any_future = null, .result = error.CallbackFailed };
    }

    fn work(ctx: *Context, label: u8, io: Io, caller: std.Thread.Id) fsm.CallbackError!void {
        if (io.userdata != ctx.scheduler.userdata or io.vtable != ctx.scheduler.vtable)
            return error.CallbackFailed;
        if (caller != ctx.caller or std.Thread.getCurrentId() == caller)
            return error.CallbackFailed;
        ctx.append(label);
        if (label == 'x') {
            var nested = ctx.machine.fireAsync(io, .y);
            const result = nested.await(io) catch return error.CallbackFailed;
            if (result != .queued) return error.CallbackFailed;
        }
    }
};

fn Hook(comptime label: u8) type {
    return struct {
        fn lifecycle(ctx: *Context, io: Io) M.Task {
            return ctx.capture(label, io);
        }

        fn action(ctx: *Context, _: *const M.Transition, io: Io) M.Task {
            return ctx.capture(label, io);
        }
    };
}

const Operation = enum { activate, deactivate, fire };

fn run(d: *Definition, op: Operation, expected: []const u8, final: M.State) !void {
    try d.seal();
    // Dispatch inline, but force each callback's work onto a pool thread even on one CPU.
    var host = Io.Threaded.init(t.allocator, .{ .async_limit = .nothing });
    defer host.deinit();
    const io = host.io();
    var machine: M = undefined;
    var ctx: Context = .{
        .machine = &machine,
        .scheduler = io,
        .caller = std.Thread.getCurrentId(),
    };
    machine = try M.init(d, &ctx);
    switch (op) {
        .activate, .deactivate => {
            var task = if (op == .activate)
                machine.activateAsync(io)
            else
                machine.deactivateAsync(io);
            try task.await(io);
        },
        .fire => {
            var task = machine.fireAsync(io, .x);
            _ = try task.await(io);
        },
    }
    try t.expectEqualStrings(expected, ctx.calls[0..ctx.len]);
    try t.expectEqual(final, machine.state());
}

// CLR: No xUnit SynchronizationContext; check the host scheduler received by a callback.
test "SynchronizationContextFixture.Ensure_XUnit_is_using_SyncContext" {
    var d = Definition.init(.a);
    try d.internalAsync(.a, .x, Hook('a').action);
    try run(&d, .fire, "a", .a);
}

// CLR: No ambient context to lose; verify real work moves off the dispatch thread.
test "SynchronizationContextFixture.CompletesOnDifferentThreadAwaitable_loses_sync_context" {
    var d = Definition.init(.a);
    try d.permit(.a, .x, .b);
    try d.onEnterAsync(.b, Hook('b').action);
    try run(&d, .fire, "b", .b);
}

// CLR: Explicit Io propagation replaces ambient context restoration during activation.
test "SynchronizationContextFixture.Activation_of_state_with_superstate_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.substateOf(.a, .b);
    try d.onActivateAsync(.a, Hook('a').lifecycle);
    try d.onActivateAsync(.b, Hook('b').lifecycle);
    try run(&d, .activate, "ba", .a);
}

// CLR: Explicit Io propagation replaces ambient context restoration during deactivation.
test "SynchronizationContextFixture.Deactivation_of_state_with_superstate_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.substateOf(.a, .b);
    try d.onDeactivateAsync(.a, Hook('a').lifecycle);
    try d.onDeactivateAsync(.b, Hook('b').lifecycle);
    try run(&d, .deactivate, "ab", .a);
}

// CLR: Check explicit Io across activation callbacks, not SynchronizationContext.
test "SynchronizationContextFixture.Multiple_activations_should_retain_SyncContext" {
    var d = Definition.init(.a);
    inline for ("123") |label| try d.onActivateAsync(.a, Hook(label).lifecycle);
    try run(&d, .activate, "123", .a);
}

// CLR: Check explicit Io across deactivation callbacks, not SynchronizationContext.
test "SynchronizationContextFixture.Multiple_Deactivations_should_retain_SyncContext" {
    var d = Definition.init(.a);
    inline for ("123") |label| try d.onDeactivateAsync(.a, Hook(label).lifecycle);
    try run(&d, .deactivate, "123", .a);
}

// CLR: Check explicit Io across entry callbacks, not SynchronizationContext.
test "SynchronizationContextFixture.Multiple_OnEntry_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.permit(.a, .x, .b);
    inline for ("123") |label| try d.onEnterAsync(.b, Hook(label).action);
    try run(&d, .fire, "123", .b);
}

// CLR: Check explicit Io across exit callbacks, not SynchronizationContext.
test "SynchronizationContextFixture.Multiple_OnExit_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.permit(.a, .x, .b);
    inline for ("123") |label| try d.onExitAsync(.a, Hook(label).action);
    try run(&d, .fire, "123", .b);
}

// CLR: Check explicit Io across child and parent exits, not SynchronizationContext.
test "SynchronizationContextFixture.OnExit_state_with_superstate_should_retain_SyncContext" {
    var d = Definition.init(.b);
    try d.substateOf(.b, .a);
    try d.permit(.b, .x, .c);
    try d.onExitAsync(.a, Hook('a').action);
    try d.onExitAsync(.b, Hook('b').action);
    try run(&d, .fire, "ba", .c);
}

// CLR: Check explicit Io across exits to an ancestor, not SynchronizationContext.
test "SynchronizationContextFixture.OnExit_state_and_superstate_should_retain_SyncContext" {
    var d = Definition.init(.c);
    try d.substateOf(.c, .b);
    try d.substateOf(.b, .a);
    try d.permit(.c, .x, .a);
    try d.onExitAsync(.b, Hook('b').action);
    try d.onExitAsync(.c, Hook('c').action);
    try run(&d, .fire, "cb", .a);
}

// CLR: Check explicit Io across reentry actions, not SynchronizationContext.
test "SynchronizationContextFixture.Multiple_OnEntry_on_Reentry_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.permitReentry(.a, .x);
    inline for ("12") |label| try d.onEnterAsync(.a, Hook(label).action);
    try run(&d, .fire, "12", .a);
}

// CLR: Check explicit Io across reentry exits, not SynchronizationContext.
test "SynchronizationContextFixture.Multiple_OnExit_on_Reentry_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.permitReentry(.a, .x);
    inline for ("12") |label| try d.onExitAsync(.a, Hook(label).action);
    try run(&d, .fire, "12", .a);
}

// CLR: Check explicit Io through a queued trigger, not SynchronizationContext.
test "SynchronizationContextFixture.Trigger_firing_another_Trigger_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.internalAsync(.a, .x, Hook('x').action);
    try d.permit(.a, .y, .b);
    try d.onEnterAsync(.b, Hook('b').action);
    try run(&d, .fire, "xb", .b);
}

// CLR: Check explicit Io across transition subscribers, not SynchronizationContext.
test "SynchronizationContextFixture.OnTransition_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.permit(.a, .x, .b);
    inline for ("123") |label| try d.onTransitionedAsync(Hook(label).action);
    try run(&d, .fire, "123", .b);
}

// CLR: Sync actions receive no Io; check dispatch thread with an inline host scheduler.
test "SynchronizationContextFixture.InternalTransition_firing_a_sync_action_should_retain_SyncContext" {
    var d = Definition.init(.a);
    try d.internal(.a, .x, Context.sync);
    try run(&d, .fire, "s", .a);
}
