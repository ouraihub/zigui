//! Central-pane navigation through the workbench view.
const std = @import("std");
const ui = @import("zigui_ui");
const shell = @import("../root.zig");
const t = std.testing;
fn disabled(tester: *ui.Tester, name: []const u8) !bool {
    return (try tester.node(name)).semantic.button.disabled;
}

fn preview(app: *shell.Shell, path: []const u8, lines: []const []const u8) void {
    app.workspace.open_request = null;
    app.workspace.selection = path;
    app.workspace.preview = .{ .lines = lines };
    app.revealWorkspace();
}

test "history restores sessions and requests the original file, then branches" {
    const gpa = t.allocator;
    var chat = shell.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(gpa);
    app.showConversationWorkspace(&chat, &terminal);
    app.workspace.status = .ready;
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1280, .h = 840 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    tester.frame(view);
    try t.expect(try disabled(&tester, "Go back"));
    try t.expect(try disabled(&tester, "Go forward"));
    try tester.click("Write a message…");
    tester.typeText("first session draft");
    try tester.click("New conversation");
    try tester.click("Local only");
    try tester.expectText("New conversation 2");
    preview(&app, "one.txt", &.{"first file"});
    tester.frame(view);
    preview(&app, "two.txt", &.{"second file"});
    tester.frame(view);
    try tester.click("Go back");
    try t.expectEqualStrings("one.txt", app.workspace.open_request.?);
    preview(&app, "one.txt", &.{"first file"});
    tester.frame(view);
    try tester.expectText("first file");
    try tester.click("Go back");
    try tester.expectText("New conversation 2");
    try tester.click("Go back");
    const field = try tester.node("Write a message…");
    try t.expectEqualStrings("first session draft", field.semantic.textbox.value.?);
    try t.expect(try disabled(&tester, "Go back"));
    try tester.click("Go forward");
    try tester.expectText("New conversation 2");
    try tester.click("New conversation");
    try tester.click("Local only");
    try tester.expectText("New conversation 3");
    try t.expect(try disabled(&tester, "Go forward"));
}

test "Agent Chat tabs close without dropping history or drafts" {
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.showConversationWorkspace(&chat, &terminal);
    app.general.when_closing_with_no_tabs = .close_window;
    try chat.first.draft.setText("kept draft");
    _ = try chat.newSession(null);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1120, .h = 800 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    tester.frame(view);
    try tester.click("Close chat tab: New conversation 2");
    try t.expectEqualStrings("kept draft", (try tester.node("Write a message…")).semantic.textbox.value.?);
    try tester.click("Write a message…");
    tester.key(.w, .{ .ctrl = true });
    try t.expect(tester.ctx.action == null and !tester.has("Write a message…"));
    try t.expect(tester.has("New conversation"));
    try tester.click("Conversations: New conversation 1");
    try t.expectEqualStrings("kept draft", (try tester.node("Write a message…")).semantic.textbox.value.?);
    try t.expect(!chat.sessionAt(1).tab_open);
}

