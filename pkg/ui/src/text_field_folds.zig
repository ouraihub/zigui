//! Indentation folds map visible rows to committed byte offsets without editing the buffer.
const std = @import("std");
const Context = @import("context.zig").Context;
const visual = @import("text_field_visual.zig");
const widgets = @import("widgets.zig");
const Range = @import("edit_buffer.zig").Range;

pub const Folds = struct {
    items: [32]Range = undefined,
    len: usize = 0,

    pub fn reveal(self: *Folds, at: usize) void {
        var i = self.len;
        while (i > 0) {
            i -= 1;
            if (at >= self.items[i].start and at < self.items[i].end) self.remove(i);
        }
    }

    fn remove(self: *Folds, i: usize) void {
        self.len -= 1;
        self.items[i] = self.items[self.len];
    }

    pub fn project(self: *const Folds, c: *Context, lines: visual.Lines) visual.Lines {
        if (self.len == 0) return lines;
        const rows = c.alloc().alloc(@import("text.zig").Line, lines.rows.len) catch @panic("out of memory");
        var len: usize = 0;
        for (lines.rows, 0..) |r, i| {
            for (self.items[0..self.len]) |hidden| {
                if (r.start >= hidden.start and r.start < hidden.end) break;
            } else {
                rows[len] = r;
                rows[len].end = @intCast(lines.range(i).end);
                len += 1;
            }
        }
        return .{ .text = lines.text, .rows = rows[0..len], .explicit_ends = true };
    }

    pub fn draw(self: *Folds, c: *Context, m: visual.Metrics, lines: visual.Lines, w: f32, height: f32, y: f32, label: []const u8, caret: usize) void {
        if (w <= 0) return;
        c.key("editor-folds");
        const rail = widgets.div(c).size(w, height).clip();
        defer rail.end();
        const h = m.lineHeight();
        const first: usize = @min(lines.rows.len, @as(usize, @intFromFloat(@floor(y / h))));
        const last: usize = @min(lines.rows.len, @as(usize, @intFromFloat(@ceil((y + height) / h))));
        if (first == last) return;
        var previous: usize = lines.rows[first].start;
        var number = 1 + std.mem.count(u8, lines.text[0..previous], "\n");
        for (first..last) |i| {
            const start = lines.rows[i].start;
            if (start > 0 and lines.text[start - 1] != '\n') continue;
            number += std.mem.count(u8, lines.text[previous..start], "\n");
            previous = start;
            const region = block(lines.text, start) orelse continue;
            const active = for (self.items[0..self.len], 0..) |fold, n| {
                if (fold.start == region.start) break @as(?usize, n);
            } else null;
            const disabled = active == null and (self.len == self.items.len or (caret >= region.start and caret < region.end));
            c.keyInt(start);
            const button = widgets.div(c).absolute(0, @as(f32, @floatFromInt(i)) * h - y).size(w, h).center();
            defer button.end();
            const name = c.alloc().print("{s} {d}", .{ label, number }) catch @panic("out of memory");
            const hit = button.interact(.{ .name = name, .focusable = !disabled, .cursor = if (disabled) .arrow else .hand });
            c.node(button.index).semantic = .{ .button = .{ .selected = active != null, .disabled = disabled } };
            if (hit.focused) _ = button.border(c.theme.focus, c.theme.controls.stroke);
            widgets.text(c, if (active == null) "⌄" else "›", .{ .color = c.theme.muted });
            if (hit.clicked and !disabled) {
                if (active) |n| self.remove(n) else {
                    self.items[self.len] = region;
                    self.len += 1;
                }
            }
        }
    }
};

fn indent(line: []const u8) ?usize {
    var width: usize = 0;
    for (line) |ch| switch (ch) {
        ' ' => width += 1,
        '\t' => width += 4 - width % 4,
        '\r' => {},
        else => return width,
    };
    return null;
}

fn block(text: []const u8, start: usize) ?Range {
    const head = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return null;
    const prefix = indent(text[start..head]) orelse return null;
    var at = head + 1;
    var stop = at;
    const limit = @min(text.len, start +| (64 * 1024));
    while (at < limit) {
        const end = std.mem.indexOfScalarPos(u8, text[0..limit], at, '\n') orelse if (limit == text.len) text.len else return null;
        const level = indent(text[at..end]);
        if (level) |n| {
            if (n <= prefix) break;
            stop = @min(end + 1, text.len);
        }
        at = @min(end + 1, text.len);
    }
    if (at == limit and limit != text.len) return null;
    return if (stop > head + 1) .{ .start = head + 1, .end = stop } else null;
}

test "indentation folds leave the next sibling and its blank separator visible" {
    const text = "outer:\n  one\n    two\n\nnext\n";
    const range = block(text, 0).?;
    try std.testing.expectEqualStrings("  one\n    two\n", text[range.start..range.end]);
    try std.testing.expectEqualStrings("\nnext\n", text[range.end..]);
}
