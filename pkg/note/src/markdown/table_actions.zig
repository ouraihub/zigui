//! Source edits for the reading pane's rectangular subset of GFM tables.
const std = @import("std");
const mem = std.mem;
const paragraphs = @import("paragraph_actions.zig");
const grammar = @import("markdown_table.zig");

pub const Kind = enum {
    row_above,
    row_below,
    column_before,
    column_after,
    row_up,
    row_down,
    column_left,
    column_right,
    transpose,
    align_left,
    align_center,
    align_right,
    delete_row,
    delete_column,
    copy,
    delete_table,
};

const max_rows = 256;
const max_columns = 64;
const max_bytes = 1 << 20;

fn repeated(comptime value: []const u8, comptime count: usize) [value.len * count]u8 {
    var out: [value.len * count]u8 = undefined;
    inline for (0..count) |i| @memcpy(out[i * value.len ..][0..value.len], value);
    return out;
}

const Line = struct {
    text: []const u8,
    eol: []const u8,

    fn read(doc: []const u8, from: usize) Line {
        const tail = doc[from..];
        const lf = mem.indexOfScalar(u8, tail, '\n') orelse return .{ .text = tail, .eol = "" };
        const end = lf - @intFromBool(lf > 0 and tail[lf - 1] == '\r');
        return .{ .text = tail[0..end], .eol = tail[end .. lf + 1] };
    }

    fn len(line: Line) usize {
        return line.text.len + line.eol.len;
    }
};

/// Borrowed view. `rows` counts the header, not the divider. A divider caret
/// selects a column but no data row. `to` excludes the last line ending.
pub const Table = struct {
    doc: []const u8,
    from: usize,
    to: usize,
    rows: usize,
    columns: usize,
    active_row: ?usize,
    active_column: usize,
    caret: usize,
    delta: usize,
    rule: []const u8,

    pub fn enabled(t: Table, kind: Kind) bool {
        const r = t.active_row orelse t.rows;
        if (actionAlignment(kind)) |a| return grammar.alignment(cellAt(t.rule, t.active_column)).? != a;
        return switch (kind) {
            .copy, .delete_table => true,
            .row_above, .row_below => r < t.rows and t.rows < max_rows,
            .row_up => r < t.rows and r > 0,
            .row_down => r + 1 < t.rows,
            .column_before, .column_after => t.columns < max_columns,
            .column_left => t.active_column > 0,
            .column_right => t.active_column + 1 < t.columns,
            .transpose => t.rows <= max_columns and (t.rows > 1 or t.columns > 1),
            .delete_row => r < t.rows and t.rows > 1,
            .delete_column => t.columns > 1,
            .align_left, .align_center, .align_right => unreachable,
        };
    }

    /// One owned edit, or null for a disabled/unchanged action. Inserting
    /// above the header makes a blank header; swapping/deleting the header
    /// promotes a body row. The final row and column cannot be deleted.
    /// Column edits and transpose normalize cell padding. Transpose resets
    /// alignment: the old columns are no longer columns. Deleting the table
    /// leaves its final EOL intact, just as the borrowed range does.
    pub fn plan(t: Table, a: mem.Allocator, kind: Kind) !?paragraphs.Edit {
        if (!t.enabled(kind) or kind == .copy) return null;
        if (kind == .delete_table) return .{
            .from = t.from,
            .to = t.to,
            .text = try a.alloc(u8, 0),
            .start = t.from,
            .end = t.from,
        };
        if (actionAlignment(kind)) |how| {
            const cell = cellAt(t.rule, t.active_column);
            const from = offset(t.doc, cell);
            const to = from + cell.len;
            const mark = marker(how);
            const caret = if (t.caret <= from) t.caret else if (t.caret >= to)
                from + mark.len + (t.caret - to)
            else
                from + @min(t.caret - from, mark.len);
            return .{ .from = from, .to = to, .text = try a.dupe(u8, mark), .start = caret, .end = caret };
        }

        const change = Change.init(t, kind);
        const before = change.gapBefore(t);
        const eol = Line.read(t.doc, t.to).eol;
        const after = if (change.cols.count != t.columns and eol.len > 0 and
            grammar.columns(Line.read(t.doc, t.to + eol.len).text) == change.cols.count) eol else "";
        var measure = Output{ .original = t.doc[t.from..t.to] };
        measure.add(before);
        change.write(&measure);
        measure.add(after);
        if (measure.len > max_bytes or (measure.same and measure.len == measure.original.len)) return null;
        const text = try a.alloc(u8, measure.len);
        var out = Output{ .original = measure.original, .dest = text };
        out.add(before);
        change.write(&out);
        out.add(after);
        const caret = t.from + out.caret;
        return .{ .from = t.from, .to = t.to, .text = text, .start = caret, .end = caret };
    }
};

