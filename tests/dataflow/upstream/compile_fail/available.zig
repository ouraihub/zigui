const df = @import("zigui_dataflow");
const io = @import("std").testing.io;
// COMPILE: DataflowBlockExtensionsTests.TestOutputAvailableAsync_ArgumentValidation
test {
    _ = try df.Source(u32).outputAvailable(null, io, .none);
}
