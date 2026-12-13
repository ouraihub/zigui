//! Session, replay, and transcript behavior through the conversation views.
const std = @import("std");
const ui = @import("zigui_ui");
const agent = @import("autocode_transcript");
const events = @import("autocode_agent_events");
const Conversation = @import("conversation.zig").Conversation;

test "local conversation submission retains independent drafts and searchable messages" {
    const t = std.testing;
    const Harness = struct {
        chat: Conversation,

        fn draw(self: *@This(), c: *ui.Context) void {
            const area = ui.div(c).row().sizeFull();
            defer area.end();
            {
                const side = ui.div(c).w(236).hFull();
                defer side.end();
                _ = self.chat.sidebar(c, .en);
            }
            const center = ui.div(c).w(0).grow(1).hFull();
            defer center.end();
            _ = self.chat.view(c, .en, .{});
        }
    };
    var harness: Harness = .{ .chat = .init(t.allocator) };
    defer harness.chat.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1040, .h = 520 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&harness, Harness.draw));
    try tester.click("Write a message…");
    tester.typeText("first draft");
    try tester.click("New Chat");
    try tester.click("Local only");
    try t.expectEqualStrings("", harness.chat.sessionAt(1).draft.text());
    try tester.click("Write a message…");
    tester.typeText("# Second note");
    tester.key(.enter, .{ .ctrl = true });
    try tester.expectText("Second note");
    try tester.click("Conversations: New conversation 1");
    try t.expectEqualStrings("first draft", harness.chat.sessionAt(0).draft.text());
    try tester.click("Search conversations…");
    tester.typeText("second");
    try t.expect(!tester.has("Conversations: New conversation 1"));
    try tester.click("Conversations: # Second note");
    try tester.expectText("Second note");
}

test "streamed blocks and consent cards retain identity through a terminal outcome" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    const turn_state = &chat.first.transcript;
    const turn = try turn_state.begin("Inspect the workspace metadata");
    try turn_state.apply(turn, .{ .text_delta = "# Summary\n\nFirst" });
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1040, .h = 740 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    const heading = (try tester.node("Summary")).id;
    try turn_state.apply(turn, .{ .text_delta = " result" });
    try turn_state.apply(turn, .{ .thought_delta = "Public " });
    try turn_state.apply(turn, .{ .thought_delta = "activity detail" });
    try turn_state.apply(turn, .{ .tool_started = .{ .id = 8, .label = "Read metadata" } });
    try turn_state.apply(turn, .{ .permission_requested = .{ .id = 9, .summary = "Read notes" } });
    tester.frame(view);
    try t.expectEqual(heading, (try tester.node("Summary")).id);
    try tester.expectText("First result");
    try tester.expectText("Tool running");
    const group = "Thought process · Called 1 tool";
    try t.expect(!tester.has("Public activity detail"));
    try tester.click("Thought process");
    try tester.expectText("Public activity detail");
    const tool = try tester.find("Read metadata");
    const permission = try tester.find("Read notes");
    try t.expect(permission.y >= tool.y + tool.h and permission.y - tool.y - tool.h < 64);
    try tester.click(group);
    try t.expect(!tester.has("Read metadata"));
    try tester.expectText("First result");
    try tester.expectText("Read notes");
    try tester.click("Deny");
    try t.expectEqual(agent.Reply{ .turn = turn, .id = 9, .decision = .deny }, chat.intent.?.reply);
    chat.markReply(.{ .session = 0, .turn = turn }, chat.intent.?.reply);
    try turn_state.apply(turn, .{ .permission_requested = .{ .id = 10, .summary = "Read log" } });
    try turn_state.apply(turn, .{ .done = .canceled });
    tester.frame(view);
    try tester.click(group);
    try tester.expectText("Tool interrupted");
    try tester.expectText("Permission request expired");
    try tester.expectText("Turn canceled");
    try t.expect(!tester.has("Allow once"));
    const next = try turn_state.begin("Start a different turn");
    try t.expectError(error.StaleTurn, turn_state.apply(turn, .{ .done = .completed }));
    try t.expect(next != turn and turn_state.phase == .running);
}

