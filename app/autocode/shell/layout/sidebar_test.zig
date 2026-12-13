//! Workbench navigation and dock interaction tests with isolated view state.
const std = @import("std");
const ui = @import("zigui_ui");
const shell_module = @import("../root.zig");
const Shell = shell_module.Shell;
const t = std.testing;

const entries = [_]@import("autocode_project_contract").Entry{
    .{ .id = "", .name = "", .relative_path = "", .kind = .directory, .parent = null, .depth = 0 },
    .{
        .id = "src",
        .name = "src",
        .relative_path = "src",
        .kind = .directory,
        .parent = 0,
        .depth = 1,
    },
    .{
        .id = "src/a",
        .name = "a",
        .relative_path = "src/a",
        .kind = .file,
        .parent = 1,
        .depth = 2,
    },
};

fn expectFocus(tester: *ui.Tester, label: []const u8) !void {
    try t.expectEqual((try tester.node(label)).id, tester.ctx.focus);
}

fn expectSelected(tester: *ui.Tester, label: []const u8, selected: bool) !void {
    try t.expectEqual(@as(?bool, selected), (try tester.node(label)).semantic.button.selected);
}

test "rail switches views without navigating; choosing a file or conversation navigates" {
    const gpa = t.allocator;
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{};
    var cache = ui.SvgCache.init(gpa);
    defer cache.deinit();
    var shell: Shell = .{ .locale = .en, .activity_icons = &cache };
    defer shell.deinit(gpa);
    shell.showConversationWorkspace(&chat, &terminal);
    shell.workspace.status = .ready;
    shell.workspace.tree_root_name = "Example project";
    shell.workspace.setEntries(&entries);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1040, .h = 680 }, .scale = 1.5 });
    defer tester.deinit();
    const view = ui.View.init(&shell, Shell.view);
    tester.frame(view);
    // Check the buttons render distinct nonempty device-pixel images, not fallback canvases.
    var icon_hashes: [3]u64 = undefined;
    for ([_][]const u8{ "Explorer", "Chat", "Manage" }, 0..) |label, i| {
        const button = try tester.node(label);
        const icon = tester.ctx.node(button.first_child).content;
        try t.expect(icon == .image);
        const image = icon.image;
        const scaled = @ceil(tester.ctx.theme.controls.icon_size * tester.ctx.scale);
        try t.expectEqual(@as(u32, @intFromFloat(scaled)), image.w);
        try t.expect(std.mem.indexOfNone(u32, image.pixels, &.{0}) != null);
        icon_hashes[i] = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(image.pixels));
        try t.expect(std.mem.indexOfScalar(u64, icon_hashes[0..i], icon_hashes[i]) == null);
    }
    try tester.click("Terminal");

    try tester.click("Write a message…");
    tester.typeText("draft survives");
    try tester.click("Resize left pane");
    tester.key(.right, .{});
    const divider = try tester.find("Resize left pane");
    const terminal_bounds = try tester.find("Terminal panel");

    try tester.click("Explorer");
    try t.expect(tester.ctx.focusWithin((try tester.node("Files")).id));
    try expectFocus(&tester, "Example project");
    try expectSelected(&tester, "Explorer", true);
    try expectSelected(&tester, "New conversation 1", true);
    try t.expect(!tester.has("Workspace"));
    try t.expectEqual(terminal_bounds, try tester.find("Terminal panel"));
    try t.expect(!tester.has("src/a"));
    try tester.click("src");
    try t.expect(tester.has("src/a"));
    try tester.click("src");
    try t.expect(!tester.has("src/a"));
    try t.expect(shell.workspace.open_request == null);

    try tester.click("Chat");
    try expectFocus(&tester, "Search conversations…");
    try tester.click("Chat");
    try t.expect(!tester.has("Resize left pane"));
    try expectFocus(&tester, "Write a message…");
    const composer = try tester.node("Write a message…");
    try t.expectEqualStrings("draft survives", composer.semantic.textbox.value.?);

    // Activate the rail with Tab + Enter, not a click or a direct focus assignment.
    try focusViaTab(&tester, "Explorer");
    tester.key(.enter, .{});
    try expectSelected(&tester, "Explorer", true);
    try expectSelected(&tester, "New conversation 1", true);
    try t.expectEqual(divider, try tester.find("Resize left pane"));
    try t.expect(!tester.has("src/a"));
    try tester.click("src");
    try tester.click("src/a");
    try t.expectEqualStrings("src/a", shell.workspace.open_request.?);

    // Supply the preview as the host does after consuming the file-open intent.
    shell.workspace.open_request = null;
    shell.workspace.selection = "src/a";
    shell.workspace.preview = .{ .lines = &.{"const n = 7;"} };
    shell.revealWorkspace();
    tester.frame(view);
    try tester.expectText("const n = 7;");
    try expectFocus(&tester, "a");
    try tester.click("Chat");
    try expectSelected(&tester, "a", true);
    try tester.click("Conversations: New conversation 1");
    try expectSelected(&tester, "New conversation 1", true);
    try expectFocus(&tester, "Write a message…");
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}

