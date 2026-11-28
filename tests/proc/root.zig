//! Portable framing tests and windowless Windows child process integration tests.
const builtin = @import("builtin");

test {
    _ = @import("jsonl_test.zig");
    _ = @import("stdio_test.zig");
    if (builtin.os.tag == .windows) _ = @import("child_test.zig");
}
