//! Physical lines, visual columns, and source-preserving container prefixes.
const std = @import("std");
const md = @import("root.zig");

/// Excludes CRLF from syntax but preserves it between `end` and `next`.
pub const Line = struct {
    start: usize,
    end: usize,
    next: usize,

    /// Read a line by byte offset, without copying its contents.
    pub fn at(bytes: []const u8, start: usize) Line {
        const lf = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
        return .{
            .start = start,
            .end = if (lf > start and bytes[lf - 1] == '\r') lf - 1 else lf,
            .next = if (lf < bytes.len) lf + 1 else lf,
        };
    }
};

/// Markdown horizontal whitespace, not a physical line delimiter.
pub fn space(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn advance(column: u8, ch: u8) u8 {
    return column +| if (ch == '\t') 4 - column % 4 else @as(u8, 1);
}

/// Byte position and layout after a run of indentation and quote markers.
pub const Prefix = struct {
    pos: usize,
    indent: u8 = 0,
    depth: u8 = 0,

    /// Continue from the line start or after a list marker on the same line.
    pub fn scan(start: Prefix, bytes: []const u8, end: usize) Prefix {
        var p = start;
        while (p.pos < end) {
            if (space(bytes[p.pos])) {
                p.indent = advance(p.indent, bytes[p.pos]);
                p.pos += 1;
            } else if (bytes[p.pos] == '>' and p.depth < 255) {
                p.bar(bytes, end);
            } else break;
        }
        return p;
    }

    fn bar(p: *Prefix, bytes: []const u8, end: usize) void {
        p.depth += 1;
        p.pos += 1;
        if (p.pos < end and space(bytes[p.pos])) p.pos += 1;
    }

    /// Match only the opening container, never treating a literal `>` in code as
    /// another quote. Strip up to the fence column, not payload indentation.
    pub fn match(bytes: []const u8, line: Line, block: md.Block) Prefix {
        var p: Prefix = .{ .pos = line.start };
        while (p.depth < block.quote_depth) {
            var next = p;
            while (next.pos < line.end and space(bytes[next.pos])) : (next.pos += 1)
                next.indent = advance(next.indent, bytes[next.pos]);
            if (next.pos == line.end or bytes[next.pos] != '>') break;
            next.bar(bytes, line.end);
            p = next;
        }
        while (p.indent < block.indent and p.pos < line.end and space(bytes[p.pos])) {
            p.indent = advance(p.indent, bytes[p.pos]);
            p.pos += 1;
        }
        return p;
    }
};

/// The hanging indent is set by the list marker, not by a task checkbox.
pub const Item = struct {
    block: md.Block,
    body: Prefix,
};

/// Recognize ordered, bullet and task items at the current container depth.
pub fn listItem(bytes: []const u8, p: Prefix, end: usize) ?Item {
    var pos = p.pos;
    var marker: ?md.Range = null;
    switch (bytes[pos]) {
        '-', '*', '+' => pos += 1,
        '0'...'9' => {
            while (pos < end and std.ascii.isDigit(bytes[pos])) : (pos += 1) {
                if (pos - p.pos == 9) return null;
            }
            if (pos == end or (bytes[pos] != '.' and bytes[pos] != ')')) return null;
            pos += 1;
            marker = .{ .start = p.pos, .end = pos };
        },
        else => return null,
    }
    if (pos < end and !space(bytes[pos])) return null;
    var column = p.indent +| @as(u8, @intCast(pos - p.pos));
    if (pos == end) column +|= 1;
    while (pos < end and space(bytes[pos])) : (pos += 1) column = advance(column, bytes[pos]);
    var checked: ?bool = null;
    if (end - pos >= 3 and bytes[pos] == '[' and bytes[pos + 2] == ']' and
        (pos + 3 == end or space(bytes[pos + 3])))
    {
        checked = switch (bytes[pos + 1]) {
            'x', 'X' => true,
            ' ' => false,
            else => null,
        };
        if (checked != null) {
            pos += 3;
            while (pos < end and space(bytes[pos])) pos += 1;
        }
    }
    return .{
        .block = .{
            .kind = .list_item,
            .text = .{ .start = pos, .end = end },
            .marker = marker,
            .checked = checked,
            .indent = p.indent,
            .quote_depth = p.depth,
        },
        .body = .{ .pos = pos, .indent = column, .depth = p.depth },
    };
}

/// First-line prefixes are already outside `text`. Allocate only for interior gaps.
pub fn content(block: md.Block, source: []const u8, arena: std.mem.Allocator) ![]const u8 {
    const raw = block.text.slice(source);
    if (block.quote_depth == 0 and block.indent == 0) return raw;
    const first_lf = std.mem.indexOfScalar(u8, raw, '\n') orelse return raw;
    var pos = first_lf + 1;
    var copied: usize = 0;
    var start: usize = 0;
    var output: ?[]u8 = null;
    while (pos < raw.len) {
        const line = Line.at(raw, pos);
        const prefix = Prefix.match(raw, line, block);
        if (prefix.pos > pos) {
            if (output == null) output = try arena.alloc(u8, raw.len);
            const chunk = raw[start..pos];
            @memcpy(output.?[copied..][0..chunk.len], chunk);
            copied += chunk.len;
            start = prefix.pos;
        }
        pos = line.next;
    }
    const dest = output orelse return raw;
    const tail = raw[start..];
    @memcpy(dest[copied..][0..tail.len], tail);
    return dest[0 .. copied + tail.len];
}
