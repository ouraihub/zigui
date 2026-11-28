//! N01 scenarios and parser fuzz test through the public net API.
test {
    _ = @import("http_test.zig");
    _ = @import("sse_test.zig");
}