fn documentStart(doc: []const u8) usize {
    return if (mem.startsWith(u8, doc, "\xef\xbb\xbf")) 3 else 0;
}

fn startOfLine(doc: []const u8, at: usize, start: usize, floor: usize) ?usize {
    if (mem.lastIndexOfScalar(u8, doc[floor..at], '\n')) |lf| return floor + lf + 1;
    if (floor == start or doc[floor - 1] == '\n') return floor;
    return null;
}

pub fn locate(doc: []const u8, caret: usize) ?Table {
    if (caret > doc.len or (caret < doc.len and (doc[caret] & 0xc0 == 0x80 or
        (caret > 0 and doc[caret] == '\n' and doc[caret - 1] == '\r')))) return null;
    const start = documentStart(doc);
    if (caret < start) return null;
    const floor = @max(start, caret -| max_bytes);
    const window = doc[0 .. caret + @min(doc.len - caret, max_bytes + 2)];
    const current = startOfLine(doc, caret, start, floor) orelse return null;
    const active = Line.read(window, current);
    if (active.eol.len == 0 and window.len != doc.len) return null;
    if (active.text.len > max_bytes or grammar.columns(active.text) == 0) return null;

    // ponytail: bound local discovery to a contiguous pipe block. Fence
    // protection still scans the prefix using the editor's shared policy.
    var from = current;
    var scanned: usize = 0;
    while (from > start) {
        if (from <= floor) return null;
        const prev = startOfLine(doc, from - 1, start, floor) orelse return null;
        if (grammar.columns(Line.read(window, prev).text) == 0) break;
        scanned += 1;
        if (scanned > max_rows) return null;
        from = prev;
    }
    while (from <= current) {
        const header = Line.read(window, from);
        const count = grammar.columns(header.text);
        const rule_from = from + header.len();
        const rule = Line.read(window, rule_from);
        if (rule.eol.len == 0 and window.len != doc.len) return null;
        if (!grammar.isDivider(rule.text, count)) {
            from = rule_from;
            continue;
        }
        var to = rule_from + rule.text.len;
        var next = rule_from + rule.len();
        var rows: usize = 1;
        var active_row: ?usize = if (current == from) 0 else null;
        while (next < doc.len) {
            const row = Line.read(window, next);
            if (row.eol.len == 0 and window.len != doc.len) return null;
            if (grammar.columns(row.text) != count) break;
            if (current == next) active_row = rows;
            rows += 1;
            to = next + row.text.len;
            next += row.len();
            // Never return a truncated prefix of an oversized table.
            if (rows > max_rows or to - from > max_bytes) return null;
        }
        if (caret <= to) {
            if (count > max_columns or to - from > max_bytes or !paragraphs.canEditLines(doc, from, to)) return null;
            var cells = grammar.cells(active.text);
            var col: usize = 0;
            while (cells.next()) |part| : (col += 1) {
                if (caret <= offset(doc, part) + part.len or col + 1 == count) {
                    const value = mem.trim(u8, part, grammar.padding);
                    return .{
                        .doc = doc,
                        .from = from,
                        .to = to,
                        .rows = rows,
                        .columns = count,
                        .active_row = active_row,
                        .active_column = col,
                        .caret = caret,
                        .delta = @min(caret -| offset(doc, value), value.len),
                        .rule = rule.text,
                    };
                }
            }
            unreachable;
        }
        from = next;
    }
    return null;
}

fn offset(haystack: []const u8, part: []const u8) usize {
    return @intFromPtr(part.ptr) - @intFromPtr(haystack.ptr);
}

fn cellAt(line: []const u8, column: usize) []const u8 {
    var cells = grammar.cells(line);
    for (0..column) |_| _ = cells.next();
    return mem.trim(u8, cells.next().?, grammar.padding);
}

fn marker(how: grammar.Align) []const u8 {
    return switch (how) {
        .default => "---",
        .left => ":---",
        .center => ":---:",
        .right => "---:",
    };
}

fn actionAlignment(kind: Kind) ?grammar.Align {
    return switch (kind) {
        .align_left => .left,
        .align_center => .center,
        .align_right => .right,
        else => null,
    };
}

