//! Current-user DPAPI. No fallback to plaintext on other platforms.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const codec = std.base64.standard;

pub const max_key_bytes = 2048;
const max_blob_bytes = 4096;
pub const max_ciphertext_bytes = codec.Encoder.calcSize(max_blob_bytes);

const DataBlob = extern struct { len: u32, bytes: ?[*]u8 };
const ui_forbidden: u32 = 0x1;
// Scope the data to this application and use. This is not a second secret.
const entropy = "Autocode Model Services API key v1";

extern "crypt32" fn CryptProtectData(*const DataBlob, ?[*:0]const u16, ?*const DataBlob, ?*anyopaque, ?*anyopaque, u32, *DataBlob) callconv(.winapi) i32;
extern "crypt32" fn CryptUnprotectData(*const DataBlob, ?*?[*:0]u16, ?*const DataBlob, ?*anyopaque, ?*anyopaque, u32, *DataBlob) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;

pub fn zero(bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
}

pub fn validatePlaintext(key: []const u8) error{InvalidProviderKey}!void {
    if (key.len == 0 or key.len > max_key_bytes) return error.InvalidProviderKey;
    // Bearer keys must fit safely in one HTTP header and a process environment value.
    for (key) |c| if (c <= ' ' or c >= 0x7f) return error.InvalidProviderKey;
}

fn blob(bytes: []const u8) DataBlob {
    // DPAPI's DATA_BLOB uses a mutable pointer even for its read-only input bytes.
    return .{ .len = @intCast(bytes.len), .bytes = @constCast(bytes.ptr) };
}

fn release(output: DataBlob) void {
    const ptr = output.bytes orelse return;
    zero(ptr[0..output.len]);
    _ = LocalFree(ptr);
}

/// Return newly allocated base64 ciphertext. The caller owns and wipes its input.
pub fn seal(a: Allocator, plaintext: []const u8) ![]u8 {
    try validatePlaintext(plaintext);
    if (comptime builtin.os.tag != .windows) return error.CredentialVaultUnavailable;
    var output: DataBlob = .{ .len = 0, .bytes = null };
    defer release(output);
    if (CryptProtectData(&blob(plaintext), null, &blob(entropy), null, null, ui_forbidden, &output) == 0)
        return error.CredentialSealFailed;
    if (output.len == 0 or output.len > max_blob_bytes) return error.CredentialSealFailed;
    const ptr = output.bytes orelse return error.CredentialSealFailed;
    const ciphertext = try a.alloc(u8, codec.Encoder.calcSize(output.len));
    _ = codec.Encoder.encode(ciphertext, ptr[0..output.len]);
    return ciphertext;
}

fn decode(buffer: *[max_blob_bytes]u8, text: []const u8) error{InvalidSealedProviderKey}![]u8 {
    if (text.len == 0 or text.len > max_ciphertext_bytes) return error.InvalidSealedProviderKey;
    const len = codec.Decoder.calcSizeForSlice(text) catch return error.InvalidSealedProviderKey;
    if (len == 0 or len > buffer.len) return error.InvalidSealedProviderKey;
    const decoded = buffer[0..len];
    codec.Decoder.decode(decoded, text) catch return error.InvalidSealedProviderKey;
    return decoded;
}

/// Base64 validation is independent of the user's DPAPI identity. Authentication
/// of the ciphertext happens when setting or using a key, not on inventory reads.
pub fn validateCiphertext(text: []const u8) !void {
    var buffer: [max_blob_bytes]u8 = undefined;
    defer zero(&buffer);
    _ = try decode(&buffer, text);
}

/// Verify a newly supplied ciphertext without creating an allocator-owned key copy.
pub fn authenticateCiphertext(ciphertext: []const u8) !void {
    if (comptime builtin.os.tag != .windows) return error.CredentialVaultUnavailable;
    const output = try decrypt(ciphertext);
    defer release(output);
}

/// Return newly allocated plaintext. Always `zero` it before freeing it.
pub fn unseal(a: Allocator, ciphertext: []const u8) ![]u8 {
    if (comptime builtin.os.tag != .windows) return error.CredentialVaultUnavailable;
    const output = try decrypt(ciphertext);
    defer release(output);
    return a.dupe(u8, output.bytes.?[0..output.len]);
}

fn decrypt(ciphertext: []const u8) !DataBlob {
    var buffer: [max_blob_bytes]u8 = undefined;
    defer zero(&buffer);
    const input = try decode(&buffer, ciphertext);
    var output: DataBlob = .{ .len = 0, .bytes = null };
    errdefer release(output);
    if (CryptUnprotectData(&blob(input), null, &blob(entropy), null, null, ui_forbidden, &output) == 0)
        return error.CredentialUnsealFailed;
    if (output.len == 0 or output.len > max_key_bytes) return error.InvalidProviderKey;
    const ptr = output.bytes orelse return error.CredentialUnsealFailed;
    const plaintext = ptr[0..output.len];
    try validatePlaintext(plaintext);
    return output;
}
