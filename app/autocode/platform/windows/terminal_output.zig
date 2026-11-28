//! A bounded text transcript, not a VT screen emulator: no cursor addressing, colors,
//! alternate screen, device replies, or clipboard operations are interpreted.
const std = @import("std");

pub const capacity = 16 * 1024;
pub const read_size = 4096;

pub const Transcript = struct {
    bytes: [capacity]u8 = undefined,
    next: usize = 0,
    len: usize = 0,

    pub fn append(self: *Transcript, text: []const u8) void {
        const kept = text[text.len -| capacity..];
        const first = @min(kept.len, capacity - self.next);
        @memcpy(self.bytes[self.next..][0..first], kept[0..first]);
        @memcpy(self.bytes[0 .. kept.len - first], kept[first..]);
        self.next = (self.next + kept.len) % capacity;
        self.len = @min(self.len + kept.len, capacity);
    }

    pub fn copyTail(self: *const Transcript, buffer: []u8) []const u8 {
        const len = @min(buffer.len, self.len);
        const start = (capacity + self.next - len) % capacity;
        const first = @min(len, capacity - start);
        @memcpy(buffer[0..first], self.bytes[start..][0..first]);
        @memcpy(buffer[first..len], self.bytes[0 .. len - first]);
        var prefix: usize = 0;
        // A byte-boundary truncation may leave the tail of one codepoint at the start.
        while (prefix < len and isContinuation(buffer[prefix])) : (prefix += 1) {}
        return buffer[prefix..len];
    }
};

pub const Decoder = struct {
    const State = enum { text, escape, intermediate, csi, string, string_escape };
    const replacement = "\xef\xbf\xbd";
    state: State = .text,
    osc: bool = false,
    after_cr: bool = false,
    utf8: [4]u8 = undefined,
    len: u3 = 0,
    total: u3 = 0,

    // Tab expansion is the largest 1-byte input expansion. The extra bytes cover a split
    // UTF-8 sequence or carriage return retained from the previous read.
    pub const Buffer = [4 * read_size + 4]u8;

    pub fn decode(self: *Decoder, input: []const u8, result: *Buffer) []const u8 {
        std.debug.assert(input.len <= read_size);
        var used: usize = 0;
        for (input) |byte| self.push(byte, result, &used);
        return result[0..used];
    }

    pub fn finish(self: *Decoder) []const u8 {
        if (self.len != 0) return replacement;
        return if (self.after_cr) "\n" else "";
    }

    fn push(self: *Decoder, byte: u8, result: *Buffer, used: *usize) void {
        switch (self.state) {
            .string, .string_escape => {
                if ((self.state == .string_escape and byte == '\\') or (self.osc and byte == 7)) {
                    self.state = .text;
                } else {
                    self.state = if (byte == 0x1b) .string_escape else .string;
                }
                return;
            },
            .escape => {
                self.state = switch (byte) {
                    '[' => .csi,
                    ']', 'P', 'X', '^', '_' => .string,
                    0x20...0x2f => .intermediate,
                    0x1b => .escape,
                    else => .text,
                };
                self.osc = byte == ']';
                return;
            },
            .intermediate, .csi => {
                if (byte == 0x1b) {
                    self.state = .escape;
                } else if (byte == 0x18 or byte == 0x1a or
                    (byte >= (if (self.state == .csi) @as(u8, 0x40) else 0x30) and byte <= 0x7e))
                {
                    self.state = .text;
                }
                return;
            },
            .text => {},
        }

        if (self.len != 0) {
            if (isContinuation(byte)) {
                self.utf8[self.len] = byte;
                self.len += 1;
                if (self.len == self.total) {
                    const seq = self.utf8[0..self.len];
                    self.len = 0;
                    const cp = std.unicode.utf8Decode(seq) catch {
                        emit(result, used, replacement);
                        return;
                    };
                    if (!isControl(cp)) emit(result, used, seq);
                }
                return;
            }
            self.len = 0;
            emit(result, used, replacement);
        }
        if (self.after_cr) {
            self.after_cr = false;
            emit(result, used, "\n");
            if (byte == '\n') return;
        }

        switch (byte) {
            0x1b => self.state = .escape,
            '\r' => self.after_cr = true,
            '\n' => emit(result, used, "\n"),
            '\t' => emit(result, used, "    "),
            0...8, 11...12, 14...26, 28...31, 127 => {},
            0x20...0x7e => emit(result, used, &.{byte}),
            else => {
                self.total = std.unicode.utf8ByteSequenceLength(byte) catch {
                    emit(result, used, replacement);
                    return;
                };
                self.utf8[0] = byte;
                self.len = 1;
            },
        }
    }

    fn emit(buffer: *Buffer, used: *usize, bytes: []const u8) void {
        @memcpy(buffer[used.*..][0..bytes.len], bytes);
        used.* += bytes.len;
    }
};

pub fn isControl(cp: u21) bool {
    return cp <= 0x1f or (cp >= 0x7f and cp <= 0x9f) or
        cp == 0x061c or cp == 0x200e or cp == 0x200f or
        (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069);
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

test "split VT sequences and UTF-8 produce plain text" {
    var decoder: Decoder = .{};
    var out: Decoder.Buffer = undefined;
    try std.testing.expectEqualStrings("A", decoder.decode("\x1b[32mA\x1b]52;secret", &out));
    try std.testing.expectEqualStrings("B", decoder.decode("\x1b\\B\xe4\xbd", &out));
    try std.testing.expectEqualStrings("你\nC\xef\xbf\xbd", decoder.decode("\xa0\r\nC\xff\xc2\x9f", &out));
    try std.testing.expectEqualStrings("D\nE", decoder.decode("\x1bPignore\x1b\\D\rE", &out));
}

test "transcript retains a UTF-8 tail across wrap and small snapshots" {
    var history: Transcript = .{};
    const padding: [capacity - 1]u8 = @splat('a');
    history.append(&padding);
    history.append("→Z");
    var tail: [4]u8 = undefined;
    try std.testing.expectEqualStrings("→Z", history.copyTail(&tail));
    try std.testing.expectEqualStrings("Z", history.copyTail(tail[0..3]));
}
