const fsm = @import("zigui_stateless");
const View = @import("autocode_shell").EmbeddedTasks;

pub const Event = enum { review_ready, approve, begin, succeeded, warnings, failed, canceled };
pub const Context = struct {};
pub const Machine = fsm.StateMachine(View.Phase, Event, Context, .{ .firing_mode = .immediate });

fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permit(.checking, .review_ready, .approval);
    try d.permit(.approval, .approve, .checking);
    try d.permit(.checking, .begin, .running);
    try d.permit(.running, .succeeded, .succeeded);
    try d.permit(.running, .warnings, .warnings);
    try d.permit(.running, .failed, .failed);
    try d.permit(.running, .canceled, .canceled);
    try d.permit(.checking, .canceled, .canceled);
    try d.permit(.approval, .canceled, .canceled);
    try d.permit(.failed, .canceled, .canceled);
    try d.permit(.succeeded, .canceled, .canceled);
    try d.permit(.warnings, .canceled, .canceled);
}

pub const definition = Machine.define(.checking, configure);

test "embedded lifecycle rejects approval and launch out of order" {
    var context: Context = .{};
    var phase: View.Phase = .checking;
    var machine = try Machine.initExternal(&definition, &context, &phase);
    try std.testing.expectEqual(.not_permitted, machine.tryFire(.approve));
    try std.testing.expectEqual(.ok, machine.tryFire(.review_ready));
    try std.testing.expectEqual(.ok, machine.tryFire(.approve));
    try std.testing.expectEqual(.ok, machine.tryFire(.begin));
    try std.testing.expectEqual(.not_permitted, machine.tryFire(.approve));
}

const std = @import("std");

pub fn finish(phase: *View.Phase, result: anyerror!u32, tool: View.Tool, operation: View.Operation, failure: *[]const u8) ?u32 {
    if (result) |code| {
        phase.* = switch (exitPhase(tool, operation, code)) {
            .succeeded => .succeeded,
            .warnings => .warnings,
            else => .failed,
        };
        return code;
    } else |err| {
        phase.* = .failed;
        failure.* = @errorName(err);
        return null;
    }
}

fn exitPhase(tool: View.Tool, operation: View.Operation, code: u32) View.Phase {
    return if (code == 0) .succeeded else if (tool == .keil and operation != .flash and code == 1) .warnings else .failed;
}
