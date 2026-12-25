const std = @import("std");
const fsm = @import("zigui_stateless");
const Switch = fsm.StateMachine(enum { off, on }, enum { toggle }, void, .{});
const definition = Switch.define(.off, configure);

fn configure(d: *Switch.Definition) Switch.ConfigError!void {
    try d.permit(.off, .toggle, .on);
    try d.permit(.on, .toggle, .off);
}

pub fn main(init: std.process.Init) !void {
    var context: void = {};
    var machine = try Switch.init(&definition, &context);
    const iterations = 200_000;
    const start = std.Io.Clock.awake.now(init.io);
    for (0..iterations) |_| {
        if (try machine.fire(.toggle) != .ok) return error.BadTransition;
        std.mem.doNotOptimizeAway(machine.state());
    }
    const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
    if (machine.state() != .off) return error.BadState;
    std.debug.print("{d} toggles, {d} ns total, {d} ns/fire\n", .{
        iterations, elapsed, @divTrunc(elapsed, iterations),
    });
}