test "a recording renders read-only while a new conversation remains editable" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    const recording =
        \\{"type":"turn.started"}
        \\{"type":"item.completed","item":{"type":"agent_message","text":"# Review"}}
        \\{"type":"turn.completed"}
    ;
    try chat.importCodex(recording);
    try t.expectError(error.InvalidReplay, chat.importCodex(recording ++ "\nnot JSON"));
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1040, .h = 740 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    try tester.expectText("Review");
    const notice = try tester.find("Read-only Codex replay · no agent is running");
    const heading = try tester.find("Review");
    try t.expectApproxEqAbs(heading.x, notice.x, 0.01);
    try tester.expectText("Turn completed");
    try t.expect(!tester.has("Write a message…"));
    _ = try chat.newSession(null);
    tester.frame(view);
    try tester.expectText("Write a message…");
    try t.expect(!tester.has("Review"));
}

test "live Markdown follows the tail without stealing a user's scroll position" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    const run = try chat.begin(0, "Explain Markdown", false);
    try chat.apply(run, .{ .text_delta = "# Summary\n\n```zig\nconst x = 1;\n```\n\n| Item | Value |\n| --- | --- |\n| Code | [local label](https://example.com) |\n\n" });
    for (0..24) |_| try chat.apply(run, .{ .text_delta = "One more paragraph.\n\n" });
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 480, .h = 360 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    const body = (try tester.node("Chat")).id;
    const before = tester.ctx.scrollOffset(body).y;
    try t.expect(before > 0);
    try t.expectApproxEqAbs(@as(f32, 0), tester.ctx.scrollRemainingY(body), 0.001);
    try tester.scroll("Chat", .{ .y = -180 });
    const away = tester.ctx.scrollOffset(body).y;
    try t.expect(away < before);
    try chat.apply(run, .{ .text_delta = "## Live update\n\n" });
    for (0..8) |_| try chat.apply(run, .{ .text_delta = "Streamed paragraph.\n\n" });
    tester.frame(view);
    try t.expectApproxEqAbs(away, tester.ctx.scrollOffset(body).y, 0.001);
    chat.finish(run, .canceled, false);
    tester.frame(view);
    try t.expectApproxEqAbs(away, tester.ctx.scrollOffset(body).y, 0.001);
    try tester.click("Jump to latest");
    try t.expectApproxEqAbs(@as(f32, 0), tester.ctx.scrollRemainingY(body), 0.001);
}

test "backend selection sends only a host intent and retry preserves the prompt and draft" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            const column = ui.div(c).sizeFull();
            defer column.end();
            _ = chat.newMenu(c, .en, true);
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 480, .h = 360 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&chat, View.draw));
    try tester.click("New Chat");
    try tester.click("Pi");
    try t.expectEqual(events.Backend.pi, chat.activeBackend().?);
    try t.expect(!tester.has("Agent backend"));
    try t.expect((try tester.node("Send to agent")).semantic.button.disabled);
    chat.agent_available = true;
    tester.frame(ui.View.init(&chat, View.draw));
    try tester.click("Write a message…");
    tester.typeText("你好 🚀");
    tester.key(.enter, .{ .ctrl = true });
    try t.expectEqual(Conversation.Intent{ .send = 1 }, chat.intent.?);
    try t.expect(chat.running == null);
    const request = chat.submission(1, false).?;
    try t.expectEqual(events.Backend.pi, request.backend);
    const run = try chat.begin(1, request.prompt, false);
    try chat.apply(run, .{ .text_delta = "Partial reply" });
    chat.finish(run, .canceled, false);
    try chat.sessionAtMut(1).draft.setText("next draft");
    const attempt = try chat.begin(1, chat.submission(1, true).?.prompt, true);
    try t.expectEqualStrings("你好 🚀", chat.turnPrompt(attempt));
    try t.expectEqualStrings("next draft", chat.sessionAt(1).draft.text());
    try t.expectEqual(@as(usize, 2), chat.sessionAt(1).transcript.transcript().len);
    try t.expectError(error.StaleTurn, chat.apply(run, .{ .text_delta = "late" }));
}
