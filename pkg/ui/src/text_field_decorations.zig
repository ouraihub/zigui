//! Text ornaments measured against the same byte offsets as selection and hit testing.
const std = @import("std");
const visual = @import("text_field_visual.zig");
const Canvas = @import("canvas.zig").Canvas;
const types = @import("types.zig");

pub const Options = struct {
    indent: ?Indent = null,
    whitespace: enum { selection, none, all, boundary, trailing } = .none,
    brackets: bool = false,
    tab_size: u8 = 4,
};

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
    range: @import("edit_buffer.zig").Range,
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
        if (ch == ' ') {
            cv.circle(.{ .x = (left + right) / 2, .y = mid }, 1, cv.c.theme.muted);
        } else if (right - left > 5) {
            const stroke: @import("canvas.zig").Stroke = .{ .color = cv.c.theme.muted };
            cv.polyline(&.{ .{ .x = left + 2, .y = mid }, .{ .x = right - 2, .y = mid }, .{ .x = right - 5, .y = mid - 3 } }, stroke);
            cv.line(.{ .x = right - 2, .y = mid }, .{ .x = right - 5, .y = mid + 3 }, stroke);
        }
    }
}

fn spans(r: @import("edit_buffer.zig").Range, at: usize) bool {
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

    pub fn draw(self: *Brackets, cv: *Canvas, m: visual.Metrics, line: []const u8, x: f32, y: f32) void {
        var start: usize = 0;
        for (line, 0..) |ch, i| {
            const depth = self.advance(ch);
            if (depth == null and ch != '\t') continue;
            if (start < i) cv.text(.{ .x = x + m.width(line[0..start], false), .y = y }, line[start..i], m.style, cv.c.theme.text);
            if (depth) |level| cv.text(.{ .x = x + m.width(line[0..i], false), .y = y }, line[i..][0..1], m.style, ink(cv, level));
            start = i + 1;
        }
        if (start < line.len) cv.text(.{ .x = x + m.width(line[0..start], false), .y = y }, line[start..], m.style, cv.c.theme.text);
    }
};