test "Agent Chat history supports rename pin fork bookmarks and confirmed deletion" {
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.showConversationWorkspace(&chat, &terminal);
    const id = try chat.newSession(.omp);
    try chat.sessionAtMut(id).transcript.addLocal("Project purpose");
    try chat.setNativeId(id, "native-fixture");
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1120, .h = 800 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    tester.frame(view);
    const first = "Conversations: Project purpose";
    try historyMenu(&tester, view, first);
    try tester.click("Copy Agent Session ID");
    try t.expectEqualStrings("native-fixture", tester.ctx.clipboard.?.read(tester.ctx.alloc()).?);
    try historyMenu(&tester, view, first);
    try tester.click("Rename");
    try tester.click("Conversation title");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("Renamed");
    try tester.click("Save");
    const renamed = "Conversations: Renamed";
    try historyMenu(&tester, view, renamed);
    try tester.click("Pin");
    try t.expect(chat.sessionAt(id).pinned);
    try tester.click("Save message");
    try tester.click("Saved Messages");
    try tester.click("Remove bookmark");
    try tester.expectText("No matching saved messages.");
    try tester.click("Back to Chats");
    try historyMenu(&tester, view, renamed);
    try tester.click("Fork Chat");
    const fork = chat.active;
    try t.expect(fork != id and chat.sessionAt(fork).native_id == null and !chat.sessionAt(fork).pinned);
    try t.expectEqualStrings("Project purpose", chat.sessionAt(fork).transcript.transcript()[0].text());
    chat.sessionAtMut(fork).title_override = blk: {
        t.allocator.free(chat.sessionAt(fork).title_override.?);
        break :blk try t.allocator.dupe(u8, "Fork");
    };
    tester.frame(view);
    try historyMenu(&tester, view, "Conversations: Fork");
    try tester.click("Delete…");
    try tester.click("Cancel");
    try t.expect(!chat.sessionAt(fork).deleted);
    try historyMenu(&tester, view, "Conversations: Fork");
    try tester.click("Delete…");
    try tester.click("Delete Conversation");
    try t.expect(chat.sessionAt(fork).deleted and !tester.has("Conversations: Fork"));
    try t.expectEqual(id, chat.active);
}

test "Agent Chat deletes a restored long conversation from the welcome page" {
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    const heading = "测试乙\n";
    var long: [heading.len + 32000]u8 = undefined;
    @memcpy(long[0..heading.len], heading);
    @memset(long[heading.len..], 'a');
    for ([_][]const u8{ "测试甲", &long, "测试甲" }, 1..) |prompt, id| {
        const session = chat.sessionAtMut(try chat.newSession(.omp));
        session.tab_open = false;
        session.history_id = id;
        try session.transcript.restoreEntry(.{ .kind = .user, .text = prompt });
    }
    chat.select(0);
    chat.hideEmptyInitialTab();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.showConversationWorkspace(&chat, &terminal);
    app.general.when_closing_with_no_tabs = .close_window;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1280, .h = 840 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    tester.frame(view);
    const row = "Conversations: 测试乙";
    try historyMenu(&tester, view, row);
    try tester.click("Delete…");
    try tester.click("Cancel");
    try t.expectEqualStrings(&long, chat.sessionAt(2).transcript.transcript()[0].text());
    try historyMenu(&tester, view, row);
    try tester.click("Delete…");
    try tester.click("Delete Conversation");
    try t.expect(tester.ctx.action == null and app.active_tab == .overview);
    try t.expect(!tester.has(row) and chat.sessionAt(2).deleted);
    try t.expect(!chat.sessionAt(1).deleted and !chat.sessionAt(3).deleted);
    try tester.click("New conversation");
    try tester.click("Local only");
    try tester.expectText("Write a message…");
}

fn historyMenu(tester: *ui.Tester, view: ui.View, label: []const u8) !void {
    tester.ctx.input.pointer = (try tester.find(label)).center();
    tester.ctx.input.secondary_pressed = .right;
    tester.frame(view);
    try t.expect(tester.has("Conversation actions"));
}

