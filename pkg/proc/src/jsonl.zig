//! JSON Lines framing over buffered std.Io streams. Parsing the value is up to the caller.
const std = @import("std");

/// Reads frames synchronously on one thread. Keep the borrowed reader and its buffer alive.
/// For background delivery, copy each returned frame into the message before reading again.
pub const JsonlReader = struct {
    // Internal framing state. Use init and next; do not modify the borrowed reader directly.
    reader: *std.Io.Reader,
    max_line_bytes: usize,
    failure: ?ReadError = null,

    /// The reader's buffer cannot hold the configured line limit plus CRLF.
    pub const InitError = error{BufferTooSmall};
    /// Underlying read failed, or a frame exceeded the limit. Both end the stream for this reader.
    pub const ReadError = error{ ReadFailed, LineTooLong };

    /// `reader.buffer` must have at least `max_line_bytes + 2` bytes of capacity for CRLF.
    pub fn init(reader: *std.Io.Reader, max_line_bytes: usize) InitError!JsonlReader {
        const capacity = reader.buffer.len;
        if (capacity < 2 or max_line_bytes > capacity - 2) return error.BufferTooSmall;
        return .{ .reader = reader, .max_line_bytes = max_line_bytes };
    }

    /// Returns a frame without LF or its preceding CR. Blank frames are empty slices.
    /// Accepts a final frame without LF; returns null at clean EOF. The slice is borrowed until
    /// the next read. After an error, all later calls return that same error, never a partial line.
    pub fn next(self: *JsonlReader) ReadError!?[]const u8 {
        if (self.failure) |err| return err;
        return self.readFrame() catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn readFrame(self: *JsonlReader) ReadError!?[]const u8 {
        const reader = self.reader;
        const limit = self.max_line_bytes;
        var scanned: usize = 0;
        while (true) {
            const bytes = reader.buffered();
            const end = @min(bytes.len, limit + 2);
            if (std.mem.findScalarPos(u8, bytes[0..end], scanned, '\n')) |lf| {
                const cr = lf != 0 and bytes[lf - 1] == '\r';
                const line = bytes[0 .. lf - @intFromBool(cr)];
                if (line.len > limit) return error.LineTooLong;
                reader.toss(lf + 1);
                return line;
            }
            // At most one byte past the limit may still belong to a CRLF delimiter.
            if (end > limit and (end != limit + 1 or bytes[limit] != '\r')) {
                return error.LineTooLong;
            }
            scanned = end;
            reader.fillMore() catch |err| switch (err) {
                error.ReadFailed => return error.ReadFailed,
                error.EndOfStream => {
                    const last = reader.buffered();
                    if (last.len == 0) return null;
                    if (last.len > limit) return error.LineTooLong;
                    reader.toss(last.len);
                    return last;
                },
            };
        }
    }
};

/// Writes one compact JSON value and LF without flushing. Use one writer thread or synchronize
/// whole calls. On `WriteFailed`, the stream may contain a partial frame; do not retry on it.
pub fn writeJsonl(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    try std.json.Stringify.value(value, .{}, writer);
    try writer.writeByte('\n');
}
