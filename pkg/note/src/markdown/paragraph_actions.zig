//! Pure Markdown source edits. Apply the half-open replacement as one transaction.
const std = @import("std");
const mem = std.mem;

pub const Kind = enum {
    heading1,
    heading2,
    heading3,
    heading4,
    heading5,
    heading6,
    paragraph,
    promote,
    demote,
    bullet,
    ordered,
    task,
    toggle_task,
    quote,
    indent,
    outdent,
    above,
    below,
    table,
    fence,
    formula,
    mermaid,
    rule,
    footnote,
    toc,
    front_matter,
    html,
    note,
    tip,
    important,
    warning,
    caution,
};

pub const Edit = struct {
    from: usize,
    to: usize,
    /// Owned by the caller; free with the supplied allocator.
    text: []const u8,
    /// Absolute selection byte offsets in the resulting document.
    start: usize,
    end: usize,
};

const Range = struct { from: usize, to: usize };
const headings = [_][]const u8{ "", "# ", "## ", "### ", "#### ", "##### ", "###### " };
const max_table = 20;

/// LF source snippets for slash completion; no rendering support is implied.
pub fn template(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .heading1, .heading2, .heading3, .heading4, .heading5, .heading6 => headings[@backingInt(kind) + 1],
        .bullet => "- ",
        .ordered => "1. ",
        .task => "- [ ] ",
        .quote => "> ",
        .table => "|  |  |\n| --- | --- |\n|  |  |\n",
        .fence => "```\n\n```",
        .formula => "$$\n\n$$",
        .mermaid => "```mermaid\n\n```",
        .rule => "---",
        .footnote => "[^1]: ",
        .toc => "[TOC]",
        .front_matter => "---\ntitle: \n---",
        .html => "<div>\n\n</div>",
        .note => "> [!NOTE]\n> ",
        .tip => "> [!TIP]\n> ",
        .important => "> [!IMPORTANT]\n> ",
        .warning => "> [!WARNING]\n> ",
        .caution => "> [!CAUTION]\n> ",
        else => null,
    };
}

/// True for a valid byte range whose affected lines are outside code fences.
pub fn canEditLines(text: []const u8, start: usize, end: usize) bool {
    return safeLines(text, affected(text, start, end) orelse return false);
}

pub fn enabled(text: []const u8, start: usize, end: usize, kind: Kind) bool {
    const range = affected(text, start, end) orelse return false;
    if (!safeLines(text, range)) return false;
    if (isLineAction(kind)) return lineSize(text, range, start != end, kind) != null;
    return blockEnabled(text, range, kind);
}

/// Invalid boundary offsets return InvalidRange. Protected or unchanged edits
/// return null without allocating. Existing line endings are preserved.
pub fn plan(allocator: mem.Allocator, text: []const u8, start: usize, end: usize, kind: Kind, crlf: bool) !?Edit {
    const range = affected(text, start, end) orelse return error.InvalidRange;
    if (!safeLines(text, range)) return null;
    if (isLineAction(kind)) return linePlan(allocator, text, range, start, end, kind);
    if (!blockEnabled(text, range, kind)) return null;
    const eol: []const u8 = if (crlf) "\r\n" else "\n";
    const before = if (previousNonblank(text, range.from)) eol else "";
    switch (kind) {
        .above => return try makeEdit(allocator, .{ .from = range.from, .to = range.from }, &.{eol}, 0),
        .below => return try makeEdit(allocator, .{ .from = range.to, .to = range.to }, &.{eol}, eol.len),
        .table => return try makeTable(allocator, text, range, eol, 2, 1),
        .footnote => return try footnotePlan(allocator, text, range, eol),
        .rule => return try makeEdit(allocator, range, &.{ before, "---" }, before.len + 3),
        .front_matter => {
            const at = documentStart(text);
            const yaml = if (crlf) "---\r\ntitle: \r\n---" else template(.front_matter).?;
            const tail = if (at == text.len) "" else if (crlf) "\r\n" else "\n";
            const caret = mem.lastIndexOfScalar(u8, yaml, '\n').? - @intFromBool(crlf);
            return try makeEdit(allocator, .{ .from = at, .to = at }, &.{ yaml, tail }, caret);
        },
        .fence, .mermaid, .html => {
            const snippet = template(kind).?;
            const nl = mem.indexOfScalar(u8, snippet, '\n').?;
            // Strip task markers using the same line and selection mapping as list edits.
            const tasks = if (kind == .fence) try linePlan(allocator, text, range, start, end, .fence) else null;
            defer if (tasks) |edit| allocator.free(edit.text);
            const body = if (tasks) |edit| edit.text else text[range.from..range.to];
            const after = if (nextNonblank(text, range.to)) eol else "";
            const offset = before.len + nl + eol.len;
            const empty = blank(body);
            const lo = if (empty) 0 else (if (tasks) |edit| edit.start else start) -| range.from;
            const hi = if (empty) 0 else @min(body.len, (if (tasks) |edit| edit.end else end) -| range.from);
            var edit = try makeEdit(allocator, range, &.{ before, snippet[0..nl], eol, body, eol, snippet[nl + 2 ..], after }, offset + lo);
            edit.end = range.from + offset + hi;
            return edit;
        },
        .formula, .toc => {
            const snippet = if (kind == .formula and eol.len == 2) "$$\r\n\r\n$$" else template(kind).?;
            const caret = if (kind == .formula) 2 + eol.len else snippet.len;
            return try insertBlock(allocator, text, range, eol, "", snippet, caret);
        },
        .note, .tip, .important, .warning, .caution => return try alertPlan(allocator, text, range, kind, eol, before),
        else => unreachable, // Line actions have already been dispatched.
    }
}

