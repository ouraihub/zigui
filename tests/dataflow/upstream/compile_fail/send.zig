const df = @import("zigui_dataflow");
const io = @import("std").testing.io;

// COMPILE: DataflowBlockExtensionsTests.TestSendAsync_ArgumentValidation
test {
    try df.Target(u32).send(null, io, 42);
}
