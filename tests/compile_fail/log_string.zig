//! Must not compile: a runtime string passed as a log field could be user data.
//! `zig build test-compile-fail` expects this file to fail with the logger's message.
const base = @import("zigui_base");

test "a plain string field is rejected" {
    var path_buf = "C:/Users/someone/secret.txt".*;
    const path: []const u8 = &path_buf;
    base.Logger.disabled.info("test.compile_fail.string", .{ .path = path });
}
