//! RGB8 PNG encoding with standard-library zlib compression.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// Encode a nonempty square RGB8 image (up to 2048 pixels per side). Caller frees the bytes.
pub fn encode(gpa: Allocator, width: usize, rgb: []const u8) Allocator.Error![]u8 {
    var compressed = try std.Io.Writer.Allocating.initCapacity(gpa, 4096);
    defer compressed.deinit();
    const scratch = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(scratch);
    const compressor = try gpa.create(flate.Compress);
    defer gpa.destroy(compressor);
    // The backing writer allocates memory only, so WriteFailed means OutOfMemory.
    compressor.* = flate.Compress.init(&compressed.writer, scratch, .zlib, .fastest) catch
        return error.OutOfMemory;
    const row_len = width * 3;
    for (0..width) |y| {
        compressor.writer.writeByte(0) catch return error.OutOfMemory;
        compressor.writer.writeAll(rgb[y * row_len ..][0..row_len]) catch return error.OutOfMemory;
    }
    compressor.finish() catch return error.OutOfMemory;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(width), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(width), .big);
    ihdr[8..13].* = .{ 8, 2, 0, 0, 0 };
    try chunk(&out, gpa, "IHDR", &ihdr);
    try chunk(&out, gpa, "IDAT", compressed.written());
    try chunk(&out, gpa, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    tag: *const [4]u8,
    data: []const u8,
) Allocator.Error!void {
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, @intCast(data.len), .big);
    try out.appendSlice(gpa, &n);
    try out.appendSlice(gpa, tag);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    std.mem.writeInt(u32, &n, crc.final(), .big);
    try out.appendSlice(gpa, &n);
}
