const df = @import("zigui_dataflow");

// COMPILE: DataflowBlockExtensionTests.ReceiveAllAsync_ArgumentValidation
test {
    _ = df.receiveAll(u32, null);
}
