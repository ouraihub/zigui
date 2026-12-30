//! Incremental parser for UTF-8 server-sent events. Does not reconnect or dispatch at EOF.
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// A dispatched event. Slices are borrowed until the iterator advances or the parser is reused.
pub const Event = struct {
    data: []const u8,
    event: []const u8,
    id: []const u8,
};

/// Single-threaded SSE parser. Use a fresh parser for each stream.
pub const Sse = struct {
    /// Maximum total UTF-8 bytes in a dispatched event's fields (excluding default metadata).
    pub const max_event_bytes = 4 * 1024 * 1024;
    /// `EventTooLarge` means the event payload or the parser's per-line bound was exceeded.
    pub const Error = error{EventTooLarge} || Allocator.Error;

    allocator: Allocator,
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    event: std.ArrayList(u8) = .empty,
    id: std.ArrayList(u8) = .empty,
    retry_ms: ?u64 = null,
    first_line: bool = true,
    skip_lf: bool = false,
    has_data: bool = false,
    dispatched: bool = false,
    /// Sticky: strict consumers must not execute data repaired with U+FFFD.
    invalid_utf8: bool = false,

    /// The allocator must outlive the parser. Do not copy a parser after first use.
    pub fn init(allocator: Allocator) Sse {
        return .{ .allocator = allocator };
    }

    /// Discards any unfinished event, including a final event with no blank line.
    pub fn deinit(self: *Sse) void {
        self.line.deinit(self.allocator);
        self.data.deinit(self.allocator);
        self.event.deinit(self.allocator);
        self.id.deinit(self.allocator);
        self.* = undefined;
    }

    /// Check after exhausting the last iterator. Never synthesize an event at EOF.
    pub fn unfinished(self: *const Sse) bool {
        return self.line.items.len != 0 or (!self.dispatched and
            (self.has_data or self.event.items.len != 0));
    }

    /// The most recent valid `retry` directive in milliseconds, or null if none was seen.
    pub fn retryMilliseconds(self: *const Sse) ?u64 {
        return self.retry_ms;
    }

    /// Borrows `bytes` until the returned iterator is exhausted. Drain it before feeding more.
    pub fn feed(self: *Sse, bytes: []const u8) Iterator {
        return .{ .parser = self, .remaining = bytes };
    }

    /// Consume a feed in order; do not copy the iterator or interleave feeds.
    pub const Iterator = struct {
        parser: *Sse,
        remaining: []const u8,

        /// Returns null when this feed is exhausted, not necessarily at the end of the stream.
        /// If an error is returned, stop feeding and deinitialize the parser.
        pub fn next(self: *Iterator) Error!?Event {
            const s = self.parser;
            if (s.dispatched) s.resetEvent();
            while (self.remaining.len != 0) {
                if (s.skip_lf) {
                    s.skip_lf = false;
                    if (self.remaining[0] == '\n') {
                        self.remaining = self.remaining[1..];
                        continue;
                    }
                }
                const end = std.mem.findAny(u8, self.remaining, "\r\n");
                const piece = self.remaining[0 .. end orelse self.remaining.len];
                // Allow the longest recognized field prefix and leading BOM in addition to data.
                if (piece.len > max_event_bytes + 10 - s.line.items.len)
                    return error.EventTooLarge;
                try s.line.appendSlice(s.allocator, piece);
                if (end) |index| {
                    s.skip_lf = self.remaining[index] == '\r';
                    self.remaining = self.remaining[index + 1 ..];
                    if (try s.endLine()) |event| return event;
                } else {
                    self.remaining = &.{};
                }
            }
            return null;
        }
    };

    fn resetEvent(s: *Sse) void {
        s.data.clearRetainingCapacity();
        s.event.clearRetainingCapacity();
        s.has_data = false;
        s.dispatched = false;
    }

    fn endLine(s: *Sse) Error!?Event {
        var line = s.line.items;
        defer s.line.clearRetainingCapacity();
        if (s.first_line) {
            s.first_line = false;
            if (std.mem.startsWith(u8, line, "\xef\xbb\xbf")) line = line[3..];
        }
        if (line.len == 0) {
            if (!s.has_data) {
                s.resetEvent();
                return null;
            }
            s.dispatched = true;
            return .{
                .data = s.data.items,
                .event = if (s.event.items.len == 0) "message" else s.event.items,
                .id = s.id.items,
            };
        }
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        const field = line[0..colon];
        var value = if (colon < line.len) line[colon + 1 ..] else line[line.len..];
        if (value.len != 0 and value[0] == ' ') value = value[1..];
        if (eql(u8, field, "data")) {
            const limit = max_event_bytes - s.event.items.len - s.id.items.len;
            if (s.has_data) try s.appendBounded(&s.data, "\n", limit);
            try s.appendUtf8(&s.data, value, limit);
            s.has_data = true;
        } else if (eql(u8, field, "event")) {
            s.event.clearRetainingCapacity();
            try s.appendUtf8(&s.event, value, max_event_bytes - s.data.items.len - s.id.items.len);
        } else if (eql(u8, field, "id") and std.mem.findScalar(u8, value, 0) == null) {
            s.id.clearRetainingCapacity();
            try s.appendUtf8(&s.id, value, max_event_bytes - s.data.items.len - s.event.items.len);
        } else if (eql(u8, field, "retry") and value.len != 0) {
            for (value) |b| if (!std.ascii.isDigit(b)) return null;
            s.retry_ms = std.fmt.parseInt(u64, value, 10) catch std.math.maxInt(u64);
        }
        return null;
    }

    fn appendBounded(s: *Sse, dst: *std.ArrayList(u8), bytes: []const u8, limit: usize) Error!void {
        if (bytes.len > limit - dst.items.len) return error.EventTooLarge;
        try dst.appendSlice(s.allocator, bytes);
    }

    fn appendUtf8(s: *Sse, dst: *std.ArrayList(u8), raw: []const u8, limit: usize) Error!void {
        if (std.unicode.utf8ValidateSlice(raw)) return s.appendBounded(dst, raw, limit);
        s.invalid_utf8 = true;
        var start: usize = 0;
        var i: usize = 0;
        while (i < raw.len) {
            const lead = raw[i];
            const len: usize = switch (lead) {
                0...0x7f => 1,
                0xc2...0xdf => 2,
                0xe0...0xef => 3,
                0xf0...0xf4 => 4,
                else => 0,
            };
            var prefix: usize = 1;
            while (prefix < len and prefix < raw.len - i) : (prefix += 1) {
                const b = raw[i + prefix];
                if (b < 0x80 or b > 0xbf) break;
                if (prefix == 1 and switch (lead) {
                    0xe0 => b < 0xa0,
                    0xed => b > 0x9f,
                    0xf0 => b < 0x90,
                    0xf4 => b > 0x8f,
                    else => false,
                }) break;
            }
            if (len == prefix) {
                i += prefix;
                continue;
            }
            // Replace the malformed prefix, leaving the offending next byte for reprocessing.
            try s.appendBounded(dst, raw[start..i], limit);
            try s.appendBounded(dst, &std.unicode.replacement_character_utf8, limit);
            i += prefix;
            start = i;
        }
        try s.appendBounded(dst, raw[start..], limit);
    }
};
