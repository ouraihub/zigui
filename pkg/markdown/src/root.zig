//! Bounded Markdown block parsing with source ranges and incremental appends.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Errors returned while growing the document's owned source and block storage.
pub const Error = Allocator.Error;

/// A half-open byte range into `Document.source()`.
pub const Range = struct {
    start: usize,
    end: usize,

    /// Returns the borrowed bytes in this range. The range must belong to `bytes`.
    pub fn slice(self: Range, bytes: []const u8) []const u8 {
        return bytes[self.start..self.end];
    }
};

/// The block forms recognized by this deliberately bounded parser.
pub const Kind = enum {
    paragraph,
    heading,
    quote,
    list_item,
    code,
    table,
};

/// A parsed block. Its range is borrowed from the document and expires on mutation.
pub const Block = struct {
    /// The recognized block form.
    kind: Kind,
    /// Paragraph, heading, quote, and list ranges contain their content. Code excludes
    /// fences. A table range is raw and includes its header, separator, and data rows.
    text: Range,
    /// The number of leading `#` characters for headings, otherwise zero.
    level: u8 = 0,
};

/// The inline forms exposed by `InlineIterator`.
pub const InlineKind = enum { link, code };

/// One inline span. `text` is link label or code contents; links also have `destination`.
pub const Span = struct {
    kind: InlineKind,
    /// The complete source syntax, including backticks or link delimiters.
    source: Range,
    text: Range,
    destination: ?Range = null,
};

/// Single-pass iterator over links and backtick code spans in a block.
/// The iterator borrows the document source and is invalid after document mutation.
pub const InlineIterator = struct {
    bytes: []const u8,
    start: usize,
    end: usize,
    cursor: usize,

    /// Returns the next link or code span, or null after the block is exhausted.
    pub fn next(self: *InlineIterator) ?Span {
        const bytes = self.bytes[0..self.end];
        while (self.cursor < bytes.len) {
            const at = self.cursor;
            self.cursor += 1;
            switch (bytes[at]) {
                '\\' => self.cursor = @min(bytes.len, self.cursor + 1),
                '`' => {
                    const end = std.mem.indexOfScalarPos(u8, bytes, at + 1, '`') orelse continue;
                    self.cursor = end + 1;
                    return .{
                        .kind = .code,
                        .source = .{ .start = at, .end = self.cursor },
                        .text = .{ .start = at + 1, .end = end },
                    };
                },
                '[' => {
                    if (at > self.start and bytes[at - 1] == '!') continue;
                    const end = std.mem.indexOfAnyPos(u8, bytes, at + 1, "[]\n") orelse continue;
                    if (bytes[end] != ']' or end + 1 == bytes.len or bytes[end + 1] != '(')
                        continue;
                    const close = std.mem.indexOfAnyPos(u8, bytes, end + 2, ") [\t\r\n(") orelse
                        continue;
                    if (bytes[close] != ')') continue;
                    self.cursor = close + 1;
                    return .{
                        .kind = .link,
                        .source = .{ .start = at, .end = self.cursor },
                        .text = .{ .start = at + 1, .end = end },
                        .destination = .{ .start = end + 2, .end = close },
                    };
                },
                else => {},
            }
        }
        return null;
    }
};

