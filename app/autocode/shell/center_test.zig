//! Central-pane navigation through the workbench view.
const std = @import("std");
const ui = @import("zigui_ui");
const shell = @import("root.zig");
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
