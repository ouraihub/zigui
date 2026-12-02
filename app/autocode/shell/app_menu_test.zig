//! End-to-end workbench menu tests using the same view as the native window.
const std = @import("std");
const ui = @import("zigui_ui");
const shell_module = @import("root.zig");
const settings = @import("autocode_settings_contract");
const t = std.testing;

fn expectFocus(tester: *ui.Tester, name: []const u8) !void {
    try t.expectEqual((try tester.node(name)).id, tester.ctx.focus);
}

test "application menu takes keyboard focus and dispatches only the chosen command" {
    const gpa = t.allocator;
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{};
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try tester.click("Write a message…");
    tester.typeText("keep draft");
    tester.ctx.input.preedit = .{ .owner = tester.ctx.focus, .text = "ni", .caret = 2 };
    tester.key(.f10, .{});
    try t.expect(!tester.has("Quit autocode"));
    tester.ctx.input.preedit = null;
    tester.key(.f10, .{});
    try expectFocus(&tester, "Settings…");
    tester.typeText("not draft text");
    tester.key(.right, .{});
    try expectFocus(&tester, "Open File…");
    tester.key(.right, .{});
    for (0..2) |_| tester.key(.right, .{});
    // View opens on Zoom In, as in Rust; the four zoom items precede the dock toggles.
    try expectFocus(&tester, "Zoom In");
    for (0..4) |_| tester.key(.down, .{});
    try expectFocus(&tester, "Toggle left sidebar");
    tester.key(.down, .{});
    try expectFocus(&tester, "Toggle terminal panel");
    tester.key(.enter, .{});
    try t.expect(!tester.has("Toggle terminal panel"));
    try tester.expectText("Starting terminal…");
    try expectFocus(&tester, "Write a message…");
    const composer = try tester.node("Write a message…");
    try t.expectEqualStrings("keep draft", composer.semantic.textbox.value.?);

    tester.key(.f10, .{});
    tester.key(.left, .{});
    tester.key(.left, .{});
    try expectFocus(&tester, "Minimize window");
    tester.key(.up, .{});
    try expectFocus(&tester, "Maximize / restore window");
    tester.key(.enter, .{});
    try t.expectEqual(@as(?ui.intent.Action, .toggle_maximize), tester.ctx.action);
    tester.key(.f10, .{});
    tester.key(.left, .{});
    tester.key(.left, .{});
    tester.key(.enter, .{});
    try t.expectEqual(@as(?ui.intent.Action, .minimize), tester.ctx.action);
    tester.key(.f10, .{});
    tester.key(.up, .{});
    tester.key(.enter, .{});
    try t.expectEqual(@as(?ui.intent.Action, .close), tester.ctx.action);
}

test "File menu and Ctrl+O queue the correct action without conflicting with IME" {
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 600 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    tester.key(.f10, .{});
    tester.key(.right, .{});
    const save = try tester.node("Save");
    try t.expect(save.semantic.button.disabled and !save.focusable);
    try tester.click("Save");
    try t.expect(shell.menu.open and shell.open_location == null);
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try t.expectEqual(@as(?shell_module.Shell.OpenKind, .folder), shell.open_location);
    shell.open_location = null;
    tester.ctx.input.preedit = .{ .owner = tester.ctx.focus, .text = "ni", .caret = 2 };
    tester.key(.o, .{ .ctrl = true });
    try t.expectEqual(null, shell.open_location);
    tester.ctx.input.preedit = null;
    tester.key(.o, .{ .ctrl = true });
    try t.expectEqual(@as(?shell_module.Shell.OpenKind, .file), shell.open_location);
    shell.open_location = null;
    tester.key(.k, .{ .ctrl = true });
    tester.key(.o, .{ .ctrl = true });
    try t.expectEqual(@as(?shell_module.Shell.OpenKind, .folder), shell.open_location);
}

test "Ctrl+= / Ctrl+- / Ctrl+0 and the View menu request session zoom" {
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, shell_module.Shell.view);
    tester.frame(view);
    const ctrl: ui.input.Mods = .{ .ctrl = true };
    const cases = [_]struct { char: u21, mods: ui.input.Mods, want: shell_module.SettingsZoom }{
        .{ .char = '=', .mods = ctrl, .want = .in },
        .{ .char = '=', .mods = .{ .ctrl = true, .shift = true }, .want = .in },
        .{ .char = '-', .mods = ctrl, .want = .out },
        .{ .char = '0', .mods = ctrl, .want = .reset },
    };
    for (cases) |case| {
        shell.preferences.requested = null;
        tester.ctx.input.pushKey(.{ .key = .character, .character = case.char, .mods = case.mods });
        tester.frame(view);
        try t.expectEqual(case.want, shell.preferences.requested.?.zoom);
    }
    shell.preferences.requested = null;
    try tester.click("Application menu");
    try tester.click("View");
    try tester.click("Reset All Zoom");
    try t.expectEqual(shell_module.SettingsZoom.reset_all, shell.preferences.requested.?.zoom);
}