/// An owned Markdown source and its borrowed block index.
///
/// This parser is single-threaded. `replace` and `append` copy their input; all slices returned
/// by `source`, `blocks`, `Range.slice`, and inline iterators expire at the next mutation.
pub const Document = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    parsed: std.ArrayList(Block) = .empty,
    starts: std.ArrayList(usize) = .empty,

    /// Creates an empty document using `allocator` for all owned storage.
    pub fn init(allocator: Allocator) Document {
        return .{ .allocator = allocator };
    }

    /// Releases source and parsed block storage. The document must not be used afterward.
    pub fn deinit(self: *Document) void {
        self.bytes.deinit(self.allocator);
        self.parsed.deinit(self.allocator);
        self.starts.deinit(self.allocator);
        self.* = undefined;
    }

    /// Replaces the source and parses it as one complete document.
    pub fn replace(self: *Document, input: []const u8) Error!void {
        self.bytes.clearRetainingCapacity();
        self.parsed.clearRetainingCapacity();
        self.starts.clearRetainingCapacity();
        try self.bytes.appendSlice(self.allocator, input);
        try self.parseFrom(0);
    }

    /// Appends bytes and reparses the undecided suffix rather than the entire document.
    pub fn append(self: *Document, input: []const u8) Error!void {
        if (input.len == 0) return;
        // The last block can extend or merge into its predecessor when a line changes kind.
        const keep = self.starts.items.len -| 2;
        const start = if (self.starts.items.len == 0) 0 else self.starts.items[keep];
        try self.bytes.appendSlice(self.allocator, input);
        self.starts.items.len = keep;
        self.parsed.items.len = keep;
        try self.parseFrom(start);
    }

    /// Returns the owned source bytes. The slice expires at the next mutation.
    pub fn source(self: *const Document) []const u8 {
        return self.bytes.items;
    }

    /// Returns parsed blocks in source order. The slice expires at the next mutation.
    pub fn blocks(self: *const Document) []const Block {
        return self.parsed.items;
    }

    /// Creates an iterator over links and backtick code spans in `block`.
    pub fn inlines(self: *const Document, block: Block) InlineIterator {
        return .{
            .bytes = self.bytes.items,
            .start = block.text.start,
            .end = block.text.end,
            .cursor = block.text.start,
        };
    }

    const Line = struct { start: usize, end: usize, next: usize };
    const Fence = struct { marker: u8, count: usize };

    fn parseFrom(self: *Document, from: usize) Error!void {
        var pos = from;
        while (pos < self.bytes.items.len) {
            const line = nextLine(self.bytes.items, pos);
            if (blank(self.bytes.items[line.start..line.end])) {
                pos = line.next;
                continue;
            }
            if (parseFence(self.bytes.items[line.start..line.end])) |fence| {
                try self.parseCode(line, fence);
                pos = self.nextAfterCode(line, fence);
                continue;
            }
            if (heading(self.bytes.items, line)) |result| {
                try self.addBlock(line.start, .{
                    .kind = .heading,
                    .text = result.text,
                    .level = result.level,
                });
                pos = line.next;
                continue;
            }
            if (quote(self.bytes.items, line)) |text| {
                try self.addBlock(line.start, .{ .kind = .quote, .text = text });
                pos = line.next;
                continue;
            }
            if (listItem(self.bytes.items, line)) |text| {
                try self.addBlock(line.start, .{ .kind = .list_item, .text = text });
                pos = line.next;
                continue;
            }
            if (tableAt(self.bytes.items, line)) |table| {
                try self.addBlock(line.start, .{ .kind = .table, .text = table.range });
                pos = table.next;
                continue;
            }
            const end = self.paragraphEnd(line);
            try self.addBlock(line.start, .{ .kind = .paragraph, .text = .{ .start = line.start, .end = end.end } });
            pos = end.next;
        }
    }

    fn paragraphEnd(self: *const Document, first: Line) Line {
        var last = first;
        var pos = first.next;
        while (pos < self.bytes.items.len) {
            const line = nextLine(self.bytes.items, pos);
            if (blank(self.bytes.items[line.start..line.end]) or isBlockStart(self.bytes.items, line)) break;
            last = line;
            pos = line.next;
        }
        return .{ .start = first.start, .end = last.end, .next = pos };
    }

    fn parseCode(self: *Document, opening: Line, fence: Fence) Error!void {
        const body_start = opening.next;
        var pos = body_start;
        while (pos < self.bytes.items.len) {
            const line = nextLine(self.bytes.items, pos);
            if (closingFence(self.bytes.items[line.start..line.end], fence)) {
                try self.addBlock(opening.start, .{
                    .kind = .code,
                    .text = .{ .start = body_start, .end = line.start },
                });
                return;
            }
            pos = line.next;
        }
        try self.addBlock(opening.start, .{
            .kind = .code,
            .text = .{ .start = body_start, .end = self.bytes.items.len },
        });
    }

    fn nextAfterCode(self: *const Document, opening: Line, fence: Fence) usize {
        var pos = opening.next;
        while (pos < self.bytes.items.len) {
            const line = nextLine(self.bytes.items, pos);
            if (closingFence(self.bytes.items[line.start..line.end], fence)) return line.next;
            pos = line.next;
        }
        return self.bytes.items.len;
    }

    fn addBlock(self: *Document, start: usize, block: Block) Error!void {
        try self.starts.append(self.allocator, start);
        errdefer _ = self.starts.pop();
        try self.parsed.append(self.allocator, block);
    }
};

fn nextLine(bytes: []const u8, start: usize) Document.Line {
    const newline = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse return .{
        .start = start,
        .end = if (start < bytes.len and bytes[bytes.len - 1] == '\r') bytes.len - 1 else bytes.len,
        .next = bytes.len,
    };
    return .{
        .start = start,
        .end = if (newline > start and bytes[newline - 1] == '\r') newline - 1 else newline,
        .next = newline + 1,
    };
}

fn blank(line: []const u8) bool {
    for (line) |byte| if (byte != ' ' and byte != '\t') return false;
    return true;
}

