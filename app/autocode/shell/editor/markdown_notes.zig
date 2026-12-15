//! Frame-local footnotes. Each document or message owns its numbering and return targets.
const std = @import("std");
const md = @import("zigui_markdown");
const ui = @import("zigui_ui");
const oom = "Markdown notes: out of memory";

pub const Reference = struct {
    note: *Note,
    number: []const u8,
    name: []const u8,
    origin: ui.Id = 0,
};

const Note = struct {
    label: []const u8,
    body: []const u8,
    index: usize,
    number: usize = 0,
    target: ui.Id = 0,
    refs: std.ArrayList(*Reference) = .empty,
};

/// Resolve forward references before drawing; assign numbers only as prose is emitted.
pub const Notes = struct {
    arena: std.mem.Allocator,
    zh: bool,
    by_label: std.StringHashMapUnmanaged(*Note) = .empty,
    has_definitions: bool = false,
    ordered: std.ArrayList(*Note) = .empty,
    clicked: ?*Reference = null,

    pub fn init(arena: std.mem.Allocator, doc: *const md.Document, zh: bool) Notes {
        var self = Notes{ .arena = arena, .zh = zh };
        const source = doc.source();
        if (std.mem.indexOf(u8, source, "[^") == null) return self;
        for (doc.blocks(), 0..) |block, index| {
            const range = block.note_label orelse continue;
            self.has_definitions = true;
            const label = range.slice(source);
            const bytes = source[range.end + 2 .. block.text.end];
            const body = std.mem.trim(u8, bytes, " \t\n\r");
            if (body.len == 0) continue;
            const entry = self.by_label.getOrPut(arena, label) catch @panic(oom);
            if (entry.found_existing) continue;
            const note = arena.create(Note) catch @panic(oom);
            note.* = .{ .label = label, .body = dedent(arena, body), .index = index };
            entry.value_ptr.* = note;
        }
        return self;
    }

    pub fn reference(self: *Notes, label: []const u8) ?*Reference {
        const note = self.by_label.get(label) orelse return null;
        if (note.number == 0) {
            self.ordered.append(self.arena, note) catch @panic(oom);
            note.number = self.ordered.items.len;
        }
        const ref = self.arena.create(Reference) catch @panic(oom);
        ref.* = .{
            .note = note,
            .number = self.fmt("[{d}]", .{note.number}),
            .name = if (self.zh)
                self.fmt("脚注 {d}，引用 {d}", .{ note.number, note.refs.items.len + 1 })
            else
                self.fmt("Footnote {d}, reference {d}", .{ note.number, note.refs.items.len + 1 }),
        };
        note.refs.append(self.arena, ref) catch @panic(oom);
        return ref;
    }

    fn fmt(self: *Notes, comptime pattern: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena, pattern, args) catch @panic(oom);
    }

    /// Keep original bytes visible for incomplete, duplicate and unused definitions.
    pub fn draw(self: *Notes, c: *ui.Context, doc: *const md.Document, typography: anytype) void {
        if (!self.has_definitions) return;
        var back: ?ui.Id = null;
        if (self.ordered.items.len > 0) {
            c.key("md-footnotes");
            const footer = ui.div(c).wFull().gap(c.theme.controls.gap);
            defer footer.end();
            ui.divider(c);
            ui.text(c, if (self.zh) "脚注" else "Footnotes", .{ .weight = .semibold });
            for (self.ordered.items) |note| {
                c.key(note.label);
                const row = ui.div(c).row().wFull().gap(c.theme.controls.gap).itemsStart();
                defer row.end();
                note.target = row.id();
                ui.text(c, note.refs.items[0].number, .{ .color = c.theme.muted });
                const column = ui.div(c).wFull().gap(c.theme.controls.inset);
                defer column.end();
                {
                    const body = ui.div(c).wFull();
                    defer body.end();
                    var actions = typography.actions;
                    actions.notes = null;
                    _ = @import("markdown_inline.zig").draw(
                        c,
                        body,
                        note.body,
                        "",
                        typography.proseOptions(c, .paragraph, 0),
                        typography.codeOptions(),
                        .left,
                        actions,
                    );
                }
                const returns = ui.div(c).row().wFull().scrollX().gap(c.theme.controls.inset);
                defer returns.end();
                for (note.refs.items, 1..) |ref, n| {
                    const name = if (self.zh)
                        self.fmt("返回脚注 {d} 的引用 {d}", .{ note.number, n })
                    else
                        self.fmt("Back to reference {d}.{d}", .{ note.number, n });
                    const label = if (note.refs.items.len == 1)
                        (if (self.zh) @as([]const u8, "↩ 返回正文") else "↩ Back")
                    else
                        self.fmt("↩ {d}", .{n});
                    if (ui.button(c, label, .{
                        .key = name,
                        .accessible_name = name,
                        .variant = .ghost,
                        .pad_x = c.theme.controls.inset,
                    }).clicked) back = ref.origin;
                }
            }
        }
        for (doc.blocks(), 0..) |block, index| {
            const range = block.note_label orelse continue;
            if (self.by_label.get(range.slice(doc.source()))) |note| {
                if (note.index == index and note.number > 0) continue;
            }
            c.keyInt(index);
            ui.text(c, block.text.slice(doc.source()), .{ .wrap = true });
        }
        const target = if (self.clicked) |ref| ref.note.target else back orelse return;
        if (c.revealScrollChild(typography.actions.viewport, target)) c.setFocus(0);
    }
};

fn dedent(arena: std.mem.Allocator, bytes: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, bytes, '\n') == null) return bytes;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var output: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| {
        if (output.items.len != 0) output.append(arena, '\n') catch @panic(oom);
        const rest = std.mem.cutPrefix(u8, line, "    ") orelse
            std.mem.cutPrefix(u8, line, "\t") orelse line;
        output.appendSlice(arena, rest) catch @panic(oom);
    }
    return output.items;
}
