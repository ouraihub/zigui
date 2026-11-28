const std = @import("std");
const proc = @import("zigui_proc");
const t = std.testing;

const OneByte = struct {
    source: []const u8,
    reader: std.Io.Reader,

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *OneByte = @alignCast(@fieldParentPtr("reader", reader));
        if (self.source.len == 0) return error.EndOfStream;
        const n = try writer.write(self.source[0..limit.minInt(1)]);
        self.source = self.source[n..];
        return n;
    }
};

test "single-byte reads separate adjacent frames and count UTF-8 bytes" {
    var buffer: [1]u8 = undefined;
    var input: OneByte = .{
        .source = "cOnTeNt-LeNgTh:\t4 \r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n🚀Content-Length: 0\r\n\r\nContent-Length: 3\r\n\r\na\r\n",
        .reader = .{ .buffer = &buffer, .vtable = &.{ .stream = OneByte.stream }, .seek = 0, .end = 0 },
    };
    var body: [4]u8 = undefined;
    var frames = proc.StdioReader.init(&input.reader, &body);
    for ([_][]const u8{ "🚀", "", "a\r\n" }) |want| try t.expectEqualStrings(want, (try frames.next()).?);
    try t.expectEqual(null, try frames.next());
    try t.expectEqual(null, try frames.next());

    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    try proc.writeStdio(&writer, "🚀");
    try t.expectEqualStrings("Content-Length: 4\r\n\r\n🚀", writer.buffered());
}

test "strict delimiters, duplicate lengths, overflow and truncated streams fail terminally" {
    const cases = [_]struct { bytes: []const u8, err: proc.StdioReader.ReadError }{
        .{ .bytes = "Content-Length: 0\n\n", .err = error.InvalidHeader },
        .{ .bytes = "Content-Length: 0\r\ncontent-length: 0\r\n\r\n", .err = error.InvalidHeader },
        .{ .bytes = "Content-Length: +1\r\n\r\n", .err = error.InvalidHeader },
        .{ .bytes = "Content-Length: 1_0\r\n\r\n", .err = error.InvalidHeader },
        .{ .bytes = "Content-Type: x\r\n\r\n", .err = error.InvalidHeader },
        .{ .bytes = "Content-Length: 99999999999999999999999999\r\n\r\n", .err = error.BodyTooLong },
        .{ .bytes = "Content-Length: 5\r\n\r\n", .err = error.BodyTooLong },
        .{ .bytes = "Content-Length: 4\r\n\r\nabc", .err = error.TruncatedFrame },
        .{ .bytes = "Content-Length: 0\r\n\r", .err = error.TruncatedFrame },
    };
    var storage: [4]u8 = undefined;
    for (cases) |c| {
        var input: std.Io.Reader = .fixed(c.bytes);
        var frames = proc.StdioReader.init(&input, &storage);
        try t.expectError(c.err, frames.next());
        try t.expectError(c.err, frames.next());
    }
}

test "total header limit includes the last CRLF" {
    const limit = proc.StdioReader.max_header_bytes;
    const tail = "\r\nContent-Length: 0\r\n\r\n";
    var bytes: [limit + 1]u8 = @splat('x');
    bytes[1] = ':';
    @memcpy(bytes[limit - tail.len .. limit], tail);
    var input: std.Io.Reader = .fixed(bytes[0..limit]);
    var frames = proc.StdioReader.init(&input, &.{});
    try t.expectEqualStrings("", (try frames.next()).?);
    bytes[limit - tail.len] = 'x';
    @memcpy(bytes[limit + 1 - tail.len ..], tail);
    input = .fixed(&bytes);
    frames = proc.StdioReader.init(&input, &.{});
    try t.expectError(error.HeaderTooLong, frames.next());
}

test "empty input is EOF, while a reader error stays terminal" {
    var input: std.Io.Reader = .fixed("");
    var frames = proc.StdioReader.init(&input, &.{});
    try t.expectEqual(null, try frames.next());
    input = .failing;
    frames = proc.StdioReader.init(&input, &.{});
    try t.expectError(error.ReadFailed, frames.next());
    try t.expectError(error.ReadFailed, frames.next());
}
