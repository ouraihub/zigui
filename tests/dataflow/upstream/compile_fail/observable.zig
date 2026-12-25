const df = @import("zigui_dataflow");
// COMPILE: DataflowBlockExtensionsTests.TestAsObservableAndAsObserver_ArgumentValidation
test {
    _ = try df.Source(u32).asObservable(null);
}
