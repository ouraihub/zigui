//! Text ornaments measured against the same byte offsets as selection and hit testing.
const std = @import("std");
const visual = @import("visual.zig");
const Canvas = @import("../../frame/canvas.zig").Canvas;
const types = @import("../../core/types.zig");
const Range = @import("../../text/edit_buffer.zig").Range;

pub const Options = struct {
    pub const Annotation = @import("decorations.zig").Annotation;
    pub const StyledRun = @import("decorations.zig").StyledRun;
    pub const DocumentHighlights = @import("decorations.zig").DocumentHighlights;
    indent: ?Indent = null,
    whitespace: enum { selection, none, all, boundary, trailing } = .none,
    space_marker: ?[]const u8 = null,
    tab_marker: ?[]const u8 = null,
    brackets: bool = false,
    tab_size: u8 = 4,
    annotations: []const @This().Annotation = &.{},
    inlay_background: bool = false,
    diagnostic_padding: f32 = 0,
    diagnostic_min_column: f32 = 0,
    document_colors: enum { none, inlay, border, background } = .none,
    /// Sorted, non-overlapping byte ranges in the committed value.
    styled_runs: []const @This().StyledRun = &.{},
    document_highlights: ?@This().DocumentHighlights = null,
};
pub const Annotation = struct {
    range: @import("../../text/edit_buffer.zig").Range,
    text: []const u8 = "",
    color: ?[4]f32 = null,
    diagnostic_color: ?types.Color = null,
    /// A muted label placed after the logical line's text, inlays, and diagnostic.
    trailing: ?struct { padding: f32, min_column: f32 } = null,
};

pub const StyledRun = struct { range: Range, color: types.Color };
pub const DocumentHighlights = struct { caret: usize, ranges: []const Range };

pub const Indent = struct {
    width: f32 = 1,
    active_width: f32 = 1,
    coloring: enum { disabled, fixed, indent_aware } = .fixed,
    background: bool = false,
};

pub const Row = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    range: @import("../../text/edit_buffer.zig").Range,
    logical_start: bool,
};

fn ink(cv: *Canvas, depth: usize) types.Color {
    const t = cv.c.theme;
    return switch (depth % 4) {
        0 => t.accent,
        1 => t.accent_pressed,
        2 => t.accent_hover,
        else => t.muted,
    };
}

fn leading(text: []const u8) []const u8 {
    return text[0 .. text.len - std.mem.trimStart(u8, text, " \t").len];
}

pub fn activeIndent(m: visual.Metrics, text: []const u8, at: usize) f32 {
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |i| i + 1 else 0;
    return m.width(leading(text[start..]), false);
}

pub fn guides(cv: *Canvas, m: visual.Metrics, line: []const u8, row: Row, opts: Options, active: f32) void {
    const pref = opts.indent orelse return;
    if (!row.logical_start) return;
    const unit = m.width(" ", false) * @as(f32, @floatFromInt(@max(1, opts.tab_size)));
    if (unit <= 0) return;
    const end = @min(row.width + row.x, m.width(leading(line), false));
    var level: usize = @intFromFloat(@floor(@max(0, row.x) / unit));
    while ((@as(f32, @floatFromInt(level)) + 1) * unit <= end + 0.01) : (level += 1) {
        const x = @as(f32, @floatFromInt(level)) * unit - row.x;
        const color = if (pref.coloring == .indent_aware) ink(cv, level) else cv.c.theme.border;
        if (pref.background) cv.rect(.{ .x = x, .y = row.y, .w = unit, .h = row.height }, ink(cv, level).withAlpha(0.07), 0);
        if (pref.coloring == .disabled) continue;
        const current = @abs(active - (x + row.x + unit)) < 0.01;
        cv.rect(.{ .x = x, .y = row.y, .w = if (current) pref.active_width else pref.width, .h = row.height }, if (current) cv.c.theme.accent else color, 0);
    }
}

