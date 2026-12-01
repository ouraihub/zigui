//! Exercise the real virtual tree and snapshot transitions without touching disk.
const std = @import("std");
const ui = @import("zigui_ui");
const Entry = @import("autocode_project_contract").Entry;
const E = @import("autocode_settings_contract").editor;
const P = E.panels;
const Workspace = @import("workspace.zig").Workspace;
const t = std.testing;

const Model = struct {
    space: Workspace = .{ .status = .ready },
    height: f32 = 140,

    fn draw(self: *Model, c: *ui.Context) void {
        _ = ui.button(c, "Editor focus", .{});
        self.space.tree(c, .en, self.height);
    }

    fn set(self: *Model, id: E.Id, value: E.Value) void {
        self.space.editor_settings.global[@backingInt(id)] = value;
    }
};

fn entry(id: []const u8, kind: @FieldType(Entry, "kind"), parent: ?u32, depth: u16) Entry {
    const name_at = if (std.mem.lastIndexOfScalar(u8, id, '/')) |slash| slash + 1 else 0;
    return .{ .id = id, .relative_path = id, .kind = kind, .parent = parent, .depth = depth, .name = id[name_at..] };
}

fn click(tester: *ui.Tester, name: []const u8, double: bool) !void {
    const input = &tester.ctx.input;
    input.pointer = (try tester.find(name)).intersect(try tester.find("workspace-tree")).center();
    input.pointer_down = true;
    input.pressed = true;
    tester.frame(tester.view.?);
    input.pointer_down = false;
    input.released = true;
    input.double_click = double;
    tester.frame(tester.view.?);
}

fn above(tester: *ui.Tester, first: []const u8, second: []const u8) !void {
    try t.expect((try tester.find(first)).y < (try tester.find(second)).y);
}

fn namedCount(tester: *const ui.Tester, name: []const u8) usize {
    var count: usize = 0;
    for (tester.ctx.nodes.items) |n| {
        if (n.name) |label| if (std.mem.eql(u8, label, name)) {
            count += 1;
        };
    }
    return count;
}

test "project panel projects filters and compaction without changing the indexed snapshot" {
    var rows = [_]Entry{
        entry("", .directory, null, 0),
        entry("src", .directory, 0, 1),
        entry("src/code", .directory, 1, 2),
        entry("src/code/main.zig", .file, 2, 3),
        entry(".cache", .directory, 0, 1),
        entry(".cache/item", .file, 4, 2),
        entry("build", .directory, 0, 1),
        entry("build/output.txt", .file, 6, 2),
        entry(".gitignore", .file, 0, 1),
        entry("generated.bin", .file, 0, 1),
    };
    rows[6].ignored = true;
    var model: Model = .{ .height = 300 };
    defer model.space.deinit(t.allocator);
    model.space.tree_root_name = "Example root";
    model.space.setEntries(&rows);
    const view = ui.View.init(&model, Model.draw);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 420, .h = 400 } });
    defer tester.deinit();
    tester.frame(view);
    try tester.expectText("Example root");
    try tester.expectText("src/code");
    try t.expect(!tester.has("src/code/main.zig"));
    try tester.click("src/code");
    try tester.expectText("src/code/main.zig");
    try tester.click("Example root");
    try t.expect(!tester.has("src/code"));

    model.set(.project_panel_hide_root, .{ .flag = true });
    model.set(.project_panel_hide_gitignore, .{ .flag = true });
    model.set(.project_panel_hide_hidden, .{ .flag = true });
    tester.frame(view);
    try t.expect(!tester.has("Example root") and !tester.has(".cache") and !tester.has(".gitignore"));
    try t.expect(!tester.has("build"));
    try tester.expectText("src/code");
    model.set(.hidden_files, .{ .names = &.{ "**/*.{bin,obj}", "**/.cache" } });
    tester.frame(view);
    try tester.expectText(".gitignore"); // This file is not itself gitignored.
    try t.expect(!tester.has("generated.bin") and !tester.has(".cache"));
    model.set(.project_panel_auto_fold_dirs, .{ .flag = false });
    tester.frame(view);
    try t.expect(!tester.has("src/code"));
    try tester.click("src");
    try tester.expectText("src/code/main.zig");
    try t.expectEqual(@as(usize, 10), model.space.entries.len);
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}