const Axis = struct {
    count: usize,
    target: usize,
    operation: enum { same, insert, remove, swap } = .same,
    original: usize = 0,

    fn inputCount(axis: Axis) usize {
        return axis.count + @as(usize, @intFromBool(axis.operation == .remove)) - @as(usize, @intFromBool(axis.operation == .insert));
    }

    fn map(axis: Axis, i: usize) ?usize {
        return switch (axis.operation) {
            .same => i,
            .insert => if (i == axis.target) null else i - @intFromBool(i > axis.target),
            .remove => i + @intFromBool(i >= axis.original),
            .swap => if (i == axis.target) axis.original else if (i == axis.original) axis.target else i,
        };
    }
};

const Change = struct {
    // Physical line order (header, divider, body). Used both to find the
    // mapped rows and to preserve existing mixed EOLs in their slots.
    lines: [max_rows + 1]Line = undefined,
    rows: Axis,
    cols: Axis,
    rows_before: usize,
    transpose: bool,
    on_rule: bool,
    delta: usize,

    fn init(t: Table, kind: Kind) Change {
        const r = t.active_row orelse 0;
        const c = t.active_column;
        var change = Change{
            .rows = switch (kind) {
                .row_above, .row_below => .{ .count = t.rows + 1, .target = r + @intFromBool(kind == .row_below), .operation = .insert },
                .row_up, .row_down => .{ .count = t.rows, .target = if (kind == .row_up) r - 1 else r + 1, .original = r, .operation = .swap },
                .delete_row => .{ .count = t.rows - 1, .target = @min(r, t.rows - 2), .original = r, .operation = .remove },
                .transpose => .{ .count = t.columns, .target = c },
                else => .{ .count = t.rows, .target = r },
            },
            .cols = switch (kind) {
                .column_before, .column_after => .{ .count = t.columns + 1, .target = c + @intFromBool(kind == .column_after), .operation = .insert },
                .column_left, .column_right => .{ .count = t.columns, .target = if (kind == .column_left) c - 1 else c + 1, .original = c, .operation = .swap },
                .delete_column => .{ .count = t.columns - 1, .target = @min(c, t.columns - 2), .original = c, .operation = .remove },
                .transpose => .{ .count = t.rows, .target = r },
                else => .{ .count = t.columns, .target = c },
            },
            .rows_before = t.rows,
            .transpose = kind == .transpose,
            .on_rule = kind != .transpose and t.active_row == null,
            .delta = t.delta,
        };
        var at = t.from;
        for (change.lines[0 .. t.rows + 1]) |*line| {
            line.* = Line.read(t.doc, at);
            at += line.len();
        }
        return change;
    }

    // Retain the boundary when a neighboring pipe line could be parsed as
    // the header (or when a width change could join a neighboring table).
    fn gapBefore(change: *const Change, t: Table) []const u8 {
        const start = documentStart(t.doc);
        if (t.from == start) return "";
        if (change.cols.count == t.columns) {
            if (change.transpose) {
                for (0..change.rows_before) |r| if (grammar.alignment(cellAt(change.lines[rowLine(r)].text, 0)) == null) return "";
            } else {
                const row = change.rows.map(0) orelse return "";
                if (row == 0 or !grammar.isDivider(change.lines[rowLine(row)].text, t.columns)) return "";
            }
        }
        const prev = startOfLine(t.doc, t.from - 1, start, start).?;
        const line = Line.read(t.doc, prev);
        return if (grammar.columns(line.text) == change.cols.count) line.eol else "";
    }

    fn write(change: *const Change, out: *Output) void {
        var matrix: [max_columns]mem.SplitIterator(u8, .scalar) = undefined;
        if (change.transpose) for (matrix[0..change.rows_before], 0..) |*cells, r| {
            cells.* = grammar.cells(change.lines[rowLine(r)].text);
        };
        for (0..change.rows.count + 1) |i| {
            if (i > 0) {
                const slot = i - 1;
                // Preserve internal EOLs of surviving rows on insertion or
                // deletion; new lines borrow the header EOL. Moves keep slots.
                const old_slot: ?usize = if (slot == 1 or change.rows.operation == .swap or change.transpose)
                    slot
                else if (change.rows.map(if (slot == 0) 0 else slot - 1)) |r|
                    rowLine(r)
                else
                    null;
                const old = if (old_slot) |n| if (n <= change.rows_before) change.lines[n].eol else "" else "";
                out.add(if (old.len > 0) old else change.lines[0].eol);
            }
            const r = if (i <= 1) 0 else i - 1;
            const selected = if (i == 1) change.on_rule else !change.on_rule and change.rows.target == r;
            // Transpose generates a new divider for the new column count.
            const source = if (change.transpose) null else if (i == 1)
                change.lines[1].text
            else if (change.rows.map(r)) |j|
                change.lines[rowLine(j)].text
            else
                null;
            if (change.cols.operation == .same and source != null) {
                if (selected) {
                    const value = cellAt(source.?, change.cols.target);
                    out.setCaret(offset(source.?, value), value, change.delta);
                }
                out.add(source.?);
                continue;
            }
            var values: [max_columns][]const u8 = undefined;
            if (source) |line| {
                var cells = grammar.cells(line);
                for (values[0..change.cols.inputCount()]) |*value| value.* = mem.trim(u8, cells.next().?, grammar.padding);
            }
            out.add("|");
            for (0..change.cols.count) |c| {
                const empty = if (i == 1) marker(.default) else "";
                const value = if (change.transpose and i != 1)
                    mem.trim(u8, matrix[c].next().?, grammar.padding)
                else if (source != null)
                    (if (change.cols.map(c)) |old| values[old] else empty)
                else
                    empty;
                out.add(" ");
                if (selected and c == change.cols.target) out.setCaret(0, value, change.delta);
                out.add(value);
                out.add(" |");
            }
        }
    }
};

