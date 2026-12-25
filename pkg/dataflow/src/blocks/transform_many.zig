//! Zero or more outputs, streamed without a growable temporary list.
const Execution = @import("../runtime/execution.zig").Execution;

pub fn TransformManyBlock(comptime In: type, comptime Out: type) type {
    return Execution(In, Out, .many);
}
