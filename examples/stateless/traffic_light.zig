const std = @import("std");
const fsm = @import("zigui_stateless");
const Color = enum { red, green, yellow };
const Light = fsm.StateMachine(Color, enum { tick }, void, .{ .max_transitions = 3 });
const cycle = Light.define(.red, configure);

fn configure(d: *Light.Definition) Light.ConfigError!void {
    try d.permit(.red, .tick, .green);
    try d.permit(.green, .tick, .yellow);
    try d.permit(.yellow, .tick, .red);
}

pub fn main() !void {
    var context: void = {};
    var light = try Light.init(&cycle, &context);
    for (0..6) |_| {
        _ = try light.fire(.tick);
        std.debug.print("{s}\n", .{@tagName(light.state())});
    }
}
