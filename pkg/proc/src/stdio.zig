//! Content-Length framing for stdio protocols. JSON parsing belongs to the caller.
const std = @import("std");

pub const StdioReader = struct {
    /// Includes all header fields and the final blank line's CRLF.
    pub const max_header_bytes = 8 * 1024;
    pub const ReadError = error{ ReadFailed, InvalidHeader, HeaderTooLong, BodyTooLong, TruncatedFrame };

    reader: *std.Io.Reader,
    body: []u8,
    failure: ?ReadError = null,

    /// Borrow a reader and separate caller-owned storage whose length caps each frame
    /// body. Returned frames borrow that storage until the next call.
    pub fn init(reader: *std.Io.Reader, body: []u8) StdioReader {
        return .{ .reader = reader, .body = body };
    }

    /// Returns null at EOF between frames, including after a zero-length body. A malformed,
    /// truncated or oversized frame permanently ends the stream without returning a prefix.
    pub fn next(self: *StdioReader) ReadError!?[]const u8 {
        if (self.failure) |err| return err;
        return self.readFrame() catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn readFrame(self: *StdioReader) ReadError!?[]const u8 {
        var header: [max_header_bytes]u8 = undefined;
        var used: usize = 0;
        var start: usize = 0;
        var length: ?usize = null;
        while (used < header.len) {
            self.reader.readSliceAll(header[used..][0..1]) catch |err| switch (err) {
                error.EndOfStream => return if (used == 0) null else error.TruncatedFrame,
                error.ReadFailed => return error.ReadFailed,
            };
            used += 1;
            if (header[used - 1] != '\n') continue;
            if (used - start < 2 or header[used - 2] != '\r') return error.InvalidHeader;
            const line = header[start .. used - 2];
            if (line.len == 0) {
                const body = self.body[0 .. length orelse return error.InvalidHeader];
                self.reader.readSliceAll(body) catch |err| switch (err) {
                    error.EndOfStream => return error.TruncatedFrame,
                    error.ReadFailed => return error.ReadFailed,
                };
                return body;
            }
            const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidHeader;
            if (colon == 0) return error.InvalidHeader;
            for (line[0..colon]) |c| {
                if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
                    return error.InvalidHeader;
            }
            for (line[colon + 1 ..]) |c| {
                if (c != '\t' and (c < ' ' or c > '~')) return error.InvalidHeader;
            }
            if (std.ascii.eqlIgnoreCase(line[0..colon], "Content-Length")) {
                if (length != null) return error.InvalidHeader;
                const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
                if (value.len == 0) return error.InvalidHeader;
                for (value) |c| if (!std.ascii.isDigit(c)) return error.InvalidHeader;
                length = std.fmt.parseInt(usize, value, 10) catch return error.BodyTooLong;
                if (length.? > self.body.len) return error.BodyTooLong;
            }
            start = used;
        }
        return error.HeaderTooLong;
    }
};

/// Write a whole frame without flushing. `body.len` is the encoded byte count; the caller
/// caps it before writing and serializes concurrent writers. A failed write is terminal.
pub fn writeStdio(writer: *std.Io.Writer, body: []const u8) std.Io.Writer.Error!void {
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
}
