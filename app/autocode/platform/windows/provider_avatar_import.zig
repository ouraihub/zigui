//! Bounded native provider-avatar import. Windows Imaging Component handles the
//! container formats; only the normalized PNG payload leaves this module.
const std = @import("std");
const ui = @import("zigui_ui");
const decoder = @import("git_avatar_image.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const max_file_bytes = 512 * 1024;

pub const Error = Allocator.Error || decoder.Error || error{ InvalidPath, InvalidImage };

/// Reads an image path and returns an owned `png:` + standard-base64 PNG.
/// The decoded image is a bounded, square thumbnail owned until this result is freed.
pub fn load(a: Allocator, io: Io, path: []const u8) ![]u8 {
    if (path.len == 0 or path.len > Dir.max_path_bytes) return error.InvalidPath;
    const file = Dir.openFileAbsolute(io, path, .{ .allow_directory = false, .follow_symlinks = false }) catch |err| return err;
    defer file.close(io);
    const info = file.stat(io) catch |err| return err;
    if (info.kind != .file or info.size > max_file_bytes) return error.TooLarge;

    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(max_file_bytes));
    defer a.free(bytes);
    var image = try decoder.decodeProvider(a, bytes);
    defer image.deinit(a);
    const png = try ui.png.encode(a, image);
    defer a.free(png);

    const encoded_len = std.base64.standard.Encoder.calcSize(png.len);
    const result = try a.alloc(u8, 4 + encoded_len);
    errdefer a.free(result);
    @memcpy(result[0..4], "png:");
    _ = std.base64.standard.Encoder.encode(result[4..], png);
    return result;
}

test "provider avatar importer rejects an empty path" {
    try std.testing.expectError(error.InvalidPath, load(std.testing.allocator, undefined, ""));
}
