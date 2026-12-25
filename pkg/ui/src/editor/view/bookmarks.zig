//! Session-local line bookmarks for one editor instance.
const std = @import("std");
const Context = @import("../../frame/context.zig").Context;
const visual = @import("visual.zig");
const widgets = @import("../../widgets/primitives.zig");

pub const Bookmarks = struct {
    lines: [64]usize = undefined,
    len: usize = 0,

    pub fn width(label: ?[]const u8, room: f32) f32 {
        return if (label == null or room < 96) 0 else 20;
    }

    pub fn draw(self: *Bookmarks, c: *Context, m: visual.Metrics, text: visual.Lines, w: f32, height: f32, scroll: f32, label: []const u8, enabled: bool) void {
        if (w == 0) return;
        c.key("editor-bookmarks");
        const rail = widgets.div(c).size(w, height).clip();
        defer rail.end();
        const h = m.lineHeight();
        const first: usize = @min(text.rows.len, @as(usize, @intFromFloat(@floor(scroll / h))));
        const last: usize = @min(text.rows.len, @as(usize, @intFromFloat(@ceil((scroll + height) / h))));
        if (first == last) return;
        var previous: usize = text.rows[first].start;
        var line = std.mem.count(u8, text.text[0..previous], "\n");
        for (first..last) |row| {
            const start = text.rows[row].start;
            if (start != 0 and text.text[start - 1] != '\n') continue;
            line += std.mem.count(u8, text.text[previous..start], "\n");
            previous = start;
            const current = std.mem.indexOfScalar(usize, self.lines[0..self.len], line);
            c.keyInt(line);
            const item = widgets.div(c).absolute(0, @as(f32, @floatFromInt(row)) * h - scroll).size(w, h).center();
            defer item.end();
            const name = c.alloc().print("{s} {d}", .{ label, line + 1 }) catch @panic("out of memory");
            const disabled = !enabled or (current == null and self.len == self.lines.len);
            const hit = item.interact(.{ .name = name, .focusable = !disabled, .cursor = if (disabled) .arrow else .hand });
            c.node(item.index).semantic = .{ .button = .{ .selected = current != null, .disabled = disabled } };
            if (hit.focused) _ = item.border(c.theme.focus, c.theme.controls.stroke);
            if (current != null or hit.hovered or hit.focused)
                widgets.text(c, if (current != null) "◆" else "◇", .{ .color = if (current != null) c.theme.accent else c.theme.muted });
            if (hit.clicked and !disabled) {
                if (current) |i| {
                    self.len -= 1;
                    self.lines[i] = self.lines[self.len];
                } else {
                    self.lines[self.len] = line;
                    self.len += 1;
                }
            }
        }
    }
};
