// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
//! AsyncActionsFixture: mixed parameter types carried by a tagged event.
const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const Trigger = enum { X, Y };
const Args = struct { i32, []const u8, bool, f64, Trigger };
const Named = struct {
    number: i32,
    text: []const u8,
    flag: bool,
    decimal: f64,
    trigger: Trigger,
};

fn checkPayload(comptime Payload: type, payload: Payload) !void {
    const Event = union(Trigger) { X: Payload, Y };
    const Context = struct {
        const Self = @This();
        const M = fsm.StateMachine(enum { a, b }, Event, Self, .{});
        buf: [64]u8 = undefined,
        len: usize = 0,

        fn enter(ctx: *Self, change: *const M.Transition, io: std.Io) M.Task {
            return io.async(format, .{ ctx, &change.event.X });
        }

        fn format(ctx: *Self, value: *const Payload) fsm.CallbackError!void {
            const args: Args = if (Payload == Args) value.* else .{
                value.number, value.text, value.flag, value.decimal, value.trigger,
            };
            const text = std.fmt.bufPrint(&ctx.buf, "{d}-{s}-{s}-{d}-{s}", .{
                args[0], args[1], if (args[2]) "True" else "False", args[3], @tagName(args[4]),
            }) catch return error.CallbackFailed;
            ctx.len = text.len;
        }
    };
    var d = Context.M.Definition.init(.a);
    try d.permit(.a, .X, .b);
    try d.onEnterAsync(.b, Context.enter);
    try d.seal();
    var ctx: Context = .{};
    var m = try Context.M.init(&d, &ctx);
    var task = m.fireAsync(t.io, .{ .X = payload });
    try t.expectEqual(.ok, try task.await(t.io));
    try t.expectEqualStrings("42-Stateless-True-123.45-Y", ctx.buf[0..ctx.len]);
}

// DIFF: Zig uses a typed tuple, not a runtime object array.
test "AsyncActionsFixture.FireAsyncTriggerWithParametersArray" {
    try checkPayload(Args, .{ 42, "Stateless", true, 123.45, .Y });
}

// DIFF: Event types are declared at compile time instead of registered at runtime.
test "AsyncActionsFixture.FireAsync_TriggerWithMoreThanThreeParameters" {
    try checkPayload(Named, .{
        .number = 42,
        .text = "Stateless",
        .flag = true,
        .decimal = 123.45,
        .trigger = .Y,
    });
}
