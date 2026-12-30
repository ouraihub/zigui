//! Conversation workspace integration through the workbench shell.
const std = @import("std");
const ui = @import("zigui_ui");
const shell = @import("root.zig");

test "Agent Chat startup shows the welcome page until a conversation is created" {
    const t = std.testing;
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    chat.hideEmptyInitialTab();
    app.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 960, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, shell.Shell.view));
    try tester.expectText(app.locale.text(.heading));
    try t.expect(!app.hasChatTab() and !tester.has("Write a message…"));
    try t.expect(!tester.has("Conversations: New conversation 1"));
    try t.expect(!tester.has("New conversation 1"));
    try tester.expectText("No chats yet");
    for ([_][]const u8{ "New Pi chat", "New OMP chat", "New DSH chat" }) |name| try tester.expectText(name);
    chat.enabled_backends = .{ false, false, false, false };
    tester.frame(ui.View.init(&app, shell.Shell.view));
    try tester.expectText("Enable an agent in Settings, or use + to start a local chat.");
    try t.expect(!tester.has("New OMP chat"));
    chat.enabled_backends = .{ false, true, false, false };
    tester.frame(ui.View.init(&app, shell.Shell.view));
    try t.expect(!tester.has("New Pi chat") and !tester.has("New DSH chat"));
    try tester.click("New OMP chat");
    try t.expect(chat.activeBackend() == .omp);
    try t.expectEqual((try tester.node("Write a message…")).id, tester.ctx.focus);
    try t.expect(!tester.has("No chats yet") and !tester.has("New OMP chat"));
    tester.typeText("draft");
    try tester.click("Search conversations…");
    tester.typeText("not present");
    try tester.expectText("No matching conversations.");
    try t.expect(!tester.has("New OMP chat"));
    try tester.click("New conversation");
    try tester.click("Local only");
    try t.expect(chat.activeBackend() == null);
    try t.expectEqualStrings("draft", chat.first.draft.text());
}

test "Agent toolbar creates a separate OMP chat without an open project" {
    const t = std.testing;
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.showConversationWorkspace(&chat, &terminal);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 960, .h = 680 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, shell.Shell.view));
    try tester.click("Write a message…");
    tester.typeText("Original draft");
    try tester.click("New Chat");
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try t.expect(chat.activeBackend() == .omp);
    try t.expectEqual((try tester.node("Write a message…")).id, tester.ctx.focus);
    try tester.click("Conversations: New conversation 1");
    try t.expectEqualStrings("Original draft", (try tester.node("Write a message…")).semantic.textbox.value.?);
    try tester.click("Model Services");
    try t.expect(app.preferences.open and app.preferences.section == .services);
}

test "completion replaces only the token or sends when there is no match" {
    const t = std.testing;
    const Entry = @import("autocode_project_contract").Entry;
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.showConversationWorkspace(&chat, &terminal);
    app.workspace.status = .ready;
    app.workspace.setEntries(&[_]Entry{
        .{ .id = "src/alpha.zig", .name = "alpha.zig", .relative_path = "src/alpha.zig", .kind = .file, .parent = null, .depth = 0 },
        .{ .id = "src/arc.zig", .name = "arc.zig", .relative_path = "src/arc.zig", .kind = .file, .parent = null, .depth = 0 },
    });
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 720, .h = 580 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, shell.Shell.view));
    const field = "Write a message…";
    try tester.click(field);
    const owner = tester.ctx.focus;
    tester.typeText("看 @a 后面");
    for (0..3) |_| tester.key(.left, .{});
    const suggestions = try tester.find("File suggestions");
    try t.expect(suggestions.y + suggestions.h < (try tester.find(field)).y);
    tester.key(.down, .{});
    tester.key(.tab, .{});
    try t.expectEqualStrings("看 @src/arc.zig 后面", chat.first.draft.text());
    try t.expectEqual(owner, tester.ctx.focus);
    try t.expect(!tester.has("File suggestions"));
    try t.expect(chat.first.transcript.transcript().len == 0);
    tester.key(.z, .{ .ctrl = true });
    try t.expectEqualStrings("看 @a 后面", chat.first.draft.text());
    try tester.click("src/alpha.zig");
    try t.expectEqualStrings("看 @src/alpha.zig 后面", chat.first.draft.text());
    try t.expectEqual(owner, tester.ctx.focus);
    try t.expect(!tester.has("File suggestions"));
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("@a");
    tester.ctx.input.ime_commit = "中";
    tester.key(.enter, .{});
    try t.expectEqualStrings("@a中", chat.first.draft.text());
    try t.expectEqual(owner, tester.ctx.focus);
    try t.expect(chat.first.transcript.transcript().len == 0);
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("/set");
    tester.key(.escape, .{});
    try t.expect(!tester.has("Command suggestions"));
    try t.expectEqualStrings("/set", chat.first.draft.text());
    tester.typeText("t");
    tester.key(.enter, .{});
    try t.expect(app.preferences.open);
    try t.expectEqualStrings("", chat.first.draft.text());
    try t.expect(chat.first.transcript.transcript().len == 0);

    app.preferences.open = false;
    tester.frame(ui.View.init(&app, shell.Shell.view));
    try tester.click(field);
    tester.typeText("@zzzz");
    try tester.expectText("No matching project files");
    tester.key(.enter, .{});
    const entries = chat.first.transcript.transcript();
    try t.expectEqual(@as(usize, 1), entries.len);
    try t.expectEqualStrings("@zzzz", entries[0].text());
    try t.expectEqualStrings("", chat.first.draft.text());

    chat.submit = .modifier_enter;
    tester.typeText("@missing");
    try tester.expectText("No matching project files");
    tester.key(.enter, .{});
    try t.expectEqualStrings("@missing\n", chat.first.draft.text());
    try t.expectEqual(@as(usize, 1), chat.first.transcript.transcript().len);
    tester.key(.enter, .{ .ctrl = true });
    try t.expectEqualStrings("@missing", chat.first.transcript.transcript()[1].text());
    try t.expectEqualStrings("", chat.first.draft.text());
}

