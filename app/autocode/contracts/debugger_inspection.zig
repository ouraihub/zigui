//! In-memory presentation data for the approved local debug session.
const std = @import("std");

pub const Text = struct {
    bytes: [192]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Text, raw: []const u8) void {
        self.len = 0;
        var rest = raw;
        while (rest.len > 0 and self.len < self.bytes.len) {
            const n = if (rest[0] < 128) 1 else std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
            if (rest.len < n or self.len + n > self.bytes.len) break;
            const part = rest[0..n];
            const cp = std.unicode.utf8Decode(part) catch 0xfffd;
            if (cp < 32 or (cp >= 127 and cp <= 159) or (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069) or cp == 0xfffd) {
                self.bytes[self.len] = ' ';
                self.len += 1;
            } else {
                @memcpy(self.bytes[self.len..][0..n], part);
                self.len += n;
            }
            rest = rest[n..];
        }
    }

    pub fn text(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Frame = struct { name: Text = .{}, source: Text = .{}, line: ?u32 = null };
pub const Variable = struct { name: Text = .{}, value: Text = .{} };
pub const Snapshot = struct {
    thread: ?u32 = null,
    frames: [20]Frame = undefined,
    frame_count: usize = 0,
    variables: [32]Variable = undefined,
    variable_count: usize = 0,
    console: [24]Text = undefined,
    console_count: usize = 0,
    stack: Status = .idle,
    locals: Status = .idle,

    pub const Status = enum { idle, loading, ready, unavailable };

    pub fn clearStopped(self: *Snapshot) void {
        self.thread = null;
        self.frame_count = 0;
        self.variable_count = 0;
        self.stack = .idle;
        self.locals = .idle;
    }

    pub fn output(self: *Snapshot, text: []const u8) void {
        // Bound both retained lines and per-event work. The console is not logged to disk.
        var lines = std.mem.tokenizeScalar(u8, text[0..@min(text.len, 4096)], '\n');
        for (0..self.console.len) |_| {
            const line = lines.next() orelse break;
            const at = @min(self.console_count, self.console.len - 1);
            if (self.console_count == self.console.len)
                std.mem.copyForwards(Text, self.console[0..at], self.console[1..]);
            self.console[at].set(std.mem.trimEnd(u8, line, "\r"));
            self.console_count = @min(self.console_count + 1, self.console.len);
        }
    }
};
