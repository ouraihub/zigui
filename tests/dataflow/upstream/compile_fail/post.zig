const df = @import("zigui_dataflow");

// COMPILE: DataflowBlockExtensionsTests.TestPost_ArgumentValidation
test {
    try df.Target(u32).post(null, 42);
}
