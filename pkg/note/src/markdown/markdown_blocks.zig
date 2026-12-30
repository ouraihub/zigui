//! Reading-pane Markdown grammar. All ranges are half-open offsets into the source.
const std = @import("std");
const mem = std.mem;
const table = @import("markdown_table.zig");
pub const Range = @import("../position.zig").Range;

pub const Task = struct { marker: usize, checked: bool };
pub const Formula = struct { edit: Range, closing: ?Range };
pub const Fence = struct {
    language: Range,
    marker: u8,
    count: usize,
    opening: Range,
    closing: ?Range,
    /// Physical code rows, excluding the last row's EOL; null if there are none.
    rows: ?Range,
    /// The clipboard excludes the EOL immediately preceding the closing line.
    copy: ?Range,
    virtual_row: bool,
};
pub const Table = struct { header: Range, divider: Range, columns: usize };

pub const Kind = union(enum) {
    heading: usize,
    paragraph,
    bullet,
    task: Task,
    quote,
    blank,
    formula: Formula,
    code: Fence,
    mermaid: Fence,
    table: Table,
};

pub const Block = struct {
    /// Includes all delimiters, but not the block's final EOL.
    source: Range,
    /// Marker-free for prose-like blocks, trimmed for formulas, raw for fences.
    content: Range,
    kind: Kind,
    /// Start of the next physical line, including an empty line after a final LF.
    after: ?usize = null,
};

/// Physical rows within a supplied range, without EOLs. An empty range has one row.
pub const Lines = struct {
    source: []const u8,
    at: ?usize,

    pub fn init(source: []const u8, range: Range) Lines {
        return .{ .source = source[0..range.end], .at = range.start };
    }

    pub fn next(self: *Lines) ?Range {
        const start = self.at orelse return null;
        const lf = mem.indexOfScalarPos(u8, self.source, start, '\n');
        self.at = if (lf) |end| end + 1 else null;
        const line = mem.trimEnd(u8, self.source[start .. lf orelse self.source.len], "\r");
        return .{ .start = start, .end = start + line.len };
    }
};

pub const Scanner = struct {
    lines: Lines,

    pub fn init(source: []const u8) Scanner {
        return .{ .lines = Lines.init(source, .{ .start = 0, .end = source.len }) };
    }

    pub fn next(self: *Scanner) ?Block {
        const line = self.lines.next() orelse return null;
        const source = self.lines.source;
        const text = source[line.start..line.end];
        const rest = mem.trimStart(u8, text, "#");
        const level = text.len - rest.len;
        var block: Block = if (mem.trim(u8, text, " \t").len == 0)
            row(line, 0, .blank)
        else if (mem.startsWith(u8, text, "```") or mem.startsWith(u8, text, "~~~"))
            self.fence(line, text)
        else if (level > 0 and level <= 6 and mem.startsWith(u8, rest, " "))
            row(line, level + 1, .{ .heading = level })
        else if (mem.startsWith(u8, text, "$$"))
            self.formula(line, text)
        else
            self.scanTable(line, text) orelse prose(line, text);
        block.after = self.lines.at;
        return block;
    }

    fn scanTable(self: *Scanner, header: Range, text: []const u8) ?Block {
        const columns = table.columns(text);
        if (columns == 0) return null;
        const source = self.lines.source;
        var lines = self.lines;
        const divider = lines.next() orelse return null;
        if (!table.isDivider(source[divider.start..divider.end], columns)) return null;
        self.lines = lines;
        var end = divider.end;
        while (lines.next()) |line| {
            if (table.columns(source[line.start..line.end]) != columns) break;
            end = line.end;
            self.lines = lines;
        }
        const range: Range = .{ .start = header.start, .end = end };
        return .{
            .source = range,
            .content = range,
            .kind = .{ .table = .{ .header = header, .divider = divider, .columns = columns } },
        };
    }

    fn formula(self: *Scanner, opening: Range, text: []const u8) Block {
        const source = self.lines.source;
        const first = mem.trimEnd(u8, text, " \t");
        var end = source.len;
        var closing: ?Range = null;
        if (first.len >= 4 and mem.endsWith(u8, first, "$$")) {
            end = opening.end;
            closing = .{ .start = opening.start + first.len - 2, .end = opening.start + first.len };
        } else {
            while (self.lines.next()) |line| {
                const delimiter = trim(source, line, " \t\r");
                if (mem.eql(u8, source[delimiter.start..delimiter.end], "$$")) {
                    end = line.end;
                    closing = delimiter;
                    break;
                }
            }
        }
        const edit: Range = .{ .start = opening.start + 2, .end = if (closing) |line| line.start else source.len };
        return .{
            .source = .{ .start = opening.start, .end = end },
            .content = trim(source, edit, " \t\r\n"),
            .kind = .{ .formula = .{ .edit = edit, .closing = closing } },
        };
    }

    fn fence(self: *Scanner, opening: Range, text: []const u8) Block {
        const source = self.lines.source;
        const marker = text[0];
        const count = text.len - mem.trimStart(u8, text, &.{marker}).len;
        const info = mem.trim(u8, text[count..], " \t");
        const start = self.lines.at orelse source.len;
        var result = Fence{
            .language = trim(source, .{ .start = opening.start + 3, .end = opening.end }, " \t"),
            .marker = marker,
            .count = count,
            .opening = opening,
            .closing = null,
            .rows = null,
            .copy = null,
            .virtual_row = false,
        };
        if (mem.eql(u8, info, "mermaid")) {
            // Only a closed Mermaid block replaces editable code.
            var lines = self.lines;
            while (lines.next()) |line| {
                const trimmed = trim(source, line, " \t\r");
                const delimiter = source[trimmed.start..trimmed.end];
                if (delimiter.len < count or !mem.allEqual(u8, delimiter, marker)) continue;
                result.language = trim(source, .{ .start = opening.start + count, .end = opening.end }, " \t");
                result.closing = line;
                self.lines = lines;
                return .{
                    .source = .{ .start = opening.start, .end = line.end },
                    .content = .{ .start = start, .end = line.start },
                    .kind = .{ .mermaid = result },
                };
            }
        }
        var end = source.len;
        var body_end = source.len;
        while (self.lines.next()) |line| {
            const delimiter = trim(source, line, " \t");
            // The editable code subset closes on exactly three matching markers.
            if (mem.eql(u8, source[delimiter.start..delimiter.end], text[0..3])) {
                end = line.end;
                result.closing = line;
                body_end = line.start;
                result.virtual_row = result.rows == null;
                const copy_end = if (body_end == start) start else if (body_end - start >= 2 and source[body_end - 2] == '\r')
                    body_end - 2
                else
                    body_end - 1;
                result.copy = .{ .start = start, .end = copy_end };
                break;
            }
            result.rows = .{ .start = start, .end = line.end };
        }
        return .{
            .source = .{ .start = opening.start, .end = end },
            .content = .{ .start = start, .end = body_end },
            .kind = .{ .code = result },
        };
    }
};

