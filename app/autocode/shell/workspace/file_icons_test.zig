//! EXT02 consumer: the project tree draws icon theme SVGs and keeps its state across switches.
const std = @import("std");
const ui = @import("zigui_ui");
const shell_module = @import("../root.zig");
const t = std.testing;
const entries = [_]@import("autocode_project_contract").Entry{
    .{ .id = "", .name = "", .relative_path = "", .kind = .directory, .parent = null, .depth = 0 },
    .{ .id = "src", .name = "src", .relative_path = "src", .kind = .directory, .parent = 0, .depth = 1 },
    .{ .id = "src/main.zig", .name = "main.zig", .relative_path = "src/main.zig", .kind = .file, .parent = 1, .depth = 2 },
    .{ .id = "notes.txt", .name = "notes.txt", .relative_path = "notes.txt", .kind = .file, .parent = 0, .depth = 1 },
};

const icon = "<svg viewBox=\"0 0 16 16\"><rect width=\"16\" height=\"16\" fill=\"#3a8\"/></svg>";

const Fake = struct {
    const Sources = shell_module.FileIconsProvider.Sources;
    fn file(_: *anyopaque, name: []const u8) Sources {
        return if (std.mem.endsWith(u8, name, ".zig"))
            .{ .primary = "<not-svg/>", .backup = icon }
        else
            .{};
    }
    fn folder(_: *anyopaque, _: []const u8, _: bool) Sources {
        return .{ .primary = icon };
    }
    fn chevron(_: *anyopaque, _: bool) Sources {
        return .{};
    }
};

fn images(tester: *ui.Tester) usize {
    var n: usize = 0;
    for (tester.ctx.nodes.items) |node| {
        if (node.content == .image) n += 1;
    }
    return n;
}

test "themed tree icons render as images; unmatched names and a switch back use glyphs" {
    const gpa = t.allocator;
    var cache = ui.SvgCache.init(gpa);
    defer cache.deinit();
    var dummy: u8 = 0;
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.workspace.status = .ready;
    shell.workspace.setEntries(&entries);
    shell.workspace.tree_root_name = "Project";
    shell.workspace.icons = .{
        .provider = .{ .ptr = &dummy, .file = Fake.file, .folder = Fake.folder, .chevron = Fake.chevron },
        .cache = &cache,
    };
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 900, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, shell_module.Shell.view);
    tester.frame(view);
    // Root and `src` folders; `notes.txt` falls back to the built-in glyph.
    try t.expectEqual(@as(usize, 2), images(&tester));
    try t.expect(!tester.has("src/main.zig"));
    try tester.click("src");
    try t.expectEqual(@as(usize, 3), images(&tester));
    const E = @import("autocode_settings_contract").editor;
    const settings = &shell.workspace.editor_settings.global;
    settings[@backingInt(E.Id.project_panel_file_icons)] = .{ .flag = false };
    tester.frame(view);
    try t.expectEqual(@as(usize, 2), images(&tester));
    settings[@backingInt(E.Id.project_panel_folder_indicator)] = .{ .choice = @backingInt(E.panels.FolderIndicator.chevron) };
    tester.frame(view);
    try t.expectEqual(@as(usize, 0), images(&tester));
    settings[@backingInt(E.Id.project_panel_file_icons)] = null;
    settings[@backingInt(E.Id.project_panel_folder_indicator)] = null;
    tester.frame(view);

    try tester.click("src");
    try t.expect(!tester.has("src/main.zig"));
    shell.workspace.selection = "src/main.zig";
    shell.revealWorkspace();
    tester.frame(view);
    try t.expectEqual(@as(usize, 3), images(&tester)); // Two folders and current file tab.
    tester.key(.p, .{ .ctrl = true });
    tester.typeText("main.zig");
    try t.expectEqual(@as(usize, 4), images(&tester)); // Same provider in the picker.
    tester.key(.escape, .{});
    shell.workspace.icons.provider = null;
    tester.frame(view);
    try t.expectEqual(@as(usize, 0), images(&tester));
    try t.expect(!shell.workspace.tree_state.expanded.contains("src"));
    try t.expect(!(try tester.node("src/main.zig")).interactive); // Only the document heading.
}
