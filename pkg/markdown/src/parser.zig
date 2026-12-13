//! Line-driven block parser. No pointers into the mutable source or block array are retained.
const std = @import("std");
const md = @import("root.zig");
const container = @import("container.zig");
const Line = container.Line;
const Prefix = container.Prefix;
const space = container.space;

const Fence = struct {
    marker: u8,
    count: usize,
    language: ?md.Range,
};

const Open = union(enum) {
    none,
    prose,
    fence: Fence,
    math: []const u8,
    note,
    separator,
    table,
};

const List = struct { indent: u8, depth: u8 };

/// Resumable state at a physical line boundary. Each nested marker needs at least
/// two columns; deeper nesting than the visual range saturates, never recurses.
pub const State = struct {
    lists: [128]List = undefined,
    len: usize = 0,
    open: Open = .none,

    fn active(self: *const State) List {
        if (self.len == 0) return .{ .indent = 0, .depth = 0 };
        return self.lists[self.len - 1];
    }

    fn unwind(self: *State, p: Prefix) void {
        while (self.len > 0) {
            const top = self.active();
            if (top.indent <= p.indent and top.depth <= p.depth) break;
            self.len -= 1;
        }
    }

    fn extend(self: *State, bytes: []const u8, line: Line, last: *md.Block) bool {
        switch (self.open) {
            .fence => |fence| {
                const p = Prefix.match(bytes, line, last.*);
                // Missing container prefixes terminate the fence before the new block.
                const body = self.active().indent;
                if (p.depth != last.quote_depth) return false;
                if (p.pos < line.end and p.indent < body) return false;
                if (closingFence(bytes, p, line.end, body, fence)) {
                    self.open = .none;
                } else {
                    if (last.text.start == last.text.end) last.text.start = p.pos;
                    last.text.end = line.next;
                }
                return true;
            },
            .math => |close| {
                const p = Prefix.match(bytes, line, last.*);
                const raw = std.mem.trim(u8, bytes[p.pos..line.end], " \t");
                if (p.depth != last.quote_depth or raw.len == 0 or p.indent < self.active().indent)
                    return false;
                last.text.end = line.end;
                if (std.mem.eql(u8, raw, close)) self.open = .none;
                return true;
            },
            .note => {
                const p = (Prefix{ .pos = line.start }).scan(bytes, line.end);
                if (p.pos == line.end and p.depth == 0) return true;
                if (p.indent < 4) return false;
                last.text.end = line.end;
                return true;
            },
            .separator => {
                last.text.end = line.end;
                self.open = .table;
                return true;
            },
            .table => {
                const p = Prefix.match(bytes, line, last.*);
                if (p.depth != last.quote_depth or p.indent < self.active().indent or
                    !md.tables.hasPipe(bytes[p.pos..line.end])) return false;
                last.text.end = line.end;
                return true;
            },
            .none, .prose => return false,
        }
    }

    /// Only uninterrupted prose can lazily omit its container prefix. An explicit
    /// dedent to a parent list aligns with that parent instead.
    fn prosePrefix(self: *const State, p: *Prefix, prev: *const md.Block) void {
        if (p.depth == 0) p.depth = prev.quote_depth;
        if (p.depth != prev.quote_depth) return;
        if (p.indent == 0) {
            p.indent = if (prev.kind == .list_item) self.active().indent else prev.indent;
        } else if (self.len > 0 and p.indent < self.lists[0].indent) {
            // Partial padding that doesn't reach even the outermost item is lazy.
            p.indent = self.active().indent;
        }
    }

    /// Process a single line, extending at most the last existing block. The only
    /// lookahead is the immediately following delimiter row of a potential table.
    pub fn feed(self: *State, doc: *md.Document, line: Line) md.Error!void {
        const bytes = doc.source();
        const blocks = doc.parsed.items;
        const last = if (blocks.len == 0) null else &blocks[blocks.len - 1];
        if (last) |block| {
            if (self.extend(bytes, line, block)) return;
        }
        var prev = if (self.open == .prose) last else null;
        self.open = .none;
        var p = (Prefix{ .pos = line.start }).scan(bytes, line.end);
        if (p.pos == line.end) {
            // A blank ends lazy continuation, but does not end the list itself.
            if (p.depth > 0) {
                while (self.len > 0 and self.active().depth > p.depth) self.len -= 1;
            }
            return;
        }
        if (prev) |prose| {
            if (prose.kind != .list_item and prose.quote_depth == p.depth and
                p.indent >= self.active().indent)
            {
                if (setextLevel(bytes[p.pos..line.end])) |level| {
                    prose.kind = .heading;
                    prose.level = level;
                    return;
                }
            }
        }

        // A marker can introduce another block on its own line. Preserve its glyph
        // as an empty list item, then continue scanning the same physical line.
        var pending: ?md.Block = null;
        var nested: usize = 0;
        while (true) {
            const raw = bytes[p.pos..line.end];
            const fence = parseFence(bytes, p.pos, line.end);
            const math = displayMath(raw);
            const title = heading(bytes, p.pos, line.end);
            const rule = thematicBreak(raw);
            const item = if (!rule and nested < self.lists.len)
                container.listItem(bytes, p, line.end)
            else
                null;
            if (pending) |*marker| {
                const child = p.depth != marker.quote_depth or fence != null or math != null or
                    title != null or rule or item != null;
                // Anchor an empty marker before its child (including thematic breaks)
                // so source-position keys stay distinct.
                if (child) {
                    marker.text.start -= 1;
                    marker.text.end = marker.text.start;
                }
                // Appending the marker may relocate the block storage. No prose can
                // continue across a marker, even if the body is another container.
                prev = null;
                try doc.parsed.append(doc.allocator, marker.*);
                if (!child) {
                    self.open = .prose;
                    return;
                }
            }
            var block: md.Block = .{
                .kind = .paragraph,
                .indent = p.indent,
                .quote_depth = p.depth,
                .text = .{ .start = p.pos, .end = line.end },
            };
            if (definition(bytes, p, line.end)) |label| {
                block.kind = .footnote;
                block.note_label = label;
                self.open = .note;
            } else if (math) |close| {
                block.kind = .math;
                if (close.len != 0) self.open = .{ .math = close };
            } else if (fence) |opening| {
                block.kind = .code;
                block.language = opening.language;
                block.text = .{ .start = line.next, .end = line.next };
                self.open = .{ .fence = opening };
            } else if (title) |h| {
                block.kind = .heading;
                block.level = h.level;
                block.text = h.text;
            } else if (rule) {
                block.kind = .thematic_break;
            } else if (item) |entry| {
                self.unwind(p);
                if (self.len < self.lists.len) {
                    self.lists[self.len] = .{ .indent = entry.body.indent, .depth = p.depth };
                    self.len += 1;
                }
                p = entry.body.scan(bytes, line.end);
                if (p.pos == line.end) {
                    var empty = entry.block;
                    empty.text.end = empty.text.start;
                    try doc.parsed.append(doc.allocator, empty);
                    return;
                }
                pending = entry.block;
                nested += 1;
                continue;
            } else if (tableAt(bytes, line, p)) {
                block.kind = .table;
                self.open = .separator;
            } else {
                if (prev) |prose| self.prosePrefix(&p, prose);
                self.unwind(p);
                block.indent = p.indent;
                block.quote_depth = p.depth;
                if (p.depth > self.active().depth) block.kind = .quote;
                self.open = .prose;
                if (prev) |prose| {
                    if (prose.kind == block.kind and prose.indent == p.indent and
                        prose.quote_depth == p.depth)
                    {
                        prose.text.end = line.end;
                        return;
                    }
                }
            }
            if (self.open != .prose) self.unwind(p);
            try doc.parsed.append(doc.allocator, block);
            return;
        }
    }
};