pub fn spaces(cv: *Canvas, m: visual.Metrics, line: []const u8, row: Row, opts: Options, d: visual.Display, secondary: []const visual.Secondary, focused: bool) void {
    if (opts.whitespace == .none or (opts.whitespace == .selection and !focused)) return;
    const trim_end = std.mem.trimEnd(u8, line, " \t").len;
    const start = if (opts.whitespace == .trailing) trim_end else m.offsetAt(line, @max(0, row.x - m.style.tab_stop), false);
    const stop = @min(line.len, m.offsetAt(line, row.x + row.width + m.style.size, false));
    if (start >= stop) return;
    for (line[start..stop], start..) |ch, i| {
        if (ch != ' ' and ch != '\t') continue;
        const show = switch (opts.whitespace) {
            .none => false,
            .all, .trailing => true,
            .selection => spans(d.selection, row.range.start + i) or blk: {
                for (secondary) |cursor| if (spans(cursor.selection, row.range.start + i)) break :blk true;
                break :blk false;
            },
            .boundary => ch == '\t' or i == 0 or i >= trim_end or line[i - 1] == ' ' or (i + 1 < line.len and line[i + 1] == ' '),
        };
        if (!show) continue;
        const left = m.width(line[0..i], false) - row.x;
        const right = m.width(line[0 .. i + 1], false) - row.x;
        const mid = row.y + row.height / 2;
        if (if (ch == ' ') opts.space_marker else opts.tab_marker) |marker| {
            cv.text(.{ .x = (left + right - m.width(marker, false)) / 2, .y = mid - m.text.lineHeight(m.style) / 2 }, marker, m.style, cv.c.theme.muted);
            continue;
        }
        if (ch == ' ') {
            cv.circle(.{ .x = (left + right) / 2, .y = mid }, 1, cv.c.theme.muted);
        } else if (right - left > 5) {
            const stroke: @import("../../frame/canvas.zig").Stroke = .{ .color = cv.c.theme.muted };
            cv.polyline(&.{ .{ .x = left + 2, .y = mid }, .{ .x = right - 2, .y = mid }, .{ .x = right - 5, .y = mid - 3 } }, stroke);
            cv.line(.{ .x = right - 2, .y = mid }, .{ .x = right - 5, .y = mid + 3 }, stroke);
        }
    }
}

fn spans(r: @import("../../text/edit_buffer.zig").Range, at: usize) bool {
    return at >= r.start and at < r.end;
}

pub const Brackets = struct {
    depth: usize = 0,
    quote: u8 = 0,
    escape: bool = false,

    // ponytail: lexical quote handling; parser-produced bracket tokens can replace it.
    fn advance(self: *Brackets, ch: u8) ?usize {
        if (ch == '\n') self.* = .{ .depth = self.depth };
        if (self.quote != 0) {
            if (self.escape) self.escape = false else if (ch == '\\') self.escape = true else if (ch == self.quote) self.quote = 0;
            return null;
        }
        switch (ch) {
            '"', '\'', '`' => {
                self.quote = ch;
                return null;
            },
            '(', '[', '{' => {
                self.depth += 1;
                return self.depth - 1;
            },
            ')', ']', '}' => {
                self.depth -|= 1;
                return self.depth;
            },
            else => return null,
        }
    }

    pub fn scan(self: *Brackets, source: []const u8) void {
        for (source) |ch| _ = self.advance(ch);
    }

    fn draw(self: *Brackets, cv: *Canvas, m: visual.Metrics, line: []const u8, from: usize, end: usize, x: f32, y: f32, color: types.Color) void {
        var start = from;
        for (line[from..end], from..) |ch, i| {
            const depth = self.advance(ch);
            if (depth == null and ch != '\t') continue;
            textRun(cv, m, line, start, i, x, y, color);
            if (depth) |level| cv.text(.{ .x = x + m.width(line[0..i], false), .y = y }, line[i..][0..1], m.style, ink(cv, level));
            start = i + 1;
        }
        textRun(cv, m, line, start, end, x, y, color);
    }
};

