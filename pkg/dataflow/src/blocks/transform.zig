//! One output per accepted input, with a shared input/output capacity.
const Execution = @import("../runtime/execution.zig").Execution;

pub fn TransformBlock(comptime In: type, comptime Out: type) type {
    return Execution(In, Out, .one);
}