fn definition(bytes: []const u8, p: Prefix, end: usize) ?md.Range {
    if (p.depth != 0 or p.indent > 3) return null;
    const ref = @import("inline.zig").note(bytes[0..end], p.pos) orelse return null;
    if (ref.source.end == end or bytes[ref.source.end] != ':') return null;
    return ref.text;
}

// Non-empty return value is the closing line expected by a multi-line display.
fn displayMath(raw: []const u8) ?[]const u8 {
    if (raw.len < 2) return null;
    const close: []const u8 = if (std.mem.startsWith(u8, raw, "$$"))
        "$$"
    else if (std.mem.startsWith(u8, raw, "\\["))
        "\\]"
    else
        return null;
    const trimmed = std.mem.trimEnd(u8, raw, " \t");
    if (trimmed.len == 2) return close;
    const matched = @import("inline.zig").formula(trimmed, 0) orelse return null;
    return if (matched.source.end == trimmed.len) "" else null;
}

fn heading(bytes: []const u8, start: usize, limit: usize) ?struct { text: md.Range, level: u8 } {
    var pos = start;
    while (pos < limit and bytes[pos] == '#') pos += 1;
    const count = pos - start;
    if (count == 0 or count > 6) return null;
    if (pos < limit and !space(bytes[pos])) return null;
    while (pos < limit and space(bytes[pos])) pos += 1;
    var end = limit;
    while (end > pos and space(bytes[end - 1])) end -= 1;
    var tail = end;
    while (tail > pos and bytes[tail - 1] == '#') tail -= 1;
    if (tail == pos or (tail < end and space(bytes[tail - 1]))) {
        end = tail;
        while (end > pos and space(bytes[end - 1])) end -= 1;
    }
    return .{ .text = .{ .start = pos, .end = end }, .level = @intCast(count) };
}