test "project tree sorts siblings and respects mouse and keyboard open modes" {
    const rows = [_]Entry{
        entry("", .directory, null, 0),
        entry("z-dir", .directory, 0, 1),
        entry("number10.zig", .file, 0, 1),
        entry("number2.zig", .file, 0, 1),
        entry("Alpha.zig", .file, 0, 1),
        entry("alpha.zig", .file, 0, 1),
    };
    // Windows can distinguish these case variants in case-sensitive directories.
    var model: Model = .{ .height = 300 };
    defer model.space.deinit(t.allocator);
    model.space.setEntries(&rows);
    model.set(.project_panel_hide_root, .{ .flag = true });
    model.set(.project_panel_open_mode, .{ .choice = @backingInt(P.ProjectOpenMode.double_click) });
    const view = ui.View.init(&model, Model.draw);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 420, .h = 400 } });
    defer tester.deinit();
    tester.frame(view);
    try above(&tester, "z-dir", "alpha.zig");
    try above(&tester, "alpha.zig", "Alpha.zig");
    try above(&tester, "number2.zig", "number10.zig");
    try click(&tester, "number2.zig", false);
    try t.expect((try tester.node("number2.zig")).semantic.button.selected.?);
    try t.expect(model.space.open_request == null and model.space.selection == null);
    try click(&tester, "number2.zig", true);
    try t.expectEqualStrings("number2.zig", model.space.open_request.?);
    try t.expectEqual(.direct, model.space.open_source);
    model.space.open_request = null;
    try click(&tester, "alpha.zig", false);
    tester.key(.space, .{});
    try t.expectEqualStrings("alpha.zig", model.space.open_request.?);
    try t.expectEqual(.direct, model.space.open_source);

    model.set(.project_panel_sort_mode, .{ .choice = @backingInt(P.ProjectSortMode.files_first) });
    model.set(.project_panel_sort_order, .{ .choice = @backingInt(P.ProjectSortOrder.unicode) });
    tester.frame(view);
    try above(&tester, "number10.zig", "number2.zig");
    try above(&tester, "Alpha.zig", "alpha.zig");
    try above(&tester, "number2.zig", "z-dir");
    model.set(.project_panel_sort_mode, .{ .choice = @backingInt(P.ProjectSortMode.mixed) });
    model.set(.project_panel_sort_order, .{ .choice = @backingInt(P.ProjectSortOrder.upper) });
    tester.frame(view);
    try above(&tester, "Alpha.zig", "alpha.zig");
    model.set(.project_panel_sort_order, .{ .choice = @backingInt(P.ProjectSortOrder.lower) });
    model.set(.project_panel_open_mode, .{ .choice = @backingInt(P.ProjectOpenMode.single_click) });
    tester.frame(view);
    try above(&tester, "alpha.zig", "Alpha.zig");
    try click(&tester, "Alpha.zig", false);
    try t.expectEqualStrings("Alpha.zig", model.space.open_request.?);
    try t.expectEqual(.project_panel, model.space.open_source);
}

test "project auto-reveal scrolls a virtual row without stealing focus and ignores Git-ignored paths" {
    var rows: [40]Entry = undefined;
    rows[0] = entry("", .directory, null, 0);
    var names: [35][12]u8 = undefined;
    for (rows[1..36], &names, 0..) |*row, *buf, i| row.* = entry(try std.fmt.bufPrint(buf, "file{d}", .{i}), .file, 0, 1);
    rows[36] = entry("z-dir", .directory, 0, 1);
    rows[37] = entry("z-dir/nested", .directory, 36, 2);
    rows[38] = entry("z-dir/nested/target.zig", .file, 37, 3);
    rows[39] = entry("z-ignored", .file, 0, 1);
    rows[39].ignored = true;
    var model: Model = .{};
    defer model.space.deinit(t.allocator);
    model.space.setEntries(&rows);
    model.set(.project_panel_sort_mode, .{ .choice = @backingInt(P.ProjectSortMode.files_first) });
    const view = ui.View.init(&model, Model.draw);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 360, .h = 240 } });
    defer tester.deinit();
    tester.frame(view);
    try tester.click("Editor focus");
    const focused = tester.ctx.focus;
    const target = rows[38].id;
    try t.expect(!tester.has(target));
    model.space.selection = target;
    model.set(.project_panel_auto_reveal_entries, .{ .flag = false });
    try t.expect(!model.space.autoRevealSelection(t.allocator));
    model.set(.project_panel_auto_reveal_entries, .{ .flag = true });
    try t.expect(model.space.autoRevealSelection(t.allocator));
    tester.frame(view);
    try t.expect((try tester.node(target)).semantic.button.selected.?);
    try t.expectEqual(focused, tester.ctx.focus);
    try tester.scroll("workspace-tree", .{ .y = -2000 });
    try t.expect(!tester.has(target)); // Reveal is one-shot, not a scroll lock.
    model.space.selection = rows[39].id;
    try t.expect(!model.space.autoRevealSelection(t.allocator));
    try t.expect(model.space.canRevealSelection());
}

