//! Conversation workspace integration through the workbench shell.
const std = @import("std");
const ui = @import("zigui_ui");
const shell = @import("root.zig");

test "Agent toolbar creates a separate OMP chat without an open project" {
    const t = std.testing;
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    var terminal = shell.TerminalPane.init(t.allocator);
    defer terminal.deinit();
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