/// `rows` counts data rows only. A zero count creates a header-only table.
pub fn tablePlan(allocator: mem.Allocator, text: []const u8, start: usize, end: usize, crlf: bool, columns: usize, rows: usize) !?Edit {
    if (columns < 1 or columns > max_table or rows >= max_table) return error.InvalidTableSize;
    const range = affected(text, start, end) orelse return error.InvalidRange;
    if (!safeLines(text, range)) return null;
    return try makeTable(allocator, text, range, if (crlf) "\r\n" else "\n", columns, rows);
}

fn documentStart(text: []const u8) usize {
    return if (mem.startsWith(u8, text, "\xef\xbb\xbf")) 3 else 0;
}

fn boundary(text: []const u8, at: usize) bool {
    return at <= text.len and (at == text.len or (text[at] & 0xc0 != 0x80 and
        !(at > 0 and text[at] == '\n' and text[at - 1] == '\r')));
}

fn lineStart(text: []const u8, at: usize) usize {
    return if (mem.lastIndexOfScalar(u8, text[0..at], '\n')) |i| i + 1 else documentStart(text);
}

fn lineEnd(text: []const u8, at: usize) usize {
    const lf = at + (mem.indexOfScalar(u8, text[at..], '\n') orelse return text.len);
    return if (lf > at and text[lf - 1] == '\r') lf - 1 else lf;
}

fn eolLen(text: []const u8, at: usize) usize {
    return if (at == text.len) 0 else if (text[at] == '\r') 2 else 1;
}

fn beforeEol(text: []const u8, at: usize) usize {
    return at - if (at >= 2 and mem.eql(u8, text[at - 2 .. at], "\r\n")) @as(usize, 2) else 1;
}

fn affected(text: []const u8, start: usize, end: usize) ?Range {
    if (start > end or !boundary(text, start) or !boundary(text, end)) return null;
    const from = lineStart(text, start);
    const last = lineStart(text, end);
    // An exclusive end on the next line (including EOF) doesn't select it.
    const to = if (start < end and end == last and end > from) beforeEol(text, end) else lineEnd(text, last);
    return .{ .from = from, .to = to };
}

const Lines = struct {
    text: []const u8,
    range: Range,

    fn next(self: *Lines) ?Range {
        const from = self.range.from;
        if (from > self.range.to) return null;
        const to = lineEnd(self.text, from);
        self.range.from = to + @max(1, eolLen(self.text, to));
        return .{ .from = from, .to = to };
    }
};

fn blank(text: []const u8) bool {
    return mem.trim(u8, text, " \t\r\n").len == 0;
}

fn previousNonblank(text: []const u8, from: usize) bool {
    if (from == documentStart(text)) return false;
    const to = beforeEol(text, from);
    return !blank(text[lineStart(text, to)..to]);
}