fn focusViaTab(tester: *ui.Tester, name: []const u8) !void {
    const target = (try tester.node(name)).id;
    for (0..tester.ctx.focus_order.items.len) |_| {
        if (tester.ctx.focus == target) return;
        tester.key(.tab, .{});
    }
    try expectFocus(tester, name);
}

test "project focus shortcut leaves the dock open on return and does not interrupt preedit" {
    const gpa = t.allocator;
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{};
    var shell: Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, Shell.view));
    try tester.click("Write a message…");
    const mods: ui.input.Mods = .{ .ctrl = true, .shift = true };
    tester.ctx.input.preedit = .{ .owner = tester.ctx.focus, .text = "ni", .caret = 2 };
    tester.key(.e, mods);
    try expectFocus(&tester, "Write a message…");
    try expectSelected(&tester, "Chat", true);
    tester.ctx.input.preedit = null;
    tester.key(.e, mods);
    try expectFocus(&tester, "Files");
    try expectSelected(&tester, "New conversation 1", true);
    tester.key(.e, mods);
    try expectFocus(&tester, "Write a message…");
    try expectSelected(&tester, "Explorer", true);
    try tester.click("Explorer");
    try t.expect(!tester.has("Files"));
    tester.key(.e, mods);
    try expectFocus(&tester, "Files");
}

test "translated workbench fields retain focus and edit in place" {
    const gpa = t.allocator;
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{};
    var shell: Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, Shell.view);
    tester.frame(view);

    for ([_][2][]const u8{
        .{ "Search conversations…", "搜索会话…" },
        .{ "Write a message…", "输入消息…" },
    }) |names| {
        try tester.click(names[0]);
        tester.typeText("abc");
        tester.key(.left, .{});
        tester.key(.left, .{ .shift = true });
        const id = (try tester.node(names[0])).id;
        shell.locale = .zh_cn;
        tester.frame(view);
        try t.expectEqual(id, (try tester.node(names[1])).id);
        try expectFocus(&tester, names[1]);
        tester.typeText("中");
        try t.expectEqualStrings("a中c", (try tester.node(names[1])).semantic.textbox.value.?);
        shell.locale = .en;
        tester.frame(view);
    }
}

test "bottom dock stays inside the center column" {
    var shell: Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, Shell.view));
    const before = try tester.find("Files");
    try tester.click("Output");
    const left = try tester.find("Files");
    const bottom = try tester.find("Workspace output");
    try t.expectEqual(before, left);
    try t.expect(bottom.x >= left.x + left.w);
    try t.expectEqual(left.y + left.h, bottom.y + bottom.h);
}

test "terminal opens on demand, focuses commands and hides without losing the session" {
    const gpa = t.allocator;
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{};
    var shell: Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1531, .h = 1000 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, Shell.view);
    tester.frame(view);
    try t.expect(!tester.has("Terminal panel"));
    try t.expectEqual(.idle, terminal.status);
    try tester.click("Terminal");
    try tester.expectText("Starting terminal…");
    try t.expect(!tester.has("Restart terminal"));
    terminal.status = .failed;
    tester.frame(view);
    try tester.expectText("Could not start the local terminal.");
    try tester.click("Restart terminal");
    try tester.expectText("Starting terminal…");
    terminal.status = .running;
    const cells = [_]@import("autocode_terminal_contract").Cell{.{ .chars = .{ '>', 0, 0, 0, 0, 0 } }};
    terminal.screen = .{ .size = .{ .cols = 1, .rows = 1 }, .cells = &cells };
    tester.frame(view);
    try expectFocus(&tester, "Terminal screen");
    tester.typeText("kept input");
    const left = try tester.find("Resize left pane");
    const bottom = try tester.find("Terminal panel");
    try t.expectEqual(left.x + left.w, bottom.x);
    try t.expectEqual(left.y + left.h, bottom.y + bottom.h);
    try tester.click("Hide terminal panel");
    try t.expect(!tester.has("Terminal panel"));
    try t.expectEqual(left, try tester.find("Resize left pane"));
    try expectFocus(&tester, "Write a message…");
    try tester.click("Terminal");
    try expectFocus(&tester, "Terminal screen");
    try t.expectEqual(@as(u21, '>'), terminal.screen.cells[0].chars[0]);
    try t.expectEqualStrings("kept input", terminal.requests[0].send.text);
    try t.expectEqual(.running, terminal.status);
    try tester.click("Terminal");
    try t.expect(!tester.has("Terminal panel"));
}