test "project panel spacing, indent guides, horizontal scroll, and tooltip delay respond to settings" {
    const long = "a-very-long-filename-that-does-not-fit-in-the-project-panel-width.zig";
    const rows = [_]Entry{ entry("", .directory, null, 0), entry("nested", .directory, 0, 1), entry(long, .file, 1, 2) };
    var model: Model = .{};
    defer model.space.deinit(t.allocator);
    model.space.setEntries(&rows);
    model.space.tree_root_name = "Tree root";
    const view = ui.View.init(&model, Model.draw);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 160, .h = 240 } });
    defer tester.deinit();
    tester.frame(view);
    try tester.click("nested");
    const child = try tester.node(long);
    try t.expect(tester.ctx.node((try tester.node("nested")).first_child).first_child < tester.ctx.nodes.items.len);
    const tree = try tester.node("workspace-tree");
    try tester.scroll("workspace-tree", .{ .x = 120 });
    try t.expect(tester.ctx.scrollOffset(tree.id).x > 0);
    const old_offset = tester.ctx.scrollOffset(tree.id).x;
    const thumb = (try tester.find("Horizontal scroll thumb")).center();
    tester.ctx.input.pointer = thumb;
    tester.ctx.input.pointer_down = true;
    tester.ctx.input.pressed = true;
    tester.frame(view);
    tester.ctx.input.pointer.x = 0;
    tester.ctx.input.pointer_down = false;
    tester.ctx.input.released = true;
    tester.frame(view);
    try t.expect(tester.ctx.scrollOffset(tree.id).x < old_offset);
    model.set(.project_panel_scrollbar_horizontal_scroll, .{ .flag = false });
    model.set(.project_panel_entry_spacing, .{ .choice = @backingInt(P.EntrySpacing.comfortable) });
    model.set(.project_panel_bold_folder_labels, .{ .flag = true });
    model.set(.project_panel_indent_size, .{ .number = 7 });
    model.set(.project_panel_indent_guides_show, .{ .choice = @backingInt(P.ShowIndentGuides.never) });
    model.set(.project_panel_title_tooltip_delay, .{ .choice = @backingInt(P.TitleTooltipDelay.custom) });
    model.set(.project_panel_title_tooltip_delay_ms, .{ .number = 50 });
    tester.frame(view);
    const truncated = try tester.node(long);
    try t.expectEqual(@as(f32, 0), tester.ctx.scrollOffset(tree.id).x);
    try t.expect(!tester.has("Horizontal scroll thumb"));
    try t.expect(truncated.rect.h > child.rect.h);
    const nested = try tester.node("nested");
    var bold = false;
    for (tester.ctx.nodes.items) |n| if (n.content == .text and std.mem.eql(u8, n.content.text.str, "nested")) {
        bold = n.content.text.style.weight == .bold;
    };
    try t.expect(bold);
    try t.expect(tester.ctx.node(nested.first_child).style.width.px < 7); // Smaller one-level indent box.
    try t.expect(tester.ctx.node(nested.first_child).first_child >= tester.ctx.nodes.items.len);
    tester.moveTo(.{ .x = 1, .y = 1 });
    tester.ctx.time_ms = 100;
    const point = truncated.rect.intersect(try tester.find("workspace-tree")).center();
    tester.moveTo(point);
    try t.expectEqual(@as(?u32, 50), tester.ctx.frame_after_ms);
    const names_before = namedCount(&tester, long);
    tester.ctx.time_ms = 151;
    tester.frame(view);
    try t.expectEqual(names_before + 1, namedCount(&tester, long));
    model.set(.project_panel_title_tooltip_delay, .{ .choice = @backingInt(P.TitleTooltipDelay.disabled) });
    tester.frame(view);
    try t.expectEqual(names_before, namedCount(&tester, long));
}