test "pointer menus switch groups, dismiss without click-through and preserve workspace" {
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 320, .h = 480 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, shell_module.Shell.view);
    tester.frame(view);
    try tester.click("Workspace");
    try tester.click("Application menu");
    try expectFocus(&tester, "Settings…");
    tester.moveTo((try tester.find("View")).center());
    try expectFocus(&tester, "Zoom In");
    const panel = try tester.find("app-menu-popup");
    try t.expect(panel.x >= 0 and panel.x + panel.w <= tester.ctx.size.w);
    try t.expect(panel.y >= 0 and panel.y + panel.h <= tester.ctx.size.h);
    tester.key(.escape, .{});
    try expectFocus(&tester, "Workspace");
    try tester.click("Application menu");
    tester.clickAt(.{ .x = 310, .y = 470 });
    try t.expect(!shell.center.zoomed);
    try t.expect(!tester.has("Quit autocode"));
    try expectFocus(&tester, "Workspace");
    try t.expectEqual(@as(?bool, true), (try tester.node("Workspace")).semantic.button.selected);

    tester.ctx.size = .{ .w = 1040, .h = 680 };
    tester.frame(view);
    const left = try tester.find("Resize left pane");
    try tester.click("Application menu");
    try tester.click("View");
    try tester.click("Toggle left sidebar");
    try t.expect(!tester.has("Resize left pane"));
    try expectFocus(&tester, "Workspace");
    try tester.click("Application menu");
    try tester.click("View");
    try tester.click("Toggle left sidebar");
    try t.expectEqual(left, try tester.find("Resize left pane"));
    try t.expectEqual(@as(?bool, true), (try tester.node("Workspace")).semantic.button.selected);
}

test "system decoration keeps application menus without client caption controls" {
    var shell: shell_module.Shell = .{ .locale = .en, .native_caption = true };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 600 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try t.expect(!tester.has("Minimize") and !tester.has("Maximize") and !tester.has("Close"));
    try t.expectEqual(@as(usize, 0), tester.ctx.regions.items.len);
    try tester.click("Application menu");
    try tester.click("Settings…");
    try t.expect(shell.preferences.open);
}

test "client decoration places project, worktree and branch pickers beside the menu" {
    const E = settings.editor;
    var app: shell_module.Shell = .{ .locale = .en, .project_name = "layout-fixture", .git_worktree = "main", .git_branch = "release" };
    app.security.mode = .trusted;
    app.recent_projects = &.{"D:/other-project"};
    defer app.deinit(t.allocator);
    app.workspace.editor_settings.global[@backingInt(E.Id.title_bar_button_layout)] =
        .{ .text = "close:minimize,maximize" };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell_module.Shell.view);
    tester.frame(view);
    const menu_button = try tester.find("Application menu");
    const recent = try tester.find("Recent Projects");
    const worktree = try tester.find("Worktree");
    const slash = try tester.find("/");
    const branch = try tester.find("Local Branches");
    try t.expect(recent.x >= menu_button.x + menu_button.w);
    try t.expect(recent.x + recent.w <= worktree.x and worktree.x + worktree.w <= slash.x and slash.x + slash.w <= branch.x);
    for ([_][]const u8{ "layout-fixture", "main", "release" }) |name| {
        const text = (try tester.node(name)).content.text;
        try t.expectEqual(@as(usize, 1), text.lines.len);
        try t.expect(!text.lines[0].ellipsis);
    }
    try t.expect(!tester.has("Autocode  /  layout-fixture"));

    try tester.click("Recent Projects");
    const recent_popup = try tester.find(app.locale.text(.open_recent));
    try t.expectApproxEqAbs(recent.x, recent_popup.x, 0.5);
    tester.key(.enter, .{});
    try t.expectEqualStrings("D:/other-project", app.recent_request.?);

    try tester.click("Worktree");
    app.title_worktrees.entries = &.{
        .{ .name = "main", .path = "D:/layout-fixture" },
        .{ .name = "feature", .path = "D:/feature", .branch = "feature-branch" },
    };
    tester.frame(view);
    const tree_popup = try tester.find("Local Worktrees");
    try t.expectApproxEqAbs(worktree.x, tree_popup.x, 0.5);
    try tester.click("D:/feature");
    try t.expectEqualStrings("D:/feature", app.title_worktrees.picked.?);
    try t.expect(!app.navigation.open);

    try tester.click("Local Branches");
    try t.expect(app.git_history.open and app.git_history.view == .branches);
    tester.key(.escape, .{});
    try t.expect(!app.git_history.open);
    app.workspace.editor_settings.global[@backingInt(E.Id.title_bar_show_worktree_name)] = .{ .flag = false };
    tester.frame(view);
    try t.expect(!tester.has("Worktree") and !tester.has("/") and tester.has("Local Branches"));
}