fn nextNonblank(text: []const u8, to: usize) bool {
    const from = to + eolLen(text, to);
    return !blank(text[from..lineEnd(text, from)]);
}

fn safeLines(text: []const u8, wanted: Range) bool {
    // ponytail: conservative across list/quote boundaries; shared block tokens
    // could also distinguish the implicit end of each nested container.
    var open: []const u8 = "";
    var depth: usize = 0;
    var in_list = false;
    var lines = Lines{ .text = text, .range = .{ .from = documentStart(text), .to = wanted.to } };
    while (lines.next()) |r| {
        var s = text[r.from..r.to];
        var quotes: usize = 0;
        var list = false;
        while (true) {
            const p = parsePrefix(s);
            if (p.role == .quote and (open.len == 0 or quotes < depth)) {
                quotes += 1;
                s = s[p.indent + 1 ..];
            } else if (open.len == 0 and p.role == .list) {
                list = true;
                s = s[p.body..];
            } else break;
        }
        const raw = s;
        s = mem.trimStart(u8, raw, " \t");
        if (open.len != 0) {
            if (r.from >= wanted.from) return false;
            const n = markerLen(s, open[0]);
            const indent = raw[0 .. raw.len - s.len];
            const fits = indent.len <= 3 + @as(usize, @intFromBool(quotes > 0)) and mem.indexOfScalar(u8, indent, '\t') == null;
            if (quotes == depth and (in_list or fits) and n >= open.len and blank(s[n..])) open = "";
        } else if (s.len >= 3 and (s[0] == '`' or s[0] == '~')) {
            const n = markerLen(s, s[0]);
            if (n < 3 or (s[0] == '`' and mem.indexOfScalar(u8, s[n..], '`') != null)) continue;
            if (r.from >= wanted.from) return false;
            open = s[0..n];
            depth = quotes;
            in_list = list;
        }
    }
    return true;
}

fn markerLen(text: []const u8, marker: u8) usize {
    return text.len - mem.trimStart(u8, text, &.{marker}).len;
}

const Role = enum { plain, heading, list, task, quote };
const Prefix = struct { indent: usize, body: usize, role: Role, level: usize = 0, check: ?usize = null };

fn contentStart(line: []const u8, at: usize) usize {
    return line.len - mem.trimStart(u8, line[at..], " \t").len;
}

fn parsePrefix(line: []const u8) Prefix {
    const indent = contentStart(line, 0);
    const s = line[indent..];
    const plain: Prefix = .{ .indent = indent, .body = indent, .role = .plain };
    if (s.len == 0) return plain;
    const level = markerLen(s, '#');
    if (level > 0 and level < headings.len and (level == s.len or contentStart(s, level) > level))
        return .{ .indent = indent, .body = contentStart(line, indent + level), .role = .heading, .level = level };
    if (s[0] == '>') return .{ .indent = indent, .body = contentStart(line, indent + 1), .role = .quote };
    var mark: usize = 1;
    if (mem.indexOfScalar(u8, "-+*", s[0]) == null) {
        var digits: usize = 0;
        while (digits < s.len and std.ascii.isDigit(s[digits])) digits += 1;
        if (digits == 0 or digits > 9 or digits == s.len or (s[digits] != '.' and s[digits] != ')')) return plain;
        mark = digits + 1;
    }
    const body = contentStart(s, mark);
    if (body == mark and mark != s.len) return plain;
    // A spaced thematic break is not a list item.
    if (mark == 1 and s[0] != '+' and mem.countScalar(u8, s, s[0]) >= 3 and
        mem.trim(u8, s, &.{ s[0], ' ', '\t' }).len == 0) return plain;
    const rest = s[body..];
    if (rest.len >= 3 and rest[0] == '[' and mem.indexOfScalar(u8, " xX", rest[1]) != null and
        rest[2] == ']' and (rest.len == 3 or contentStart(rest, 3) > 3))
        return .{ .indent = indent, .body = indent + body + contentStart(rest, 3), .role = .task, .check = indent + body + 1 };
    return .{ .indent = indent, .body = indent + body, .role = .list };
}

fn isLineAction(kind: Kind) bool {
    return @backingInt(kind) <= @backingInt(Kind.outdent);
}

const Change = struct { from: usize, to: usize, bytes: []const u8 };

