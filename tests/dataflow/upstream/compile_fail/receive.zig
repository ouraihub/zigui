const df = @import("zigui_dataflow");
const io = @import("std").testing.io;

// COMPILE: DataflowBlockExtensionsTests.TestReceive_ArgumentValidation
test {
    _ = try df.Source(u32).receive(null, io);
}
