//! Draws already evaluated source highlights. No grammar or package handling in the view.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings_contract");
const Span = settings.HighlightSpan;
const Palette = settings.SyntaxPalette;
const LspRange = @import("autocode_language_contract").State.Range;
const ByteRange = struct { start: usize, end: usize };
const ResolvedRange = struct { first: usize, last: usize, start: usize, end: usize };
pub const max_line_bytes = 4096;

/// Invalid or unrepresentable UTF-16 endpoints must not fade an unrelated token.
fn byteColumn(line: []const u8, column: u32) ?usize {
    if (column > line.len or line.len > max_line_bytes) return null;
    var remaining = column;
    var i: usize = 0;
    while (remaining != 0 and i < line.len) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch return null;
        const units: u32 = if (len == 4) 2 else 1;
        if (units > remaining or len > line.len - i) return null;
        remaining -= units;
        i += len;
    }
    return if (remaining == 0) i else null;
}

pub fn resolveRanges(a: std.mem.Allocator, lines: []const []const u8, ranges: []const LspRange) []const ResolvedRange {
    var resolved: std.ArrayList(ResolvedRange) = .empty;
    for (ranges) |r| {
        if (r.start.line > r.end.line or r.end.line >= lines.len) continue;
        const start = byteColumn(lines[r.start.line], r.start.character) orelse continue;
        const end = byteColumn(lines[r.end.line], r.end.character) orelse continue;
        if (r.start.line == r.end.line and start >= end) continue;
        resolved.append(a, .{ .first = r.start.line, .last = r.end.line, .start = start, .end = end }) catch
            @panic("diagnostic ranges: out of memory");
    }
    return resolved.items;
}

pub fn fadedRow(a: std.mem.Allocator, len: usize, index: usize, ranges: []const ResolvedRange) []const ByteRange {
    var row_ranges: std.ArrayList(ByteRange) = .empty;
    for (ranges) |r| {
        if (r.first > index or r.last < index) continue;
        const left = if (r.first == index) r.start else 0;
        const right = if (r.last == index) r.end else len;
        if (left >= right) continue;
        row_ranges.append(a, .{ .start = left, .end = right }) catch @panic("diagnostic ranges: out of memory");
    }
    const items = row_ranges.items;
    std.mem.sort(ByteRange, items, {}, struct {
        fn lessThan(_: void, lhs: ByteRange, rhs: ByteRange) bool {
            return lhs.start < rhs.start;
        }
    }.lessThan);
    var n: usize = 0;
    for (items) |r| {
        if (n != 0 and r.start <= items[n - 1].end) {
            items[n - 1].end = @max(items[n - 1].end, r.end);
        } else {
            items[n] = r;
            n += 1;
        }
    }
    return items[0..n];
}

/// Draws a row when syntax or a tagged diagnostic overlaps it.
pub fn draw(
    c: *ui.Context,
    palette: *const Palette,
    line: []const u8,
    offset: usize,
    spans: []const Span,
    style: ui.text_system.TextStyle,
    height: f32,
    faded: []const ByteRange,
    fade: f32,
    emphasize_definitions: bool,
) bool {
    if (line.len == 0 or line.len > max_line_bytes) return false;
    var lo: usize = 0;
    var hi = spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (spans[mid].end <= offset) lo = mid + 1 else hi = mid;
    }
    const limit = offset + line.len;
    if (faded.len == 0 and (lo == spans.len or spans[lo].start >= limit)) return false;
    const canvas = ui.canvas(c, .{ .width = .fill, .height = .{ .px = height } });
    var x: f32 = 0;
    var at: usize = 0;
    var dim = faded;
    for (spans[lo..]) |span| {
        if (span.start >= limit) break;
        const start = @max(span.start, offset) - offset;
        const end = @min(span.end, limit) - offset;
        paint(canvas, &x, line, at, start, style, c.theme.text, &dim, fade);
        var capture_style = style;
        if (emphasize_definitions and std.mem.eql(u8, span.scope, "function.definition")) capture_style.weight = .semibold;
        const ink = palette.color(span.scope) orelse c.theme.text;
        paint(canvas, &x, line, start, end, capture_style, ink, &dim, fade);
        at = end;
    }
    paint(canvas, &x, line, at, line.len, style, c.theme.text, &dim, fade);
    return true;
}

fn paint(canvas: *ui.Canvas, x: *f32, line: []const u8, start: usize, end: usize, style: ui.text_system.TextStyle, ink: ui.Color, faded: *[]const ByteRange, fade: f32) void {
    var at = start;
    while (faded.len != 0 and at < end) {
        const r = faded.*[0];
        if (r.start >= end) break;
        if (at < r.start) run(canvas, x, line[at..r.start], style, ink);
        const through = @min(r.end, end);
        if (through > at) {
            run(canvas, x, line[@max(at, r.start)..through], style, ink.withAlpha(ink.a * (1 - fade)));
            at = through;
        }
        if (r.end > end) break;
        faded.* = faded.*[1..];
    }
    run(canvas, x, line[at..end], style, ink);
}

fn run(canvas: *ui.Canvas, x: *f32, text: []const u8, style: ui.text_system.TextStyle, ink: ui.Color) void {
    if (text.len == 0) return;
    canvas.text(.{ .x = x.* }, text, style, ink);
    x.* += canvas.textWidth(text, style);
}

test "tagged diagnostic positions reject invalid UTF-16 boundaries and merge overlaps" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const lines: []const []const u8 = &.{ "a😀b", "cédé" };
    const ranges: []const LspRange = &.{
        .{ .start = .{ .line = 0, .character = 1 }, .end = .{ .line = 1, .character = 1 } },
        .{ .start = .{ .line = 0, .character = 3 }, .end = .{ .line = 0, .character = 4 } },
        .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 2 } },
        .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 1, .character = 99 } },
        .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 2, .character = 0 } },
    };
    const resolved = resolveRanges(arena.allocator(), lines, ranges);
    try t.expectEqualSlices(ByteRange, &.{.{ .start = 1, .end = 6 }}, fadedRow(arena.allocator(), lines[0].len, 0, resolved));
    try t.expectEqualSlices(ByteRange, &.{.{ .start = 0, .end = 1 }}, fadedRow(arena.allocator(), lines[1].len, 1, resolved));
}