test "project panel sticks a compact parent above scrolled children and can turn it off" {
    var rows: [33]Entry = undefined;
    rows[0] = entry("", .directory, null, 0);
    rows[1] = entry("src", .directory, 0, 1);
    rows[2] = entry("src/code", .directory, 1, 2);
    var names: [30][24]u8 = undefined;
    for (rows[3..], &names, 0..) |*row, *buf, i| row.* = entry(try std.fmt.bufPrint(buf, "src/code/file{d}", .{i}), .file, 2, 3);
    var model: Model = .{ .height = 240 };
    defer model.space.deinit(t.allocator);
    model.space.setEntries(&rows);
    model.set(.project_panel_hide_root, .{ .flag = true });
    const view = ui.View.init(&model, Model.draw);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 360, .h = 320 } });
    defer tester.deinit();
    tester.frame(view);
    try tester.click("src/code");
    try tester.scroll("workspace-tree", .{ .y = 220 });
    const viewport = try tester.find("workspace-tree");
    try t.expect(tester.ctx.scrollOffset((try tester.node("workspace-tree")).id).y > 100);
    try t.expectApproxEqAbs(viewport.y, (try tester.find("src/code")).y, 0.5);
    model.set(.project_panel_sticky_scroll, .{ .flag = false });
    tester.frame(view);
    try t.expect(!tester.has("src/code"));
}

test "current file diagnostics and Git indicators respect the panel options and privacy" {
    const rows = [_]Entry{ entry("", .directory, null, 0), entry("file.zig", .file, 0, 1) };
    var model: Model = .{};
    defer model.space.deinit(t.allocator);
    model.space.setEntries(&rows);
    model.space.selection = "file.zig";
    model.space.git_markers = &.{.{ .line = 0, .kind = .modified }};
    model.space.lsp.diagnostic_lines = &.{.{ .line = 0, .severity = .warning }};
    model.set(.project_panel_diagnostic_badges, .{ .flag = true });
    model.set(.project_panel_git_status_indicator, .{ .flag = true });
    const view = ui.View.init(&model, Model.draw);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 360, .h = 240 } });
    defer tester.deinit();
    tester.frame(view);
    try tester.expectText("1");
    try tester.expectText("M");
    model.set(.project_panel_show_diagnostics, .{ .choice = @backingInt(P.ShowDiagnostics.errors) });
    tester.frame(view);
    try t.expect(!tester.has("1") and tester.has("M"));
    model.space.edit_private = true;
    tester.frame(view);
    try t.expect(!tester.has("M"));
}

test "project panel confirms trash and dispatches real drag drops" {
    const rows = [_]Entry{ entry("", .directory, null, 0), entry("folder", .directory, 0, 1), entry("file.txt", .file, 0, 1) };
    var model: Model = .{ .height = 230 };
    defer model.space.deinit(t.allocator);
    const actions = &model.space.tree_state.actions;
    actions.enabled = true;
    model.space.setEntries(&rows);
    const view = ui.View.init(&model, Model.draw);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 460, .h = 400 } });
    defer tester.deinit();
    tester.frame(view);
    try tester.click("file.txt");
    tester.key(.delete, .{});
    try t.expect(actions.open and actions.request == null);
    try tester.click("Cancel");
    try t.expect(!actions.open and actions.request == null);
    try tester.click("file.txt");
    tester.key(.delete, .{});
    try tester.click("Confirm Move to Trash");
    const input = &tester.ctx.input;
    try t.expect(actions.request != null);
    try t.expectEqual(.delete, actions.request.?.action);
    actions.request.?.deinit(t.allocator);
    actions.request = null;
    model.space.open_request = null;
    input.pointer = (try tester.find("file.txt")).center();
    input.pointer_down = true;
    input.pressed = true;
    tester.frame(view);
    input.pointer = (try tester.find("folder")).center();
    input.pointer_down = false;
    input.released = true;
    tester.frame(view);
    try t.expectEqual(.drop, actions.request.?.action);
    try t.expectEqualStrings("file.txt", actions.request.?.item.path);
    try t.expectEqualStrings("folder", actions.request.?.name);
    try t.expect(actions.request.?.moving and model.space.open_request == null);
}