fn trim(source: []const u8, range: Range, chars: []const u8) Range {
    const text = source[range.start..range.end];
    const rest = mem.trimStart(u8, text, chars);
    const start = range.end - rest.len;
    return .{ .start = start, .end = start + mem.trimEnd(u8, rest, chars).len };
}

fn row(line: Range, skip: usize, kind: Kind) Block {
    return .{ .source = line, .content = .{ .start = line.start + skip, .end = line.end }, .kind = kind };
}

fn prose(line: Range, text: []const u8) Block {
    if (mem.startsWith(u8, text, "> ")) return row(line, 2, .quote);
    const task = mem.trimStart(u8, text, " \t");
    if (task.len >= 6 and bullet(task) and task[2] == '[' and
        mem.indexOfScalar(u8, " xX", task[3]) != null and task[4] == ']' and task[5] == ' ')
    {
        const indent = text.len - task.len;
        return row(line, indent + 6, .{ .task = .{ .marker = line.start + indent + 3, .checked = task[3] != ' ' } });
    }
    return if (bullet(text)) row(line, 2, .bullet) else row(line, 0, .paragraph);
}

fn bullet(text: []const u8) bool {
    return text.len >= 2 and text[1] == ' ' and mem.indexOfScalar(u8, "-+*", text[0]) != null;
}

test "task markers require a separating space after the checkbox" {
    var scan = Scanner.init("- [ ] item\n- [x] item\n  * [X] item\n- [ ]\n- [ ]item");
    for ([_]usize{ 6, 6, 8 }, [_]bool{ false, true, true }) |skip, checked| {
        const block = scan.next().?;
        try std.testing.expect(block.kind == .task);
        try std.testing.expectEqual(block.source.start + skip, block.content.start);
        try std.testing.expectEqual(checked, block.kind.task.checked);
    }
    try std.testing.expect(scan.next().?.kind == .bullet);
    try std.testing.expect(scan.next().?.kind == .bullet);
}

test "virtual rows, trailing rows, and copy ranges preserve fence boundaries" {
    const source = "~~~\r\n ~~~\r\n```\r\nβ\r\r\n```\r\n```\r\n";
    var scan = Scanner.init(source);
    const adjacent = scan.next().?.kind.code;
    try std.testing.expect(adjacent.virtual_row and adjacent.rows == null);
    try std.testing.expectEqual(adjacent.closing.?.start, adjacent.copy.?.end);
    const closed = scan.next().?.kind.code;
    const copy = closed.copy.?;
    try std.testing.expect(copy.valid(source));
    try std.testing.expectEqualStrings("β\r", source[copy.start..copy.end]);
    const open = scan.next().?.kind.code;
    const rows = open.rows.?;
    try std.testing.expect(open.closing == null and !open.virtual_row and open.copy == null);
    try std.testing.expect(rows.start == source.len and rows.end == source.len);
}