test "theme picker restores the composer or gear and preserves the draft" {
    const gpa = t.allocator;
    const catalog: []const settings.ThemeInfo = &.{
        .{ .name = "Midnight", .appearance = .dark },
        .{ .name = settings.dark_theme_name, .appearance = .dark },
        .{ .name = "autocode Dark Translucent", .appearance = .dark },
        .{ .name = settings.light_theme_name, .appearance = .light },
    };
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{};
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.theme_picker.catalog = catalog;
    shell.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1040, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try tester.click("Write a message…");
    tester.typeText("keep draft");
    tester.key(.f10, .{});
    for (0..2) |_| tester.key(.down, .{});
    tester.key(.enter, .{});
    try expectFocus(&tester, "Search themes…");
    const search_id = tester.ctx.focus;
    tester.key(.up, .{});
    try t.expectEqualStrings("Midnight", shell.theme_picker.effectiveName());
    try t.expectEqual(search_id, tester.ctx.focus);
    try t.expect((try tester.node("autocode Dark")).semantic.button.selected.?);
    tester.typeText("zzz");
    tester.key(.enter, .{});
    try tester.expectText("No matching themes.");
    try t.expect(shell.theme_picker.requested == null);
    tester.key(.a, .{ .ctrl = true });
    tester.key(.backspace, .{});
    try t.expectEqualStrings("Midnight", shell.theme_picker.effectiveName());
    tester.ctx.input.preedit = .{ .owner = search_id, .text = "zhong", .caret = 5 };
    tester.key(.enter, .{});
    tester.key(.down, .{});
    tester.key(.escape, .{});
    try t.expectEqualStrings("Midnight", shell.theme_picker.effectiveName());
    try t.expect(shell.theme_picker.open and shell.theme_picker.requested == null);
    tester.ctx.input.preedit = null;
    tester.key(.escape, .{});
    try t.expectEqualStrings("autocode Dark", shell.theme_picker.effectiveName());
    try expectFocus(&tester, "Write a message…");
    const composer = try tester.node("Write a message…");
    try t.expectEqualStrings("keep draft", composer.semantic.textbox.value.?);

    try t.expect(shell.theme_picker.requested == null);
    try tester.click("Manage");
    try tester.click("Themes…");
    try tester.expectText("Applies until exit");
    tester.typeText("mdnght");
    try tester.click("Midnight");
    const choice = shell.theme_picker.requested orelse return error.ThemeNotConfirmed;
    try t.expectEqualStrings("Midnight", choice.named);
    try expectFocus(&tester, "Manage");
    shell.theme_picker.choice = choice;
    shell.theme_picker.requested = null;
    try tester.click("Manage");
    try tester.click("Themes…");
    try t.expect((try tester.node("Midnight")).semantic.button.selected.?);
    tester.key(.down, .{});
    try t.expectEqualStrings("autocode Dark", shell.theme_picker.effectiveName());
    tester.clickAt(.{ .x = 4, .y = 4 });
    try t.expect(!shell.theme_picker.open);
    try t.expectEqualStrings("Midnight", shell.theme_picker.effectiveName());
    try expectFocus(&tester, "Manage");
}

