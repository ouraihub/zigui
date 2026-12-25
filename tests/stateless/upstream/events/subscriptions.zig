// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const M = fsm.StateMachine(enum { a }, enum { invoke }, usize, .{});
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permitReentry(.a, .invoke);
}
const definition = M.define(.a, configure);
fn increment(count: *usize, _: *const M.Transition) void {
    count.* += 1;
}
fn second(count: *usize, _: *const M.Transition) void {
    count.* += 10;
}
fn taskAction(comptime sync: M.Action) M.AsyncAction {
    return struct {
        fn work(count: *usize, tr: *const M.Transition) fsm.CallbackError!void {
            sync(count, tr);
        }
        fn run(count: *usize, tr: *const M.Transition, io: std.Io) M.Task {
            return io.async(work, .{ count, tr });
        }
    }.run;
}
const sync_one: M.Operation = .{ .sync = increment };
const sync_two: M.Operation = .{ .sync = second };
const task_one: M.Operation = .{ .task = taskAction(increment) };
const task_two: M.Operation = .{ .task = taskAction(second) };
fn invoke(m: *M, asynchronous: bool) !void {
    if (asynchronous) {
        var future = m.fireAsync(t.io, .invoke);
        _ = try future.await(t.io);
    } else _ = try m.fire(.invoke);
}
fn registration(first: M.Operation, other: M.Operation, expected: usize) !void {
    var count: usize = 0;
    var m = try M.init(&definition, &count);
    try m.callbacks.register(.transitioned, first);
    try m.callbacks.register(.transitioned, other);
    try invoke(&m, first == .task or other == .task);
    try t.expectEqual(expected, count);
}
test "OnTransitionedEventTests.Register_ShouldOnlyRegisterActionOnce_WhenCalled" {
    try registration(sync_one, sync_one, 1);
}
test "OnTransitionedEventTests.Register_ShouldRegisterDistinctActions_WhenCalled" {
    try registration(sync_one, sync_two, 11);
}
test "OnTransitionedEventTests.Register_ShouldOnlyRegisterFuncOnce_WhenCalled" {
    try registration(task_one, task_one, 1);
}
test "OnTransitionedEventTests.Register_ShouldRegisterDistinctFuncActions_WhenCalled" {
    try registration(task_one, task_two, 11);
}
fn unregister(op: M.Operation) !void {
    var count: usize = 0;
    var m = try M.init(&definition, &count);
    try m.callbacks.register(.transitioned, op);
    try invoke(&m, op == .task);
    try t.expectEqual(1, count);
    m.callbacks.unregister(.transitioned, op);
    try invoke(&m, op == .task);
    try t.expectEqual(1, count);
}
test "OnTransitionedEventTests.Unregister_ShouldNotInvokeActionTwice_WhenCalled" {
    try unregister(sync_one);
}
test "OnTransitionedEventTests.Unregister_ShouldNotInvokeAsyncActionTwice_WhenCalled" {
    try unregister(task_one);
}
test "OnTransitionedEventTests.UnregisterAll_ShouldRemoveSyncAndAsyncActions_WhenCalled" {
    var count: usize = 0;
    var m = try M.init(&definition, &count);
    try m.callbacks.register(.transitioned, sync_one);
    try m.callbacks.register(.transitioned, task_two);
    try invoke(&m, true);
    try t.expectEqual(11, count);
    m.callbacks.unregisterAll();
    try invoke(&m, true);
    try t.expectEqual(11, count);
}
test "OnTransitionedEventTests.Invoke_ShouldCallRegisteredAction_WhenCalled" {
    var count: usize = 0;
    var m = try M.init(&definition, &count);
    try m.callbacks.register(.transitioned, sync_one);
    try invoke(&m, false);
    try invoke(&m, false);
    try t.expectEqual(2, count);
}

test "OnTransitionedEventTests.Invoke_ShouldThrowInvalidOperationException_WhenAsyncActionRegistered" {
    var count: usize = 0;
    var m = try M.init(&definition, &count);
    try m.callbacks.register(.transitioned, sync_one);
    try m.callbacks.register(.transitioned, task_two);
    try t.expectError(error.AsyncRequired, m.fire(.invoke));
    try t.expectEqual(0, count);
}
test "OnTransitionedEventTests.InvokeAsync_ShouldCallSyncAction_WhenRegistered" {
    try registration(sync_one, task_one, 2);
}
test "OnTransitionedEventTests.InvokeAsync_ShouldNotCallSyncAction_WhenNotRegistered" {
    var count: usize = 0;
    var m = try M.init(&definition, &count);
    try m.callbacks.register(.transitioned, task_one);
    try invoke(&m, true);
    try t.expectEqual(1, count);
}