fn textRun(cv: *Canvas, m: visual.Metrics, line: []const u8, start: usize, end: usize, x: f32, y: f32, color: types.Color) void {
    if (start < end) cv.text(.{ .x = x + m.width(line[0..start], false), .y = y }, line[start..end], m.style, color);
}

fn coloredRun(cv: *Canvas, m: visual.Metrics, line: []const u8, start: usize, end: usize, x: f32, y: f32, color: types.Color, brackets: ?*Brackets) void {
    if (brackets) |b| return b.draw(cv, m, line, start, end, x, y, color);
    var at = start;
    while (std.mem.indexOfScalarPos(u8, line[0..end], at, '\t')) |tab| {
        textRun(cv, m, line, at, tab, x, y, color);
        at = tab + 1;
    }
    textRun(cv, m, line, at, end, x, y, color);
}

pub fn paintText(cv: *Canvas, m: visual.Metrics, line: []const u8, r: Range, x: f32, y: f32, runs: []const StyledRun, brackets: ?*Brackets) void {
    var lo: usize = 0;
    var hi = runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (runs[mid].range.end <= r.start) lo = mid + 1 else hi = mid;
    }
    if (brackets == null and (lo == runs.len or runs[lo].range.start >= r.end)) {
        cv.text(.{ .x = x, .y = y }, line, m.style, cv.c.theme.text);
        return;
    }
    var at: usize = 0;
    for (runs[lo..]) |run| {
        if (run.range.start >= r.end) break;
        const start = @max(r.start, run.range.start) - r.start;
        const end = @min(r.end, run.range.end) - r.start;
        coloredRun(cv, m, line, at, start, x, y, cv.c.theme.text, brackets);
        coloredRun(cv, m, line, start, end, x, y, run.color, brackets);
        at = end;
    }
    coloredRun(cv, m, line, at, line.len, x, y, cv.c.theme.text, brackets);
}

pub fn annotationColor(value: [4]f32) types.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