fn lineChange(line: []const u8, kind: Kind, selected: bool) ?Change {
    const p = parsePrefix(line);
    if (selected and blank(line)) return null;
    if (kind == .outdent and p.indent > 0)
        return .{ .from = 0, .to = if (mem.startsWith(u8, line, "  ")) 2 else 1, .bytes = "" };
    const mark = switch (kind) {
        .outdent => return null,
        .indent => return .{ .from = 0, .to = 0, .bytes = "  " },
        .toggle_task => {
            const at = p.check orelse return null;
            return .{ .from = at, .to = at + 1, .bytes = if (line[at] == ' ') "x" else " " };
        },
        .paragraph => "",
        .fence => if (p.role == .task) "" else return null,
        .promote => if (p.level > 1) headings[p.level - 1] else return null,
        .demote => if (p.level > 0 and p.level < 6) headings[p.level + 1] else return null,
        .task => if (p.role == .task) return null else template(kind).?,
        .ordered, .bullet => blk: {
            const same = p.role == .list and (kind == .ordered) == std.ascii.isDigit(line[p.indent]);
            if (same) return null;
            break :blk template(kind).?;
        },
        .quote => if (p.role == .quote) return null else template(kind).?,
        else => if (p.level == @backingInt(kind) + 1) return null else template(kind).?,
    };
    if (mem.eql(u8, line[p.indent..p.body], mark)) return null;
    return .{ .from = p.indent, .to = p.body, .bytes = mark };
}

fn lineSize(text: []const u8, range: Range, selected: bool, kind: Kind) ?usize {
    var size: ?usize = null;
    var lines = Lines{ .text = text, .range = range };
    while (lines.next()) |r| {
        const c = lineChange(text[r.from..r.to], kind, selected) orelse continue;
        size = (size orelse range.to - range.from) - (c.to - c.from) + c.bytes.len;
    }
    return size;
}

fn linePlan(a: mem.Allocator, text: []const u8, range: Range, start: usize, end: usize, kind: Kind) !?Edit {
    const size = lineSize(text, range, start != end, kind) orelse return null;
    var out = Buffer{ .bytes = try a.alloc(u8, size) };
    var lines = Lines{ .text = text, .range = range };
    var copied = range.from;
    var result = Edit{ .from = range.from, .to = range.to, .text = out.bytes, .start = start, .end = end };
    while (lines.next()) |r| {
        const c = lineChange(text[r.from..r.to], kind, start != end) orelse continue;
        const from = r.from + c.from;
        const to = r.from + c.to;
        out.add(text[copied..from]);
        const mapped = range.from + out.len;
        if (start >= from) result.start = mapped + remap(start, from, to, c.bytes.len);
        // A selection ending at an insertion stays to its left.
        if (end > from or (end == from and start == end))
            result.end = mapped + remap(end, from, to, c.bytes.len);
        out.add(c.bytes);
        copied = to;
    }
    out.add(text[copied..range.to]);
    result.end = @max(result.start, result.end);
    return result;
}

fn remap(at: usize, from: usize, to: usize, size: usize) usize {
    return if (at >= to) size + (at - to) else @min(at - from, size);
}

const Buffer = struct {
    bytes: []u8,
    len: usize = 0,

    fn add(self: *Buffer, part: []const u8) void {
        @memcpy(self.bytes[self.len..][0..part.len], part);
        self.len += part.len;
    }
};

fn makeEdit(a: mem.Allocator, r: Range, parts: []const []const u8, caret: usize) !Edit {
    const at = r.from + caret;
    return .{ .from = r.from, .to = r.to, .text = try mem.concat(a, u8, parts), .start = at, .end = at };
}

/// Append after nonblank source, or replace the affected blank lines.
fn insertBlock(a: mem.Allocator, text: []const u8, r: Range, eol: []const u8, ref: []const u8, block: []const u8, caret: usize) !Edit {
    const append = !blank(text[r.from..r.to]);
    const from = if (append) r.to else r.from;
    const gap = if (append or previousNonblank(text, from)) eol else "";
    const extra = if (append) eol else "";
    const after = if (nextNonblank(text, r.to)) eol else "";
    return makeEdit(a, .{ .from = from, .to = r.to }, &.{ ref, gap, extra, block, after }, ref.len + gap.len + extra.len + caret);
}