test "directional splits, zoom and join preserve the live document and composer" {
    const gpa = t.allocator;
    var chat = shell.Conversation.init(gpa);
    defer chat.deinit();
    var terminal: shell.TerminalPane = .{};
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(gpa);
    app.showConversationWorkspace(&chat, &terminal);
    app.workspace.status = .ready;
    var tester = try ui.Tester.init(gpa, .{ .size = .{ .w = 1280, .h = 1000 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    tester.frame(view);
    try tester.click("Terminal");
    try t.expect(try disabled(&tester, "Split pane"));
    try tester.click("Write a message…");
    tester.typeText("kept draft");
    const composer_id = (try tester.node("Write a message…")).id;
    preview(&app, "note.txt", &.{"note contents"});
    tester.frame(view);
    const sidebar = try tester.find("Resize left pane");
    const dock = try tester.find("Terminal panel");
    try tester.click("Split pane");
    tester.key(.f10, .{});
    try t.expect(!tester.has("Quit autocode"));
    try tester.expectText("Split right");
    try tester.click("Split right");
    const doc = try tester.find("Document pane");
    const companion = try tester.find("Conversation pane");
    try t.expect(doc.x >= companion.x + companion.w);
    try tester.expectText("note contents");
    try t.expectEqual(composer_id, (try tester.node("Write a message…")).id);
    try tester.click("Zoom pane");
    try t.expect(!tester.has("Conversation pane"));
    try t.expect(!tester.has("Terminal panel"));
    try t.expect(!tester.has("Resize left pane"));
    try tester.click("Restore pane layout");
    try t.expectEqual(doc, try tester.find("Document pane"));
    try t.expectEqual(sidebar, try tester.find("Resize left pane"));
    try t.expectEqual(dock, try tester.find("Terminal panel"));
    try tester.click("Join panes");
    try t.expect(!tester.has("Conversation pane"));
    try tester.click("Split pane");
    try tester.click("Split up");
    const upper = try tester.find("Document pane");
    const lower = try tester.find("Conversation pane");
    try t.expect(lower.y >= upper.y + upper.h);
    const field = try tester.node("Write a message…");
    try t.expectEqual(composer_id, field.id);
    try t.expectEqualStrings("kept draft", field.semantic.textbox.value.?);
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
    tester.ctx.size = .{ .w = 320, .h = 400 };
    tester.frame(view);
    try t.expect(!tester.has("Conversation pane"));
    tester.ctx.size = .{ .w = 1280, .h = 1000 };
    tester.frame(view);
    try t.expectEqual(upper, try tester.find("Document pane"));
    try t.expectEqual(lower, try tester.find("Conversation pane"));
}

test "source fills the document pane while language service failures stay in the footer" {
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    var buffer = ui.EditBuffer.init(t.allocator);
    defer buffer.deinit();
    try buffer.setText("const answer = 42;\n");
    app.workspace.status = .ready;
    preview(&app, "src/main.zig", &.{"const answer = 42;"});
    app.workspace.edit = &buffer;
    app.workspace.language_name = "Zig";
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 960, .h = 660 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    tester.frame(view);
    try tester.expectText("src/main.zig");
    const pane = try tester.find("Document pane");
    const editor = try tester.node("Document editor");
    try t.expect(editor.style.border == null and !editor.semantic.textbox.read_only);
    try t.expectApproxEqAbs(pane.y + pane.h, editor.rect.y + editor.rect.h, 1);
    app.workspace.lsp = .{ .status = .failed, .notice = .failed };
    tester.frame(view);
    const failure = try tester.find("Language server operation failed.");
    try t.expect(failure.y >= pane.y + pane.h);
    try t.expectEqual(editor.rect, try tester.find("Document editor"));
    try tester.click("Editor Controls");
    try tester.click("Hide Line Numbers");
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
            try t.expect(!std.mem.eql(u8, shape.text.str, "1"));
        };
    };
    try tester.click("Editor Controls");
    try tester.click("Show Line Numbers");
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text and std.mem.eql(u8, shape.text.str, "1")) return;
    };
    return error.MissingLineNumber;
}

test "window layout moves and hides the rail without hiding the document" {
    const E = @import("autocode_settings_contract").editor;
    var app: shell.Shell = .{ .locale = .en };
    defer app.deinit(t.allocator);
    app.workspace.status = .ready;
    preview(&app, "layout.txt", &.{"layout source"});
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 960, .h = 660 } });
    defer tester.deinit();
    const view = ui.View.init(&app, shell.Shell.view);
    tester.frame(view);
    const rail = try tester.find("Manage");
    app.workspace.editor_settings.global[@backingInt(E.Id.activity_bar_position)] = .{ .choice = 1 };
    tester.frame(view);
    try t.expect((try tester.find("Manage")).x > rail.x + 500);
    app.workspace.editor_settings.global[@backingInt(E.Id.activity_bar_show)] = .{ .flag = false };
    app.workspace.editor_settings.global[@backingInt(E.Id.tab_bar_show)] = .{ .flag = false };
    tester.frame(view);
    try t.expect(!tester.has("Manage") and !tester.has("Go back"));
    try t.expect(tester.has("Document pane"));
}