fn heading(bytes: []const u8, line: Document.Line) ?struct { text: Range, level: u8 } {
    var pos = line.start;
    while (pos < line.end and pos - line.start < 3 and bytes[pos] == ' ') pos += 1;
    const hashes = pos;
    while (pos < line.end and bytes[pos] == '#') pos += 1;
    const count = pos - hashes;
    if (count == 0 or count > 6) return null;
    if (pos < line.end and bytes[pos] != ' ' and bytes[pos] != '\t') return null;
    while (pos < line.end and (bytes[pos] == ' ' or bytes[pos] == '\t')) pos += 1;
    return .{ .text = .{ .start = pos, .end = line.end }, .level = @intCast(count) };
}

fn quote(bytes: []const u8, line: Document.Line) ?Range {
    var pos = line.start;
    while (pos < line.end and pos - line.start < 3 and bytes[pos] == ' ') pos += 1;
    if (pos >= line.end or bytes[pos] != '>') return null;
    pos += 1;
    if (pos < line.end and (bytes[pos] == ' ' or bytes[pos] == '\t')) pos += 1;
    return .{ .start = pos, .end = line.end };
}

fn listItem(bytes: []const u8, line: Document.Line) ?Range {
    var pos = line.start;
    while (pos < line.end and pos - line.start < 3 and bytes[pos] == ' ') pos += 1;
    if (pos + 1 >= line.end) return null;
    if ((bytes[pos] == '-' or bytes[pos] == '*' or bytes[pos] == '+') and
        (bytes[pos + 1] == ' ' or bytes[pos + 1] == '\t'))
    {
        pos += 2;
    } else {
        const digits = pos;
        while (pos < line.end and bytes[pos] >= '0' and bytes[pos] <= '9') pos += 1;
        if (pos == digits or pos + 1 >= line.end or bytes[pos] != '.' or
            (bytes[pos + 1] != ' ' and bytes[pos + 1] != '\t')) return null;
        pos += 2;
    }
    while (pos < line.end and (bytes[pos] == ' ' or bytes[pos] == '\t')) pos += 1;
    return .{ .start = pos, .end = line.end };
}

fn parseFence(line: []const u8) ?Document.Fence {
    var pos: usize = 0;
    while (pos < line.len and pos < 3 and line[pos] == ' ') pos += 1;
    if (pos + 2 >= line.len or (line[pos] != '`' and line[pos] != '~')) return null;
    const marker = line[pos];
    var count: usize = 0;
    while (pos < line.len and line[pos] == marker) : (pos += 1) count += 1;
    if (count < 3) return null;
    return .{ .marker = marker, .count = count };
}

fn closingFence(line: []const u8, fence: Document.Fence) bool {
    var pos: usize = 0;
    while (pos < line.len and pos < 3 and line[pos] == ' ') pos += 1;
    var count: usize = 0;
    while (pos < line.len and line[pos] == fence.marker) : (pos += 1) count += 1;
    if (count < fence.count) return false;
    return blank(line[pos..]);
}

fn isBlockStart(bytes: []const u8, line: Document.Line) bool {
    return parseFence(bytes[line.start..line.end]) != null or
        heading(bytes, line) != null or quote(bytes, line) != null or
        listItem(bytes, line) != null or tableAt(bytes, line) != null;
}

fn tableAt(bytes: []const u8, first: Document.Line) ?struct { range: Range, next: usize } {
    if (std.mem.indexOfScalar(u8, bytes[first.start..first.end], '|') == null) return null;
    if (first.next >= bytes.len) return null;
    const separator = nextLine(bytes, first.next);
    if (!tableSeparator(bytes[separator.start..separator.end])) return null;
    var last = separator;
    var pos = separator.next;
    while (pos < bytes.len) {
        const line = nextLine(bytes, pos);
        if (blank(bytes[line.start..line.end]) or
            std.mem.indexOfScalar(u8, bytes[line.start..line.end], '|') == null) break;
        last = line;
        pos = line.next;
    }
    return .{ .range = .{ .start = first.start, .end = last.end }, .next = pos };
}

fn tableSeparator(line: []const u8) bool {
    var text = std.mem.trim(u8, line, " \t");
    if (text.len == 0) return false;
    if (text[0] == '|') text = text[1..];
    if (text.len != 0 and text[text.len - 1] == '|') text = text[0 .. text.len - 1];
    var cells = std.mem.splitScalar(u8, text, '|');
    while (cells.next()) |cell| {
        const dashes = std.mem.trim(u8, std.mem.trim(u8, cell, " \t"), ":");
        if (dashes.len < 3 or std.mem.indexOfNone(u8, dashes, "-") != null) return false;
    }
    return true;
}

test {
    _ = Document;
    _ = InlineIterator;
}