pub fn paintAnnotations(cv: *Canvas, m: visual.Metrics, line: []const u8, row: Row, opts: Options) void {
    if (opts.annotations.len == 0) return;
    const stroke = cv.c.theme.controls.stroke;
    var label_x: ?f32 = null;
    var diagnostic: ?Annotation = null;
    var trailing: ?Annotation = null;
    for (opts.annotations) |ann| {
        if (ann.trailing != null) {
            if (ann.range.start == row.range.end and ann.text.len != 0) trailing = ann;
            continue;
        }
        if (ann.diagnostic_color != null) {
            if (ann.range.start == row.range.end) diagnostic = ann;
            continue;
        }
        if (ann.color) |value| {
            if (ann.range.end <= row.range.start or ann.range.start >= row.range.end) continue;
            const color = annotationColor(value);
            const left = m.width(line[0 .. @max(ann.range.start, row.range.start) - row.range.start], false) - row.x;
            const right = m.width(line[0 .. @min(ann.range.end, row.range.end) - row.range.start], false) - row.x;
            switch (opts.document_colors) {
                .none => {},
                .inlay => if (ann.range.end <= row.range.end) cv.rect(.{ .x = left, .y = row.y + row.height - 3, .w = @min(8, right - left), .h = 3 }, color, 1),
                .background => cv.rect(.{ .x = left, .y = row.y, .w = right - left, .h = row.height }, color.withAlpha(@min(0.20, color.a)), 0),
                .border => {
                    cv.rect(.{ .x = left, .y = row.y, .w = right - left, .h = stroke }, color, 0);
                    cv.rect(.{ .x = left, .y = row.y + row.height - stroke, .w = right - left, .h = stroke }, color, 0);
                    cv.rect(.{ .x = left, .y = row.y, .w = stroke, .h = row.height }, color, 0);
                    cv.rect(.{ .x = right - stroke, .y = row.y, .w = stroke, .h = row.height }, color, 0);
                },
            }
            continue;
        }
        if (ann.text.len == 0 or ann.range.start < row.range.start or ann.range.start > row.range.end) continue;
        // ponytail: append labels to the row until the field supports virtual inline runs.
        const x = label_x orelse m.width(line, false) - row.x + 6;
        const width = m.width(ann.text, false) + 4;
        if (opts.inlay_background) cv.rect(.{ .x = x, .y = row.y + 1, .w = width, .h = @max(0, row.height - 2) }, cv.c.theme.surface_pressed, 2);
        cv.text(.{ .x = x + 2, .y = row.y }, ann.text, m.style, cv.c.theme.muted);
        label_x = x + width + 4;
    }
    if (diagnostic) |ann| {
        const line_end = m.width(line, false) - row.x;
        const padded_end = line_end + opts.diagnostic_padding * m.width("m", false);
        const min_start = opts.diagnostic_min_column * m.width(" ", false) - row.x;
        const x = @max(label_x orelse line_end, padded_end, min_start);
        if (x < row.width) {
            cv.text(.{ .x = x, .y = row.y + (row.height - m.text.lineHeight(m.style)) / 2 }, ann.text, m.style, ann.diagnostic_color.?);
            label_x = x + m.width(ann.text, false) + 6;
        }
    }
    if (trailing) |ann| {
        const placement = ann.trailing.?;
        const line_end = m.width(line, false) - row.x;
        const padded_end = line_end + placement.padding * m.width(" ", false);
        const min_start = placement.min_column * m.width(" ", false) - row.x;
        const x = @max(label_x orelse line_end, padded_end, min_start);
        if (x < row.width) cv.text(.{ .x = x, .y = row.y + (row.height - m.text.lineHeight(m.style)) / 2 }, ann.text, m.style, cv.c.theme.muted);
    }
}

test "trailing annotation follows inlays and diagnostics on its own row" {
    const t = std.testing;
    const canvas = @import("../../frame/canvas.zig");
    const tester = @import("../../testing/tester.zig");
    const context = @import("../../frame/context.zig");
    const Model = struct {
        ordered: bool = false,

        fn draw(self: *@This(), c: *context.Context) void {
            const cv = canvas.canvas(c, .{});
            const m: visual.Metrics = .{ .text = c.text, .style = c.theme.textStyle(.{ .mono = true }) };
            const opts: Options = .{ .annotations = &.{
                .{ .range = .{ .start = 4, .end = 4 }, .text = "trail", .trailing = .{ .padding = 2, .min_column = 30 } },
                .{ .range = .{ .start = 2, .end = 2 }, .text = "inlay" },
                .{ .range = .{ .start = 4, .end = 4 }, .text = "diagnostic", .diagnostic_color = c.theme.accent },
            } };
            const row: Row = .{ .x = 0, .y = 0, .width = 440, .height = 24, .range = .{ .start = 0, .end = 4 }, .logical_start = true };
            var first = row;
            first.range.end = 1;
            paintAnnotations(cv, m, "c", first, opts);
            if (cv.shapes.items.len != 0) return;
            paintAnnotations(cv, m, "code", row, opts);
            const shapes = cv.shapes.items;
            if (shapes.len != 3) return;
            const trail = shapes[2].text;
            const diag = shapes[1].text;
            self.ordered = std.mem.eql(u8, trail.str, "trail") and
                std.mem.eql(u8, diag.str, "diagnostic") and
                trail.at.x >= @max(diag.at.x + m.width(diag.str, false), 30 * m.width(" ", false));
        }
    };
    var harness = try tester.Tester.init(t.allocator, .{ .size = .{ .w = 440, .h = 80 } });
    defer harness.deinit();
    var model: Model = .{};
    harness.frame(context.View.init(&model, Model.draw));
    try t.expect(model.ordered);
}
