//! Result identities, labels and row rendering shared by the navigation popup and dock.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const project = @import("autocode_project_contract");
const Workspace = @import("../workspace/workspace.zig").Workspace;
const menu = @import("../menus/app_menu.zig");
const document = @import("../editor/document_nav.zig");

pub const Hit = project.SearchResult.Hit;
pub const Selection = union(enum) {
    file: struct { path: []const u8, position: ?document.Position },
    recent: []const u8,
    command: menu.Command,
    hit: Hit,
};

/// Paint a single result, reporting clicks without changing picker selection or focus.
pub fn row(
    c: *ui.Context,
    locale: i18n.Locale,
    space: *const Workspace,
    item: Selection,
    index: usize,
    height: f32,
    selected: bool,
    radius: usize,
) bool {
    const m = c.theme.controls;
    const label = switch (item) {
        .file => |file| file.path,
        .recent => |path| c.alloc().dupe(u8, path) catch @panic("recent project label"),
        .command => |command| locale.text(command.label()),
        .hit => |hit| c.alloc().print("{s}:{d}", .{ hit.path, hit.line + 1 }) catch
            @panic("search result label"),
    };
    switch (item) {
        .command => c.key(@tagName(item.command)),
        .hit => c.keyInt(index),
        else => c.key(label),
    }
    const box = ui.div(c).row().wFull().h(height).shrink(0).gap(m.gap)
        .itemsCenter().px(m.gap).rounded(c.theme.radius).clip();
    defer box.end();
    const response = box.interact(.{
        .name = label,
        .focusable = false,
        .preserve_focus = item == .hit,
    });
    c.node(box.index).semantic = .{ .button = .{ .selected = selected } };
    if (selected or response.hovered) _ = box.bg(c.theme.surface_hover);
    switch (item) {
        .command => ui.text(c, label, .{ .truncate = true }),
        .file => |file| {
            const path = file.path;
            const name = std.Io.Dir.path.basename(path);
            if (space.editor_settings.flag(.finder_file_icons, null)) space.icons.file(c, name);
            ui.text(c, name, .{ .truncate = true });
            if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
                ui.text(c, path[0..slash], .{ .color = c.theme.muted, .truncate = true });
            }
        },
        .recent => {
            ui.icon(c, .folder, null);
            ui.text(c, label, .{ .truncate = true });
        },
        .hit => |hit| {
            const column = ui.div(c).wFull().hFull().itemsStart().py(m.inset).clip();
            defer column.end();
            ui.text(c, label, .{ .truncate = true });
            const style: ui.TextOptions = .{ .mono = true, .truncate = true };
            const kept = c.alloc().dupe(u8, hit.context) catch @panic("result context");
            var lines = std.mem.splitScalar(u8, kept, '\n');
            var line: usize = 0;
            while (lines.next()) |text| : (line += 1) {
                if (line + radius < hit.context_before or line > hit.context_before + radius) continue;
                ui.text(c, if (line == hit.context_before)
                    c.alloc().dupe(u8, hit.excerpt) catch @panic("result excerpt")
                else
                    std.mem.trimEnd(u8, text, "\r"), style);
            }
        },
    }
    return response.clicked;
}