fn setextLevel(raw: []const u8) ?u8 {
    if (raw[0] != '-' and raw[0] != '=') return null;
    const line = std.mem.trimEnd(u8, raw, " \t");
    for (line) |ch| if (ch != line[0]) return null;
    return if (line[0] == '=') 1 else 2;
}

fn thematicBreak(line: []const u8) bool {
    if (line.len < 3 or (line[0] != '-' and line[0] != '_' and line[0] != '*')) return false;
    var count: usize = 0;
    for (line) |ch| {
        if (space(ch)) continue;
        if (ch != line[0]) return false;
        count += 1;
    }
    return count >= 3;
}

fn parseFence(bytes: []const u8, start: usize, end: usize) ?Fence {
    const marker = bytes[start];
    if (marker != '`' and marker != '~') return null;
    var pos = start;
    while (pos < end and bytes[pos] == marker) pos += 1;
    const count = pos - start;
    if (count < 3) return null;
    while (pos < end and space(bytes[pos])) pos += 1;
    const lang = pos;
    while (pos < end and !space(bytes[pos]) and bytes[pos] != '{') pos += 1;
    return .{
        .marker = marker,
        .count = count,
        .language = if (pos > lang) .{ .start = lang, .end = pos } else null,
    };
}

fn closingFence(bytes: []const u8, p: Prefix, end: usize, body: u8, fence: Fence) bool {
    var pos = p.pos;
    var indent = p.indent;
    while (pos < end and bytes[pos] == ' ') : (pos += 1) indent +|= 1;
    if (indent > @max(p.indent, body +| 3)) return false;
    const start = pos;
    while (pos < end and bytes[pos] == fence.marker) pos += 1;
    if (pos - start < fence.count) return false;
    while (pos < end and space(bytes[pos])) pos += 1;
    return pos == end;
}

fn tableAt(bytes: []const u8, line: Line, p: Prefix) bool {
    const header = bytes[p.pos..line.end];
    if (line.next >= bytes.len or std.mem.indexOfScalar(u8, header, '|') == null) return false;
    const row = Line.at(bytes, line.next);
    const other = (Prefix{ .pos = row.start }).scan(bytes, row.end);
    return other.depth == p.depth and md.tables.columns(header, bytes[other.pos..row.end]) != null;
}