test "terminal docking preserves independent panes and live resize preferences" {
    const gpa = t.allocator;
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{ .status = .running };
    var shell: Shell = .{ .locale = .en, .right = .{ .extent = 248 } };
    defer shell.deinit(gpa);
    shell.showConversationWorkspace(&chat, &terminal);
    shell.showProjectSidebar();
    var prefs = terminal.prefs;
    prefs.dock = .left;
    prefs.default_width = 300;
    prefs.default_height = 200;
    shell.setTerminalPreferences(prefs);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1440, .h = 800 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, Shell.view);
    tester.frame(view);
    const files = try tester.find("Files");
    const session = try tester.find("Session");
    try tester.click("Terminal");
    try expectFocus(&tester, "Terminal screen");
    const left = try tester.find("Terminal panel");
    try t.expect(left.x >= files.x + files.w);
    try t.expectEqual(@as(f32, 300), left.w);
    try t.expectEqual(files.h, left.h);
    const side_rows = terminal.size.rows;
    try tester.click("Resize left terminal");
    tester.key(.right, .{});
    const resized = try tester.find("Terminal panel");
    try t.expectEqual(@as(f32, 316), resized.w);
    try tester.click("Hide terminal panel");
    try t.expect(!tester.has("Terminal panel"));
    try expectFocus(&tester, "Write a message…");
    try tester.click("Terminal");
    try t.expectEqual(resized, try tester.find("Terminal panel"));
    try expectFocus(&tester, "Terminal screen");

    prefs.dock = .bottom;
    shell.setTerminalPreferences(prefs);
    tester.frame(view);
    try expectFocus(&tester, "Terminal screen");
    const bottom = try tester.find("Terminal panel");
    try t.expectEqual(@as(f32, 200), bottom.h);
    try t.expectEqual(files.y + files.h, bottom.y + bottom.h);
    try t.expect(terminal.size.rows < side_rows);
    try tester.click("Resize bottom terminal");
    tester.key(.up, .{});
    try t.expectEqual(@as(f32, 216), (try tester.find("Terminal panel")).h);

    prefs.dock = .right;
    prefs.default_height = 245;
    shell.setTerminalPreferences(prefs);
    tester.frame(view);
    const right = try tester.find("Terminal panel");
    try t.expect(right.x > left.x);
    try t.expect(right.x + right.w <= session.x);
    try t.expectEqual(@as(f32, 300), right.w);
    try t.expectEqual(files, try tester.find("Files"));
    try t.expectEqual(session, try tester.find("Session"));
    try tester.click("Resize right terminal");
    tester.key(.left, .{});
    try t.expectEqual(@as(f32, 316), (try tester.find("Terminal panel")).w);

    prefs.dock = .left;
    shell.setTerminalPreferences(prefs);
    tester.frame(view);
    try t.expectEqual(resized, try tester.find("Terminal panel"));
    tester.ctx.size.w = 480;
    tester.frame(view);
    const constrained = try tester.find("Terminal panel");
    try t.expect(constrained.w >= 112 and constrained.w < resized.w);
    try t.expect(constrained.x + constrained.w + 240 <= tester.ctx.size.w);
    tester.ctx.size = .{ .w = 320, .h = 220 };
    tester.frame(view);
    try t.expect(!tester.has("Terminal panel"));
    try t.expect(shell.terminalOpen());
    tester.ctx.size = .{ .w = 1440, .h = 800 };
    tester.frame(view);
    try t.expectEqual(resized, try tester.find("Terminal panel"));
    prefs.dock = .right;
    shell.setTerminalPreferences(prefs);
    tester.frame(view);
    try t.expectEqual(@as(f32, 316), (try tester.find("Terminal panel")).w);
    prefs.dock = .left;

    prefs.default_width = 330;
    shell.setTerminalPreferences(prefs);
    tester.frame(view);
    try t.expectEqual(@as(f32, 330), (try tester.find("Terminal panel")).w);
    prefs.dock = .right;
    shell.setTerminalPreferences(prefs);
    tester.frame(view);
    try t.expectEqual(@as(f32, 330), (try tester.find("Terminal panel")).w);
    prefs.dock = .bottom;
    shell.setTerminalPreferences(prefs);
    tester.frame(view);
    try t.expectEqual(@as(f32, 245), (try tester.find("Terminal panel")).h);
    try t.expectEqual(.running, terminal.status);
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}

