//! Current-user protection of raw bytes. Storage format and purpose belong to the host.
//! Extracted from AutoCode's provider vault. No prompts or plaintext fallback.
const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{ Unsupported, InvalidInput, ProtectionFailed };

/// An OS allocation, not an allocator-owned copy. Do not copy; release once after use.
pub const Owned = struct {
    bytes: []const u8,

    pub fn deinit(self: *Owned) void {
        if (comptime builtin.os.tag == .windows) release(@constCast(self.bytes));
        self.* = undefined;
    }
};

/// `purpose` is the exact optional entropy from the host's existing storage contract.
/// Null means no entropy. The caller retains ownership of both inputs.
pub fn seal(plaintext: []const u8, purpose: ?[]const u8) Error!Owned {
    return transform(plaintext, purpose, false);
}

/// Never retry a failed open with a different purpose.
pub fn open(ciphertext: []const u8, purpose: ?[]const u8) Error!Owned {
    return transform(ciphertext, purpose, true);
}

const Blob = extern struct { len: u32, data: ?[*]u8 };
extern "crypt32" fn CryptProtectData(
    *const Blob,
    ?[*:0]const u16,
    ?*const Blob,
    ?*anyopaque,
    ?*anyopaque,
    u32,
    *Blob,
) callconv(.winapi) i32;
extern "crypt32" fn CryptUnprotectData(
    *const Blob,
    ?*?[*:0]u16,
    ?*const Blob,
    ?*anyopaque,
    ?*anyopaque,
    u32,
    *Blob,
) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;

fn inputBlob(bytes: []const u8) Error!Blob {
    if (bytes.len == 0 or bytes.len > std.math.maxInt(u32)) return error.InvalidInput;
    // DATA_BLOB is mutable in the ABI; DPAPI does not write to input buffers.
    return .{ .len = @intCast(bytes.len), .data = @constCast(bytes.ptr) };
}

fn release(bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    _ = LocalFree(bytes.ptr);
}

fn transform(input: []const u8, purpose: ?[]const u8, comptime decrypt: bool) Error!Owned {
    if (comptime builtin.os.tag != .windows) return error.Unsupported;
    const src = try inputBlob(input);
    const scope = if (purpose) |p| try inputBlob(p) else null;
    const entropy = if (scope) |*s| s else null;
    const ui_forbidden = 1;
    var dst: Blob = .{ .len = 0, .data = null };
    const ok = if (decrypt)
        CryptUnprotectData(&src, null, entropy, null, null, ui_forbidden, &dst)
    else
        CryptProtectData(&src, null, entropy, null, null, ui_forbidden, &dst);
    const data = dst.data orelse return error.ProtectionFailed;
    const bytes = data[0..dst.len];
    errdefer release(bytes);
    if (ok == 0 or bytes.len == 0) return error.ProtectionFailed;
    return .{ .bytes = bytes };
}

test "current user blobs preserve binary data and reject a different purpose" {
    const t = std.testing;
    const fixture = "test\x00binary";
    if (comptime builtin.os.tag != .windows) {
        try t.expectError(error.Unsupported, seal(fixture, null));
        try t.expectError(error.Unsupported, open(fixture, null));
        return;
    }
    try t.expectError(error.InvalidInput, seal("", null));
    try t.expectError(error.InvalidInput, seal(fixture, ""));
    for ([_]?[]const u8{ null, "sample-scope" }) |purpose| {
        var sealed = try seal(fixture, purpose);
        defer sealed.deinit();
        var plain = try open(sealed.bytes, purpose);
        defer plain.deinit();
        try t.expectEqualSlices(u8, fixture, plain.bytes);
        try t.expectError(error.ProtectionFailed, open(sealed.bytes, "wrong-scope"));
        try t.expectError(error.ProtectionFailed, open(sealed.bytes[0..1], purpose));
    }
}