fn rowLine(row: usize) usize {
    return row + @as(usize, @intFromBool(row > 0));
}

const Output = struct {
    original: []const u8,
    dest: ?[]u8 = null,
    same: bool = true,
    len: usize = 0,
    caret: usize = 0,

    fn add(out: *Output, bytes: []const u8) void {
        const end = out.len + bytes.len;
        if (out.dest) |dest| {
            @memcpy(dest[out.len..end], bytes);
        } else if (out.same) {
            out.same = end <= out.original.len and mem.eql(u8, bytes, out.original[out.len..end]);
        }
        out.len = end;
    }

    fn setCaret(out: *Output, cell_start: usize, value: []const u8, delta: usize) void {
        var at = @min(delta, value.len);
        while (at > 0 and at < value.len and value[at] & 0xc0 == 0x80) at -= 1;
        out.caret = out.len + cell_start + at;
    }
};

const test_alloc = std.testing.allocator;

fn checkEdit(source: []const u8, kind: Kind, expected: []const u8) !void {
    const caret = mem.indexOfScalar(u8, source, '^').?;
    const doc = try mem.concat(test_alloc, u8, &.{ source[0..caret], source[caret + 1 ..] });
    defer test_alloc.free(doc);
    const table = locate(doc, caret) orelse return error.TestUnexpectedResult;
    const edit = (try table.plan(test_alloc, kind)) orelse return error.TestUnexpectedResult;
    defer test_alloc.free(edit.text);
    const marked = mem.indexOfScalar(u8, expected, '^').?;
    const joined = try mem.concat(test_alloc, u8, &.{ doc[0..edit.from], edit.text, doc[edit.to..] });
    defer test_alloc.free(joined);
    try std.testing.expectEqual(marked, edit.start);
    try std.testing.expectEqual(marked, edit.end);
    const unmarked = try mem.concat(test_alloc, u8, &.{ expected[0..marked], expected[marked + 1 ..] });
    defer test_alloc.free(unmarked);
    try std.testing.expectEqualStrings(unmarked, joined);
    if (kind != .delete_table) try std.testing.expect(locate(joined, edit.start) != null);
}

test "row operations keep the divider second, including on header changes" {
    try checkEdit("| ^A |\n| -: |", .row_above, "| ^ |\n| -: |\n| A |");
    try checkEdit("| ^A |\n| -: |", .row_below, "| A |\n| -: |\n| ^ |");
    try checkEdit("| A |\n| -: |\n| é^x |", .row_up, "| é^x |\n| -: |\n| A |");
    try checkEdit("| é^x |\n| -: |\n| A |", .row_down, "| A |\n| -: |\n| é^x |");
    try checkEdit("| ^A |\n| -: |\n| B |", .delete_row, "| ^B |\n| -: |");
    try checkEdit("| A |\n| -: |\n| ^B |", .delete_row, "| ^A |\n| -: |");
    try checkEdit("| A |\r\n| -: |\n| ^- |\r\n| C |\nend", .delete_row, "| A |\r\n| -: |\n| ^C |\nend");
    try checkEdit("| prose |\n| A |\n| -: |\n| ^- |", .row_up, "| prose |\n\n| ^- |\n| -: |\n| A |");
    try checkEdit("before\r\n| A |\r\n| -: |\r\n| ^B |\nafter", .row_above, "before\r\n| A |\r\n| -: |\r\n| ^ |\r\n| B |\nafter");
}

