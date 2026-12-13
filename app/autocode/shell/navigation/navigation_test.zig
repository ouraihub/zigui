//! Tests of the user-facing workbench navigation, without a native window.
const std = @import("std");
const ui = @import("zigui_ui");
const Shell = @import("../root.zig").Shell;
const Entry = @import("autocode_project_contract").Entry;
const t = std.testing;
const ctrl: ui.input.Mods = .{ .ctrl = true };
const alt: ui.input.Mods = .{ .alt = true };
const Workspace = @import("../root.zig").Workspace;
const entries: []const Entry = &.{
    .{ .id = "", .relative_path = "", .name = "", .kind = .directory, .parent = null, .depth = 0 },
    .{ .id = "a", .relative_path = "a", .name = "a", .kind = .directory, .parent = 0, .depth = 1 },
    .{ .id = "a/main.zig", .relative_path = "a/main.zig", .name = "main.zig", .kind = .file, .parent = 1, .depth = 2 },
    .{ .id = "b", .relative_path = "b", .name = "b", .kind = .directory, .parent = 0, .depth = 1 },
    .{ .id = "b/main.zig", .relative_path = "b/main.zig", .name = "main.zig", .kind = .file, .parent = 3, .depth = 2 },
};

test "file picker searches collapsed folders and cancels without navigating" {
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.workspace.status = .ready;
    app.workspace.setEntries(entries);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, Shell.view));
    try t.expect(!tester.has("a/main.zig"));
    try tester.click("a");
    try tester.click("a");
    try t.expect(!tester.has("a/main.zig"));
    const focus = tester.ctx.focus;
    tester.key(.p, ctrl);
    tester.typeText("MAIN.ZIG");
    try t.expect((try tester.node("a/main.zig")).semantic.button.selected.?);
    tester.key(.down, .{});
    try t.expect(app.workspace.open_request == null);
    tester.key(.escape, .{});
    try t.expectEqual(focus, tester.ctx.focus);
    try t.expect(app.workspace.open_request == null and !tester.has("a/main.zig"));
    tester.key(.e, ctrl);
    tester.typeText("A\\main");
    tester.key(.enter, .{});
    try t.expectEqualStrings("a/main.zig", app.workspace.open_request.?);
    try t.expect(!tester.has("a/main.zig"));
}

test "palette omits unavailable actions and dispatches real commands" {
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, Shell.view));
    tester.key(.f1, .{});
    tester.typeText("go to file");
    try tester.expectText("No matches.");
    tester.key(.escape, .{});
    tester.key(.p, .{ .ctrl = true, .shift = true });
    tester.typeText("extensions");
    tester.key(.enter, .{});
    try t.expectEqual(@import("../root.zig").Tab.extensions, app.active_tab);
    tester.key(.left, alt);
    try t.expectEqual(@import("../root.zig").Tab.overview, app.active_tab);
    tester.key(.right, alt);
    try t.expectEqual(@import("../root.zig").Tab.extensions, app.active_tab);
    tester.key(.f1, .{});
    tester.typeText("project panel");
    tester.key(.enter, .{});
    try t.expectEqual(@import("../root.zig").Tab.extensions, app.active_tab);
    try t.expect((try tester.node("Explorer")).semantic.button.selected.?);
}

test "document shortcuts select the correct read-only navigation mode" {
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.workspace.status = .ready;
    app.workspace.selection = "note.txt";
    app.workspace.preview = .{ .lines = &.{ "first", "界match" } };
    app.revealWorkspace();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, Shell.view));
    tester.key(.f, ctrl);
    tester.typeText("match");
    try tester.expectText("Match 1 of 1 · Line 2, column 2");
    tester.key(.escape, .{});
    tester.key(.g, ctrl);
    tester.typeText("1:2");
    tester.key(.enter, .{});
    try t.expect(!app.document_nav.open);
    try t.expectEqual(@as(usize, 0), app.workspace.navigation.?.line);
    try t.expectEqual(@as(usize, 1), app.workspace.navigation.?.start);
}