test "Markdown source and preview preserve document selection" {
    const gpa = t.allocator;
    const source = "# Notes\n\nSee [guide](https://example.test).\n\n```\nconst n = 7;\n```";
    var doc = @import("zigui_markdown").Document.init(gpa);
    defer doc.deinit();
    try doc.replace(source);
    var shell: Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.workspace.status = .ready;
    shell.workspace.selection = "notes.md";
    shell.workspace.preview = .{ .lines = &.{"# Notes"} };
    shell.workspace.markdown_doc = &doc;
    shell.revealWorkspace();
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, Shell.view));
    try tester.expectText("Notes");
    try tester.expectText("See guide.");
    try tester.expectText("const n = 7;");
    try tester.click("Source");
    try tester.expectText("# Notes");
    try tester.click("Preview");
    try tester.expectText("Notes");
    try t.expectEqualStrings("notes.md", shell.workspace.selection.?);
}

test "workbench switches tabs and restores a dock without dropping the active tab" {
    var shell: Shell = .{};
    defer shell.deinit(std.testing.allocator);
    var tester = try ui.Tester.init(std.testing.allocator, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, Shell.view));
    try tester.click("工作区");
    try t.expectEqual(shell_module.Tab.workspace, shell.active_tab);
    const id = (try tester.node("工作区")).id;
    try tester.click("资源管理器");
    try std.testing.expect(!tester.has("调整左侧面板"));
    try std.testing.expectEqual(id, (try tester.node("工作区")).id);
    try tester.click("资源管理器");
    try std.testing.expect(tester.has("调整左侧面板"));
    try tester.click("关闭工作区标签");
    try std.testing.expect(!tester.has("工作区"));
    try tester.expectText("Autocode 工作台");
    try tester.click("打开工作区标签");
    try t.expectEqual(shell_module.Tab.workspace, shell.active_tab);
}

test "workbench dock splitters drag and accept arrow keys" {
    var shell: Shell = .{ .right = .{ .extent = 248 }, .bottom = .{ .extent = 224 } };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, Shell.view);
    tester.frame(view);
    inline for (.{
        .{ "调整左侧面板", 20, 0, .left },
        .{ "调整右侧面板", -20, 0, .right },
        .{ "调整底部面板", 0, -20, .down },
    }) |case| {
        const panel = switch (case[3]) {
            .left => &shell.left.panel,
            .right => &shell.right,
            else => &shell.bottom,
        };
        const start = (try tester.find(case[0])).center();
        const before = panel.extent;
        tester.ctx.input.pointer = start;
        tester.ctx.input.pointer_down = true;
        tester.ctx.input.pressed = true;
        tester.frame(view);
        tester.moveTo(.{ .x = start.x + case[1], .y = start.y + case[2] });
        tester.ctx.input.pointer_down = false;
        tester.ctx.input.released = true;
        tester.frame(view);
        try t.expectEqual(before + 20, panel.extent);
        tester.key(case[3], .{});
        try t.expectEqual(before + 4, panel.extent);
    }
}

test "configured search and debugger docks preserve the central document" {
    const E = @import("autocode_settings_contract").editor;
    var app: Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.workspace.status = .ready;
    app.workspace.editor_settings.global[@backingInt(E.Id.search_panel_dock)] = .{ .choice = 1 };
    app.workspace.editor_settings.global[@backingInt(E.Id.debugger_dock)] = .{ .choice = 2 };
    app.revealWorkspace();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1000, .h = 700 } });
    defer tester.deinit();
    const view = ui.View.init(&app, Shell.view);
    tester.frame(view);
    try tester.click("Search Panel");
    const search = try tester.find(app.locale.text(.project_query));
    const document = try tester.find("Document pane");
    try t.expect(search.x >= document.x + document.w);
    try tester.click("Debugger Panel");
    const debugger = try tester.find("New Debug Session");
    const shortened = try tester.find("Document pane");
    try t.expect(debugger.y >= shortened.y + shortened.h);
    try t.expect(app.searchPanelOpen() == false and app.workspace_open);
}

test "debugger panel puts the bottom terminal beneath its side dock" {
    var terminal: shell_module.TerminalPane = .{};
    var app: Shell = .{ .locale = .en, .terminal = &terminal, .terminal_open = true, .active_tab = .workspace };
    defer app.deinit(t.allocator);
    app.toggleSidebar(.debugger);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1000, .h = 700 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, Shell.view));
    const tabs = try tester.find("Stack Frames");
    const term = try tester.find(app.locale.text(.terminal_pane));
    const center = try tester.find("Document pane");
    try t.expect(term.contains(.{ .x = tabs.center().x, .y = term.center().y }));
    try t.expect(term.y > (try tester.find("Console")).y and term.x + term.w <= center.x);
}