test "Agent Chat composer toolbar edits the draft without sending" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *shell.Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{ .files = &.{.{
                .id = "src/main.zig",
                .name = "main.zig",
                .relative_path = "src/main.zig",
                .kind = .file,
                .parent = null,
                .depth = 0,
            }} });
        }
    };
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    chat.dictation = true;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 720, .h = 480 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    const field = "Write a message…";
    try t.expect((try tester.node("Add message")).semantic.button.disabled);
    try tester.click(field);
    try t.expect((try tester.node(field)).style.border == null);
    tester.typeText("Keep this");
    try tester.click("Reference a project file");
    try tester.click("src/main.zig");
    try t.expectEqualStrings("Keep this @src/main.zig ", chat.first.draft.text());
    try tester.click("Windows voice typing");
    const owner = (try tester.node(field)).id;
    try t.expectEqual(owner, tester.ctx.focus);
    try t.expectEqual(owner, chat.dictation_target.?);
    chat.dictation_target = null;
    tester.ctx.input.ime_commit = "中文";
    tester.key(.enter, .{});
    try t.expectEqualStrings("Keep this @src/main.zig 中文", chat.first.draft.text());
    try t.expectEqual(@as(usize, 0), chat.first.transcript.transcript().len);
    try t.expect(chat.intent == null);
    chat.dictation = false;
    tester.frame(view);
    try t.expect(!tester.has("Windows voice typing"));
}

test "a long draft leaves the send button visible in a short pane" {
    const t = std.testing;
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.showConversationWorkspace(&chat, &terminal);
    const line = "mixed 中 text 😀\n";
    var draft: [line.len * 16]u8 = undefined;
    for (0..16) |i| @memcpy(draft[i * line.len ..][0..line.len], line);
    try chat.first.draft.setText(&draft);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 480, .h = 250 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&app, shell.Shell.view));
    try tester.click("Add message");
    try t.expectEqual(@as(usize, 1), chat.first.transcript.transcript().len);
}

test "close active on Windows closes a tab before honoring the empty-window policy" {
    const t = std.testing;
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    app.general.when_closing_with_no_tabs = .close_window;
    app.revealWorkspace();
    tester.frame(ui.View.init(&app, shell.Shell.view));
    tester.key(.w, .{ .ctrl = true });
    try t.expect(!app.workspace_open);
    try t.expect(tester.ctx.action == null);
    app.general.when_closing_with_no_tabs = .keep_window_open;
    tester.key(.w, .{ .ctrl = true });
    try t.expect(tester.ctx.action == null);
    app.general.when_closing_with_no_tabs = .platform_default;
    tester.key(.w, .{ .ctrl = true });
    try t.expectEqual(@import("builtin").os.tag == .windows, tester.ctx.action == .close);
}

test "deleting the last conversation keeps the workbench open" {
    const t = std.testing;
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.showConversationWorkspace(&chat, &terminal);
    chat.hideEmptyInitialTab();
    const index = try chat.newSession(null);
    try chat.sessionAtMut(index).transcript.addLocal("history");
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&app, shell.Shell.view));
    app.deleteConversation(&tester.ctx, index);
    try t.expect(tester.ctx.action == null);
    try t.expect(!app.hasChatTab());
    try t.expectEqual(shell.Tab.overview, app.active_tab);
    try t.expect(chat.sessionAt(index).deleted);
}

test "accessible navigation can be invoked with the project dock folded" {
    const t = std.testing;
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.left.panel.open = false;
    app.workspace.status = .ready;
    var tester = try ui.Tester.init(t.allocator, .{});
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    const name = app.locale.text(.go_to_file);
    tester.frame(view);
    try t.expect(!tester.has(name));
    app.general.accessible_mode = true;
    tester.frame(view);
    const button = try tester.node(name);
    try t.expect(button.focusable and button.rect.w > 0);
    tester.ctx.setFocus(button.id);
    tester.key(.enter, .{});
    try t.expect(app.navigation.open);
}
