//! Provider credentials: printable header bytes, scoped DPAPI and standard base64.
const std = @import("std");
const secrets = @import("zigui_secrets");
const Allocator = std.mem.Allocator;
const codec = std.base64.standard;

pub const max_key_bytes = 2048;
const max_blob_bytes = 4096;
pub const max_ciphertext_bytes = codec.Encoder.calcSize(max_blob_bytes);

// Part of the persisted format. Never retry with an unscoped or different purpose.
const entropy = "zigui_model_provider.api_key";

pub fn zero(bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
}

pub fn validatePlaintext(key: []const u8) error{InvalidProviderKey}!void {
    if (key.len == 0 or key.len > max_key_bytes) return error.InvalidProviderKey;
    // Bearer keys must fit safely in one HTTP header and a process environment value.
    for (key) |c| if (c <= ' ' or c >= 0x7f) return error.InvalidProviderKey;
}

/// Return newly allocated base64 ciphertext. The caller owns and wipes its input.
pub fn seal(a: Allocator, plaintext: []const u8) ![]u8 {
    try validatePlaintext(plaintext);
    var output = secrets.seal(plaintext, entropy) catch |err| switch (err) {
        error.Unsupported => return error.CredentialVaultUnavailable,
        else => return error.CredentialSealFailed,
    };
    defer output.deinit();
    if (output.bytes.len > max_blob_bytes) return error.CredentialSealFailed;
    const ciphertext = try a.alloc(u8, codec.Encoder.calcSize(output.bytes.len));
    _ = codec.Encoder.encode(ciphertext, output.bytes);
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
    var output = try decrypt(ciphertext);
    output.deinit();
}

/// Return newly allocated plaintext. Always `zero` it before freeing it.
pub fn unseal(a: Allocator, ciphertext: []const u8) ![]u8 {
    var output = try decrypt(ciphertext);
    defer output.deinit();
    return a.dupe(u8, output.bytes);
}

fn decrypt(ciphertext: []const u8) !secrets.Owned {
    if (comptime @import("builtin").os.tag != .windows) return error.CredentialVaultUnavailable;
    var buffer: [max_blob_bytes]u8 = undefined;
    defer zero(&buffer);
    const input = try decode(&buffer, ciphertext);
    var output = secrets.open(input, entropy) catch return error.CredentialUnsealFailed;
    errdefer output.deinit();
    try validatePlaintext(output.bytes);
    return output;
}