test "theme package picker filters contributors and restores the full catalog on close" {
    const entries: []const settings.ThemeInfo = &.{
        .{ .name = "Built-in", .appearance = .dark },
        .{ .name = "Package Dark", .appearance = .dark, .package_id = "offline" },
        .{ .name = "Package Light", .appearance = .light, .package_id = "offline" },
    };
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    shell.theme_picker.catalog = entries;
    shell.theme_picker.configured_name = "Built-in";
    shell.theme_picker.package_filter = "offline";
    shell.theme_picker.open = true;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 600 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try tester.expectText("Package Dark");
    try t.expect(!tester.has("Built-in"));
    tester.key(.down, .{});
    try t.expectEqualStrings("Package Light", shell.theme_picker.effectiveName());
    tester.key(.escape, .{});
    try t.expectEqualStrings("Built-in", shell.theme_picker.effectiveName());
    tester.key(.f10, .{});
    for (0..2) |_| tester.key(.down, .{});
    tester.key(.enter, .{});
    try tester.expectText("Built-in");
    try tester.click("Package Dark");
    try t.expectEqualStrings("Package Dark", shell.theme_picker.requested.?.named);
}

test "keymap tab reuses either menu entry and retains filters across tab switches" {
    const gpa = t.allocator;
    const bindings: []const settings.Binding = &.{
        .{
            .context = "",
            .keystrokes = "ctrl-a",
            .action = .{ .name = "workspace::Open", .input = .{ .string = "sample input" } },
            .use_key_equivalents = false,
        },
        .{
            .context = "Editor",
            .keystrokes = "ctrl-k ctrl-s",
            .action = .{ .name = "editor::Save" },
            .use_key_equivalents = false,
        },
    };
    var shell: shell_module.Shell = .{ .locale = .en };
    shell.setKeymap(bindings);
    defer shell.deinit(gpa);
    const view = ui.View.init(&shell, shell_module.Shell.view);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 900, .h = 560 } });
    defer tester.deinit();
    tester.frame(view);
    try tester.click("Manage");
    tester.key(.down, .{});
    try expectFocus(&tester, "Keymap");
    tester.key(.enter, .{});
    try t.expectEqual(.keymap, shell.active_tab);
    try expectFocus(&tester, "Filter action names");
    try tester.click("Workspace");
    try t.expect(shell.keymap.open);
    tester.key(.f10, .{});
    tester.key(.down, .{});
    try expectFocus(&tester, "Open Keymap");
    tester.key(.enter, .{});
    try t.expectEqual(.keymap, shell.active_tab);
    try tester.expectText("Arguments");
    try tester.expectText("\"sample input\"");
    try tester.click("Filter action names");
    tester.typeText("SaVe");
    try tester.expectText("editor::Save");
    try t.expect(!tester.has("workspace::Open"));
    try tester.click("Workspace");
    try tester.click("Keymap Editor");
    try expectFocus(&tester, "Filter action names");
    try t.expect(!tester.has("workspace::Open"));
    tester.key(.escape, .{});
    try t.expectEqual(.keymap, shell.active_tab);
    try tester.click("Close keymap");
    try t.expect(!shell.keymap.open);
    try t.expectEqual(.workspace, shell.active_tab);
}

test "gear menu mirrors the activity rail and shows effective shortcuts" {
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 540 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, shell_module.Shell.view);
    tester.frame(view);
    const gear = try tester.find("Manage");
    try tester.click("Manage");
    const menu = try tester.find("Manage menu");
    try t.expectApproxEqAbs(gear.x + gear.w, menu.x, 0.5);
    try t.expectApproxEqAbs(gear.y + gear.h, menu.y + menu.h, 0.5);
    var y: f32 = menu.y;
    for ([_][]const u8{ "Settings", "Keymap", "Themes…", "Icon Themes…", "Extensions" }) |label| {
        const next = (try tester.find(label)).center().y;
        try t.expect(next > y);
        y = next;
    }
    try tester.expectText("Ctrl-,");
    try tester.expectText("Ctrl-K Ctrl-S");
    try tester.expectText("Ctrl-K Ctrl-T");
    try tester.expectText("Ctrl-Shift-X");
    try t.expect(!tester.has("Coding Partners") and !tester.has("Model Services"));
    try expectFocus(&tester, "Settings");
    tester.key(.down, .{});
    try expectFocus(&tester, "Keymap");
    tester.key(.down, .{});
    try expectFocus(&tester, "Themes…");
    tester.key(.down, .{});
    try expectFocus(&tester, "Extensions"); // No icon catalog; skip the unavailable row.
    tester.key(.escape, .{});
    try expectFocus(&tester, "Manage");
    shell.workspace.editor_settings.global[@backingInt(settings.editor.Id.activity_bar_position)] = .{ .choice = 1 };
    shell.setKeymap(&.{.{ .context = "Workspace", .keystrokes = "alt-k", .action = .{ .name = "command_palette::OpenKeymap" }, .use_key_equivalents = false }});
    tester.frame(view);
    const right = try tester.find("Manage");
    try tester.click("Manage");
    const mirrored = try tester.find("Manage menu");
    try t.expectApproxEqAbs(right.x, mirrored.x + mirrored.w, 0.5);
    try tester.expectText("Alt-K");
    try t.expect(!tester.has("Ctrl-K Ctrl-S") and !tester.has("Ctrl-,"));
}

