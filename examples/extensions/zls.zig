//! Offline example based on the candidate ordering of zed-extensions/zig v0.4.2.
//! No upstream source is copied. Discovery and process authorization stay in the host.
const sdk = @import("autocode_ext_sdk");

comptime {
    sdk.register(select);
}

fn select(request: sdk.Request) ?sdk.Response {
    if (request.configured_path) |path| {
        if (path.len != 0) return .{ .path = path };
    }
    if (request.discovered_path) |path| {
        if (path.len != 0) return .{ .path = path };
    }
    return null;
}
