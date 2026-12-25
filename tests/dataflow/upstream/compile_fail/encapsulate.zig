const df = @import("zigui_dataflow");
// COMPILE: DataflowBlockExtensionsTests.TestEncapsulate_ArgumentValidation
test {
    _ = try df.Propagator(u8, u8).init(null, undefined);
}