test "keymap tab scrolls virtual rows with the keyboard" {
    const gpa = t.allocator;
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    var bindings: [40]settings.Binding = @splat(.{
        .context = "Editor",
        .keystrokes = "ctrl-a",
        .action = .{ .name = "editor::Other" },
        .use_key_equivalents = false,
    });
    bindings[0].action.name = "editor::First";
    bindings[bindings.len - 1].action.name = "editor::Last";
    shell.setKeymap(&bindings);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 320, .h = 240 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    tester.key(.f10, .{});
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try tester.expectText("editor::First");
    try t.expect(!tester.has("editor::Last"));
    try tester.click("editor::First");
    try expectFocus(&tester, "editor::First");
    tester.key(.end, .{});
    const viewport = try tester.find("keymap-bindings");
    const last = try tester.find("editor::Last");
    if (!viewport.contains(last.center())) std.debug.print("End row {any} outside list {any}\n", .{ last, viewport });
    try t.expect(viewport.contains(last.center()));
    try t.expect(!tester.has("editor::First"));
    tester.key(.home, .{});
    try tester.expectText("editor::First");
}

test "settings use both entries and keep the workbench and focus intact" {
    const gpa = t.allocator;
    var chat = shell_module.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell_module.TerminalPane = .{};
    var shell: shell_module.Shell = .{ .locale = .en };
    defer shell.deinit(gpa);
    shell.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 320, .h = 480 } });
    defer tester.deinit();
    const view = ui.View.init(&shell, shell_module.Shell.view);
    tester.frame(view);
    try tester.click("Write a message…");
    tester.typeText("keep draft");
    tester.key(.f10, .{});
    tester.key(.enter, .{});
    const panel = try tester.find("Settings");
    const close = try tester.find("Close settings");
    try t.expect(panel.x >= 0 and panel.x + panel.w <= tester.ctx.size.w);
    try t.expect(panel.y >= 0 and panel.y + panel.h <= tester.ctx.size.h);
    try t.expect(panel.contains(close.center()));
    try expectFocus(&tester, "Interface Language");
    tester.key(.enter, .{});
    try expectFocus(&tester, "System");
    tester.key(.escape, .{});
    try t.expect(shell.preferences.open);
    try expectFocus(&tester, "Interface Language");
    tester.key(.enter, .{});
    try tester.click("简体中文");
    try t.expect(shell.preferences.requested.?.appearance.ui_language == .zh_cn);
    const language = (try tester.node("Interface Language")).id;
    shell.locale = .zh_cn;
    tester.frame(view);
    try tester.expectText("关闭设置");
    try t.expectEqual(language, tester.ctx.focus);
    tester.key(.escape, .{});
    try expectFocus(&tester, "输入消息…");
    const composer = try tester.node("输入消息…");
    try t.expectEqualStrings("keep draft", composer.semantic.textbox.value.?);

    try tester.click("管理");
    try tester.click("设置…");
    try t.expectEqual(panel, try tester.find("设置"));
    const terminal_was_open = shell.terminalOpen();
    const behind = try tester.find("终端");
    try t.expect(!panel.contains(behind.center()));
    tester.clickAt(behind.center());
    try t.expect(!shell.preferences.open);
    try t.expectEqual(terminal_was_open, shell.terminalOpen());
    try expectFocus(&tester, "管理");
}

test "language and theme switches retain the selected tab and keyboard focus" {
    var shell: shell_module.Shell = .{};
    defer shell.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 620, .h = 460 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try tester.click("工作区");
    const id = (try tester.node("工作区")).id;
    try t.expectEqual(id, tester.ctx.focus);
    shell.locale = .en;
    tester.ctx.theme = .dark;
    tester.frame(ui.View.init(&shell, shell_module.Shell.view));
    try t.expectEqual(id, (try tester.node("Workspace")).id);
    try t.expectEqual(id, tester.ctx.focus);
    try t.expectEqual(shell_module.Tab.workspace, shell.active_tab);
}