test "reveal expands only selected file ancestors and focuses its virtual row" {
    const target = "src/nested/main.zig";
    var tree_entries: [69]Entry = undefined;
    tree_entries[0] = .{ .id = "", .name = "root", .relative_path = "", .kind = .directory, .parent = null, .depth = 0 };
    tree_entries[1] = .{ .id = "docs", .name = "docs", .relative_path = "docs", .kind = .directory, .parent = 0, .depth = 1 };
    tree_entries[2] = .{ .id = "docs/readme", .name = "readme", .relative_path = "docs/readme", .kind = .file, .parent = 1, .depth = 2 };
    var names: [63][16]u8 = undefined;
    for (tree_entries[3..66], &names, 0..) |*entry, *buf, i| {
        const name = try std.fmt.bufPrint(buf, "filler-{d}", .{i});
        entry.* = .{ .id = name, .name = name, .relative_path = name, .kind = .file, .parent = 0, .depth = 1 };
    }
    tree_entries[66] = .{ .id = "src", .name = "src", .relative_path = "src", .kind = .directory, .parent = 0, .depth = 1 };
    tree_entries[67] = .{ .id = "src/nested", .name = "nested", .relative_path = "src/nested", .kind = .directory, .parent = 66, .depth = 2 };
    tree_entries[68] = .{ .id = target, .name = "main.zig", .relative_path = target, .kind = .file, .parent = 67, .depth = 3 };

    const Model = struct {
        space: Workspace = .{ .status = .ready },
        height: f32 = 150,
        fn draw(model: *@This(), c: *ui.Context) void {
            model.space.tree(c, .en, model.height);
        }
    };
    var model: Model = .{};
    const space = &model.space;
    defer space.deinit(t.allocator);
    space.setEntries(&tree_entries);
    const E = @import("autocode_settings_contract").editor;
    space.editor_settings.global[@backingInt(E.Id.project_panel_sort_mode)] = .{ .choice = @backingInt(E.panels.ProjectSortMode.files_first) };
    try t.expect(!space.canRevealSelection());
    space.selection = "src";
    try t.expect(!space.revealSelection(t.allocator));
    space.selection = target;

    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 400, .h = 250 } });
    defer tester.deinit();
    const view = ui.View.init(&model, Model.draw);
    tester.frame(view);
    try t.expect(!tester.has(target));
    try t.expect(space.canRevealSelection());
    try t.expect(space.revealSelection(t.allocator));
    try t.expectEqual(@as(u32, 2), space.tree_state.expanded.count());
    try t.expect(!space.tree_state.expanded.contains("docs"));

    model.height = 0;
    tester.frame(view);
    try t.expect(space.tree_state.pending != null);
    space.setEntries(&tree_entries);
    try t.expect(space.tree_state.pending != null);
    model.height = 150;
    tester.frame(view);
    try t.expectEqual((try tester.node(target)).id, tester.ctx.focus);
    try t.expect(space.tree_state.pending == null and space.open_request == null);
    try t.expectEqualStrings(target, space.selection.?);

    try t.expect(space.revealSelection(t.allocator));
    space.setEntries(tree_entries[0..68]);
    try t.expect(space.tree_state.pending == null and !space.canRevealSelection());
    space.setEntries(&tree_entries);
    try t.expect(space.revealSelection(t.allocator));
    space.clearProject(t.allocator);
    try t.expect(space.tree_state.pending == null and !space.canRevealSelection());
}

test "file menu copies only the relative path and reveal focuses the tree" {
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.workspace.status = .ready;
    app.workspace.setEntries(entries);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    const view = ui.View.init(&app, Shell.view);
    tester.frame(view);
    try tester.click("a");
    try tester.click("b");
    try tester.click("a");
    try tester.click("b");
    app.workspace.selection = "b/main.zig";
    app.revealWorkspace();
    tester.frame(view);
    tester.key(.f1, .{});
    tester.typeText("reveal current file");
    tester.key(.enter, .{});
    const target = try tester.node("b/main.zig");
    try t.expect(target.interactive);
    try t.expectEqual(target.id, tester.ctx.focus);
    try t.expect(!tester.has("a/main.zig"));
    try t.expect(app.workspace.open_request == null);
    tester.key(.f10, .{});
    tester.key(.right, .{});
    try tester.click("Copy Relative Path");
    try t.expectEqualStrings("b/main.zig", tester.clip.text.?);
}

test "malformed file positions cannot open an otherwise matching file" {
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.workspace.status = .ready;
    app.workspace.setEntries(entries);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, Shell.view));
    tester.key(.p, ctrl);
    tester.typeText("a/main.zig:0:2");
    tester.key(.enter, .{});
    try t.expect(app.navigation.open and app.workspace.open_request == null);
    tester.key(.a, ctrl);
    tester.typeText("a/main.zig:42");
    tester.key(.enter, .{});
    try t.expectEqualStrings("a/main.zig", app.workspace.open_request.?);
    try t.expectEqual(@as(usize, 41), app.preview_position.?.line);
    try t.expectEqual(@as(usize, 0), app.preview_position.?.column);
}

test "search excerpt double-click selects or opens according to preferences" {
    const E = @import("autocode_settings_contract").editor;
    const Result = @import("autocode_project_contract").SearchResult;
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.workspace.status = .ready;
    app.navigation.openFor(.project);
    app.navigation.query = .init(t.allocator);
    try app.navigation.query.?.setText("needle");
    app.navigation.search_revision = app.navigation.query.?.revision;
    const hits: []const Result.Hit = &.{
        .{ .path = "a.zig", .line = 0, .excerpt = "needle one" },
        .{ .path = "b.zig", .line = 4, .excerpt = "needle two", .context = "before\nneedle two\nafter", .context_before = 1 },
    };
    app.navigation.search = .{ .result = .{ .arena = .init(t.allocator), .hits = hits } };
    app.workspace.editor_settings.global[@backingInt(E.Id.excerpt_context_lines)] = .{ .number = 0 };
    app.workspace.editor_settings.global[@backingInt(E.Id.expand_excerpt_lines)] = .{ .number = 1 };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    const view = ui.View.init(&app, Shell.view);
    tester.frame(view);
    try t.expect(!tester.has("before"));
    try tester.click("Expand context");
    try tester.expectText("before");
    try tester.click("Collapse context");
    try t.expect(!tester.has("before"));
    const p = (try tester.find("b.zig:5")).center();
    try tester.click("b.zig:5");
    for ([_]E.DoubleClick{ .select, .open }) |mode| {
        app.workspace.editor_settings.global[@backingInt(E.Id.double_click_in_multibuffer)] = .{ .choice = @backingInt(mode) };
        tester.ctx.input.pointer = p;
        tester.ctx.input.pointer_down = true;
        tester.ctx.input.pressed = true;
        tester.frame(view);
        tester.ctx.input.pointer_down = false;
        tester.ctx.input.released = true;
        tester.ctx.input.double_click = true;
        tester.frame(view);
        if (mode == .select) {
            try t.expectEqual(@as(usize, 1), app.navigation.selected);
            try t.expect(app.navigation.open and app.navigation.picked_hit == null);
        }
    }
    try t.expect(!app.navigation.open);
    try t.expectEqualStrings("b.zig", app.navigation.picked_hit.?.path);
}