fn makeTable(a: mem.Allocator, text: []const u8, r: Range, eol: []const u8, cols: usize, rows: usize) !Edit {
    var storage: [(max_table + 2) * (max_table * "  |".len + "|\r\n".len)]u8 = undefined;
    var out = Buffer{ .bytes = &storage };
    out.add("|");
    for (0..cols) |_| out.add("  |");
    out.add(eol);
    out.add("|");
    for (0..cols) |_| out.add(" --- |");
    const caret = if (rows == 0) 2 else out.len + eol.len + 2;
    for (0..rows) |_| {
        out.add(eol);
        out.add("|");
        for (0..cols) |_| out.add("  |");
    }
    return insertBlock(a, text, r, eol, "", storage[0..out.len], caret);
}

fn footnotePlan(a: mem.Allocator, text: []const u8, r: Range, eol: []const u8) !Edit {
    // Start at the insertion offset to avoid a long probe for sequential IDs.
    var storage: [48]u8 = undefined;
    var id: u128 = @max(1, r.to);
    while (true) : (id += 1) {
        const block = std.fmt.bufPrint(&storage, "[^{d}]: ", .{id}) catch unreachable;
        const label = block[0 .. block.len - 2];
        if (mem.indexOf(u8, text, label) == null)
            return insertBlock(a, text, r, eol, if (blank(text[r.from..r.to])) "" else label, block, block.len);
    }
}

fn alertMarker(text: []const u8, from: usize) ?Range {
    const line = text[from..lineEnd(text, from)];
    const p = parsePrefix(line);
    if (p.role != .quote) return null;
    const mark = mem.trimEnd(u8, line[p.body..], " \t");
    for ([_]Kind{ .note, .tip, .important, .warning, .caution }) |kind|
        if (mem.eql(u8, mark, alertHead(kind)[2..]))
            return .{ .from = from + p.body, .to = from + p.body + mark.len };
    return null;
}

fn alertHead(kind: Kind) []const u8 {
    const source = template(kind).?;
    return source[0 .. source.len - "\n> ".len];
}

fn blockEnabled(text: []const u8, r: Range, kind: Kind) bool {
    switch (kind) {
        .front_matter => {
            var lines = mem.splitScalar(u8, text[documentStart(text)..], '\n');
            if (!mem.eql(u8, mem.trimEnd(u8, lines.next().?, " \t\r"), "---")) return true;
            while (lines.next()) |line| {
                const s = mem.trimEnd(u8, line, " \t\r");
                if (mem.eql(u8, s, "---") or mem.eql(u8, s, "...")) return false;
            }
        },
        .rule => return !mem.eql(u8, text[r.from..r.to], "---") or previousNonblank(text, r.from),
        .note, .tip, .important, .warning, .caution => if (alertMarker(text, r.from)) |mark|
            return !mem.eql(u8, text[mark.from..mark.to], alertHead(kind)[2..]),
        else => {},
    }
    return true;
}

fn alertPlan(a: mem.Allocator, text: []const u8, r: Range, kind: Kind, eol: []const u8, before: []const u8) !Edit {
    const head = alertHead(kind);
    if (alertMarker(text, r.from)) |mark| return makeEdit(a, mark, &.{head[2..]}, head.len - 2);
    const after = if (nextNonblank(text, r.to)) eol else "";
    var lines = Lines{ .text = text, .range = r };
    var size = before.len + head.len + eol.len + r.to - r.from + after.len;
    while (lines.next()) |line| {
        if (parsePrefix(text[line.from..line.to]).role != .quote) size += 2;
    }
    var out = Buffer{ .bytes = try a.alloc(u8, size) };
    out.add(before);
    out.add(head);
    out.add(eol);
    const first = parsePrefix(text[r.from..lineEnd(text, r.from)]);
    const at = r.from + out.len + if (first.role == .quote) first.body else 2;
    lines.range = r;
    while (lines.next()) |line| {
        if (parsePrefix(text[line.from..line.to]).role != .quote) out.add("> ");
        out.add(text[line.from..@min(r.to, line.to + eolLen(text, line.to))]);
    }
    out.add(after);
    return .{ .from = r.from, .to = r.to, .text = out.bytes, .start = at, .end = at };
}