test "column operations move cell contents and delimiter markers together" {
    const doc = "A | B\n:-| -:\nα^x| Z";
    try checkEdit(doc, .column_before, "|  | A | B |\n| --- | :- | -: |\n| ^ | αx | Z |");
    try checkEdit(doc, .column_after, "| A |  | B |\n| :- | --- | -: |\n| αx | ^ | Z |");
    try checkEdit(doc, .column_right, "| B | A |\n| -: | :- |\n| Z | α^x |");
    try checkEdit("A | B\n:-| -:\nαx| ^Z", .column_left, "| B | A |\n| -: | :- |\n| ^Z | αx |");
    try checkEdit(doc, .delete_column, "| B |\n| -: |\n| Z^ |");
    try checkEdit("A | B\n:-| -:\nαx| ^Z", .delete_column, "| A |\n| :- |\n| ^αx |");
    try checkEdit("p | q | r\n^A | B\n- | -\nx | y | z", .column_before, "p | q | r\n\n| ^ | A | B |\n| --- | - | - |\n\nx | y | z");
}

test "alignment, transpose, and table deletion preserve unrelated bytes" {
    try checkEdit("A | B\n- | -:\nα^x | Z", .align_left, "A | B\n:--- | -:\nα^x | Z");
    try checkEdit("A | B\n- | ^-:\nαx | Z", .align_center, "A | B\n- | ^:---:\nαx | Z");
    try checkEdit("^A | B\n:- | -:\nαx | Z", .align_right, "^A | B\n---: | -:\nαx | Z");
    try checkEdit("p\r\nA | B | C\r\n:- | -: | -\r\nαx | β^y | Z\r\nq", .transpose, "p\r\n| A | αx |\r\n| --- | --- |\r\n| B | β^y |\r\n| C | Z |\r\nq");
    try checkEdit("A | ^B\n- | -", .transpose, "| A |\n| --- |\n| ^B |");
    try checkEdit("p\r\n| ^A |\r\n| - |\r\nq", .delete_table, "p\r\n^\r\nq");
}

test "locate rejects protected or unsupported ranges and no-ops allocate nothing" {
    const doc = "\xef\xbb\xbf| α |\r\n| :- |\r\nend";
    const t = locate(doc, 5).?;
    try std.testing.expectEqualStrings("| α |\r\n| :- |", doc[t.from..t.to]);
    try std.testing.expect(t.enabled(.copy) and !t.enabled(.delete_row) and !t.enabled(.delete_column));
    try std.testing.expect(locate(doc, 7) != null);
    try std.testing.expect(locate(doc, 6) == null);
    try std.testing.expect(locate(doc, 10) == null);
    try std.testing.expect(!locate(doc, 12).?.enabled(.row_below));
    try std.testing.expect(locate("```\n| A |\n| - |\n```", 6) == null);
    try std.testing.expect(locate("   ~~~~lang\n| A |\n| - |", 14) == null);
    try std.testing.expect(locate("| a\\|b | x |\n| - | - |", 2) == null);
    try std.testing.expect(locate("A | B\n::--- | -", 2) == null);
    try std.testing.expect(grammar.isDivider(":-: | -:\r", 2) and !grammar.isDivider(": : | -:", 2));
    const too_wide = repeated("| A ", max_columns + 1);
    const too_wide_rule = repeated("| - ", max_columns + 1);
    try std.testing.expect(locate(too_wide[0..] ++ "|\n" ++ too_wide_rule[0..] ++ "|", 2) == null);
    const fenced = "| A |\n| - |\n``` |lang\n| B |\n```";
    try std.testing.expectEqualStrings("| A |\n| - |", fenced[0..locate(fenced, 2).?.to]);
    const same = "| A |\n| - |\n| A |";
    try std.testing.expect((try locate(same, 2).?.plan(test_alloc, .row_down)) == null);
    try std.testing.expect((try t.plan(test_alloc, .align_left)) == null);
    try std.testing.expect((try t.plan(test_alloc, .copy)) == null);
    const tall = "| A |\n| - |" ++ repeated("\n| B |", max_rows)[0..];
    try std.testing.expect(locate(tall, 2) == null);
    const tall_for_transpose = "| A |\n| - |" ++ repeated("\n| B |", max_columns)[0..];
    try std.testing.expect(!locate(tall_for_transpose, 2).?.enabled(.transpose));
}
