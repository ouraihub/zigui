//! Sink. Serial by default; parallel effects may finish out of order.
const Execution = @import("../runtime/execution.zig").Execution;

pub fn ActionBlock(comptime T: type) type {
    return Execution(T, void, .action);
}
