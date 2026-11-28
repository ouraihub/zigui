//! Exercises JSONL independently of the operating system and process launch.
const std = @import("std");
const proc = @import("zigui_proc");
const testing = std.testing;

const Chunks = struct {
    source: []const u8,
    size: usize,
    reader: std.Io.Reader,

    fn init(source: []const u8, size: usize, buffer: []u8) Chunks {
        return .{
            .source = source,
            .size = size,
            .reader = .{ .buffer = buffer, .vtable = &.{ .stream = stream }, .seek = 0, .end = 0 },
        };
    }

    fn stream(
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const self: *Chunks = @alignCast(@fieldParentPtr("reader", reader));
        if (self.source.len == 0) return error.EndOfStream;
        const len = limit.minInt(@min(self.source.len, self.size));
        const n = try writer.write(self.source[0..len]);
        self.source = self.source[n..];
        return n;
    }
};

test "split LF and CRLF, blank lines, and final line without LF" {
    for (1..9) |chunk_size| {
        var buffer: [8]u8 = undefined;
        var chunks = Chunks.init("true\r\n\n[1, 2]\r\n0\nfalse", chunk_size, &buffer);
        var reader = try proc.JsonlReader.init(&chunks.reader, 6);
        for ([_][]const u8{ "true", "", "[1, 2]", "0", "false" }) |expected| {
            try testing.expectEqualStrings(expected, (try reader.next()).?);
        }
        try testing.expectEqual(null, try reader.next());
        try testing.expectEqual(null, try reader.next());
    }
}

test "line limit is in bytes, excludes CRLF, and fails without returning a prefix" {
    var buffer: [6]u8 = undefined;
    var chunks = Chunks.init("null\r\n12345\ntrue\n", 1, &buffer);
    try testing.expectError(error.BufferTooSmall, proc.JsonlReader.init(&chunks.reader, 5));
    var reader = try proc.JsonlReader.init(&chunks.reader, 4);
    try testing.expectEqualStrings("null", (try reader.next()).?);
    try testing.expectError(error.LineTooLong, reader.next());
    try testing.expectError(error.LineTooLong, reader.next());

    chunks = Chunks.init("12345", 1, &buffer);
    reader = try proc.JsonlReader.init(&chunks.reader, 4);
    try testing.expectError(error.LineTooLong, reader.next());

    var large_buffer: [128]u8 = undefined;
    chunks = Chunks.init("1234\rx\n", large_buffer.len, &large_buffer);
    reader = try proc.JsonlReader.init(&chunks.reader, 4);
    try testing.expectError(error.LineTooLong, reader.next());

    chunks = Chunks.init("\"界\"\n", 1, &buffer);
    reader = try proc.JsonlReader.init(&chunks.reader, 4);
    try testing.expectError(error.LineTooLong, reader.next());
}

test "read failures are terminal" {
    var buffer: [8]u8 = undefined;
    var input = std.Io.Reader.failing;
    input.buffer = &buffer;
    var reader = try proc.JsonlReader.init(&input, 6);
    try testing.expectError(error.ReadFailed, reader.next());
    try testing.expectError(error.ReadFailed, reader.next());
}

test "compact writer escapes embedded line breaks and appends one LF per value" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try proc.writeJsonl(&writer, .{ .text = "a\r\nb" });
    try proc.writeJsonl(&writer, 42);
    try testing.expectEqualStrings("{\"text\":\"a\\r\\nb\"}\n42\n", writer.buffered());
}
