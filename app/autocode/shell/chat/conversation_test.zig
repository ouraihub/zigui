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
    try turn_state.apply(turn, .{ .tool_started = .{ .id = 8, .label = "Read metadata", .input = "fixture input" } });
    try turn_state.apply(turn, .{ .permission_requested = .{ .id = 9, .summary = "Read notes" } });
    tester.frame(view);
    try t.expectEqual(heading, (try tester.node("Summary")).id);
    try tester.expectText("First result");
    try tester.expectText("Tool running");
    const group = "Thought process · Called 1 tool";
    try t.expect(!tester.has("Public activity detail"));
    try tester.click("Thought process");
    try tester.expectText("Public activity detail");
    const tool = try tester.find("Tool Read metadata");
    const permission = try tester.find("Read notes");
    try t.expect(permission.y >= tool.y + tool.h and permission.y - tool.y - tool.h < 64);
    try tester.click(group);
    try t.expect(!tester.has("Tool Read metadata"));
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
    chat.hideEmptyInitialTab();
    try t.expect(chat.first.tab_open);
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

test "Agent Chat renders streamed Chinese strong text without leaking marks or clipping" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .zh_cn, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    const run = try chat.begin(0, "你擅长什么", false);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 392, .h = 720 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    try chat.apply(run, .{ .text_delta = "我最擅长**把报错、模糊需求" });
    tester.frame(view);
    try tester.expectText("我最擅长**把报错、模糊需求");
    const detail = "指出具体的逻辑漏洞、竞态、边界条件和性能瓶颈，说明什么时候会出问题。";
    try chat.apply(run, .{ .text_delta = "变成可验证的改动**。\n- **审查代码**：" ++ detail ++
        "\n- **解释 `**` 和 [链接](local)**\n\n```\n**保留**\n```\n\n" ++
        "| 项目 | 状态 |\n| --- | --- |\n| **测试** | [**通过**](local) |" });
    chat.finish(run, .completed, false);
    tester.frame(view);
    try tester.expectText("我最擅长把报错、模糊需求变成可验证的改动。");
    const bullet = try tester.find("• 审查代码：" ++ detail);
    try tester.expectText("• 解释 ** 和 链接");
    try tester.expectText("**保留**");
    try t.expectEqual(.bold, (try tester.node("测试")).content.text.style.weight);
    try tester.expectText("通过");
    var bold_link = false;
    var label = false;
    var tail = false;
    for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
        for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
            const text = shape.text;
            if (std.mem.eql(u8, text.str, "通过")) {
                try t.expectEqual(.bold, text.style.weight);
                try t.expectEqual(tester.ctx.theme.accent, text.color);
                bold_link = true;
            }
            if (std.mem.eql(u8, text.str, "审查代码")) {
                try t.expectEqual(.bold, text.style.weight);
                try t.expect(text.at.x > 0);
                label = true;
            }
            if (std.mem.endsWith(u8, text.str, "问题。")) {
                try t.expect(text.style.weight != .bold);
                try t.expect(text.at.y > 0 and text.at.y < bullet.h);
                const end = text.at.x + tester.ctx.text.width(text.str, text.style);
                try t.expect(end <= node.rect.w + 0.01);
                tail = true;
            }
        };
    };
    try t.expect(label and tail and bold_link);
}

test "Agent Chat Markdown resolves a streamed note only inside its own message" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .zh_cn, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    const run = try chat.begin(0, "user[^n]", false);
    try chat.apply(run, .{ .text_delta = "answer[^n]\n\n[^n]:" });
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 520, .h = 420 } });
    defer tester.deinit();
    const page = ui.View.init(&chat, View.draw);
    tester.frame(page);
    try tester.expectText("answer[^n]");
    try chat.apply(run, .{ .text_delta = " **来源**" });
    tester.frame(page);
    try tester.expectText("user[^n]");
    try tester.expectText("answer[1]");
    try tester.expectText("脚注 1，引用 1");
    try tester.expectText("返回脚注 1 的引用 1");
    try tester.expectText("来源");
    try t.expectEqual(@as(u32, 0), tester.ctx.duplicates);
}

test "Agent Chat Markdown jumps inside a reply without resuming follow-end" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    const run = try chat.begin(0, "# Same heading", false);
    try chat.apply(run, .{ .text_delta = "## Same heading\n\n" });
    for (0..35) |_| try chat.apply(run, .{ .text_delta = "line\n\n" });
    try chat.apply(run, .{ .text_delta = "[Return to heading](#same-heading)" });
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 520, .h = 400 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    const viewport = (try tester.node("Chat")).id;
    const tail = tester.ctx.scrollOffset(viewport).y;
    try tester.click("Return to heading");
    const revealed = tester.ctx.scrollOffset(viewport).y;
    try t.expect(revealed > 0 and revealed < tail);
    try chat.apply(run, .{ .text_delta = "\n\nnewest" });
    tester.frame(view);
    try t.expectApproxEqAbs(revealed, tester.ctx.scrollOffset(viewport).y, 0.01);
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
    chat.agent_availability = .ready;
    tester.frame(ui.View.init(&chat, View.draw));
    try tester.click("Write a message…");
    tester.typeText("你好 🚀");
    tester.key(.enter, .{});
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

test "Embedded requires its own managed source and submits the selected chat model" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            const column = ui.div(c).sizeFull();
            defer column.end();
            _ = chat.newMenu(c, .en, true);
            _ = chat.view(c, .en, .{ .providers = &.{.{
                .id = 7,
                .name = "Managed",
                .enabled = true,
                .lines = &.{"https://example.invalid"},
                .keys = &.{.{ .id = 1 }},
                .models = &.{ .{ .id = "first" }, .{ .id = "second" } },
            }} });
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    chat.default_backend = .omp;
    chat.agent_availability = .ready;
    chat.sources[@backingInt(events.Backend.omp)] = 7;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 720, .h = 580 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    try tester.click("New Chat");
    try tester.click("Embedded");
    try t.expectEqual(events.Backend.embedded, chat.activeBackend().?);
    try tester.click("Write a message…");
    tester.typeText("draft");
    tester.key(.enter, .{});
    try t.expect(chat.intent == null and chat.submission(chat.active, false) == null);
    try t.expect((try tester.node("Embedded · Source unavailable")).semantic.button.disabled);
    try t.expect((try tester.node("Send to agent")).semantic.button.disabled);
    chat.sources[@backingInt(events.Backend.embedded)] = 7;
    const index = try chat.newSession(.embedded);
    try chat.sessionAtMut(index).draft.setText("send");
    tester.frame(view);
    try tester.click("Embedded · Managed / first");
    try t.expect(!chat.model_refresh and !tester.has("Native"));
    try t.expect((try tester.node("Permissions")).semantic.button.disabled);
    try tester.click("second (second)");
    const request = chat.submission(index, false).?;
    try t.expectEqual(@as(u32, 7), request.source.?);
    try t.expectEqualStrings("second", request.model.?.id);
    try t.expect(request.model.?.provider == null);
}

test "Agent Chat expands tool previews and counts separate thoughts and failures" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    chat.compact_transcript = true;
    const index = try chat.newSession(.omp);
    chat.agent_availability = .ready;
    const session = chat.sessionAtMut(index);
    try session.draft.setText("Inspect fixture");
    session.omp_permission = .accept_edits;
    try t.expectEqual(events.OmpPermission.accept_edits, chat.submission(index, false).?.omp_permission);
    session.deny_requests = true;
    try t.expectEqual(events.OmpPermission.ask, chat.submission(index, false).?.omp_permission);
    session.deny_requests = false;
    chat.agent_availability = .restricted_workspace;
    try t.expect(chat.submission(index, false) == null);
    chat.agent_availability = .ready;
    const run = try chat.begin(index, "Inspect fixture", false);
    try chat.apply(run, .{ .thought_delta = "**First thought**" });
    try chat.apply(run, .{ .tool_started = .{ .id = 1, .label = "Read fixture", .input = "fixture input" } });
    try chat.apply(run, .{ .tool_finished = .{ .id = 1, .failed = true, .output = "fixture output" } });
    try chat.apply(run, .{ .thought_delta = "Second thought" });
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 800, .h = 740 } });
    defer tester.deinit();
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    const summary = "Thought 2 times · Called 1 tool · 1 failed";
    try tester.expectText(summary);
    try tester.click("OMP · Engine default");
    try tester.click("Permissions");
    try tester.click("Auto");
    try t.expectEqual(.auto, chat.sessionAt(index).omp_permission);
    try t.expectEqual(run, chat.running.?);
    try t.expect(chat.submission(index, false) == null);
    tester.key(.escape, .{});
    try t.expect(!tester.has("fixture output"));
    try tester.click("Thought process 1");
    try tester.expectText("First thought");
    try tester.click("Tool Read fixture");
    try tester.expectText("fixture input");
    try tester.expectText("fixture output");
    const first_thought = try tester.find("Thought process 1");
    const details = try tester.find("fixture output");
    const second_thought = try tester.find("Thought process 2");
    try t.expect(details.w > 70);
    try t.expect(second_thought.y > details.y and second_thought.y - first_thought.y < 240);
    try chat.apply(run, .{ .text_delta = "Final answer" });
    chat.finish(run, .completed, false);
    tester.frame(view);
    try t.expect(!tester.has("fixture output"));
    try tester.expectText("Final answer");
    try tester.click(summary);
    try tester.expectText("Tool failed");
    try t.expect((try tester.find("Thought process 2")).y > (try tester.find("Tool Read fixture")).y);
    const tool = chat.sessionAt(index).transcript.transcript()[2].record();
    try t.expectEqualStrings("Read fixture", tool.text);
    try t.expectEqual(.failed, tool.status.?);
}

test "Agent Chat shows OMP preparation, waiting, retry and reply without merging thought and text" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    chat.first.backend = .omp;
    const run = try chat.begin(0, "Identify the model", false);
    chat.running.?.started_ms = 1000;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 640, .h = 480 } });
    defer tester.deinit();
    tester.ctx.time_ms = 62_250;
    const view = ui.View.init(&chat, View.draw);
    tester.frame(view);
    try tester.expectText("Preparing OMP…");
    try tester.expectText("1m 1s");
    try t.expectEqual(@as(?u32, 750), tester.ctx.frame_after_ms);
    try chat.apply(run, .{ .progress = .awaiting_reply });
    try chat.apply(run, .{ .thought_delta = "Planned wording" });
    tester.frame(view);
    try tester.expectText("Waiting for the first reply…");
    try chat.apply(run, .{ .progress = .{ .retrying = .{ .attempt = 1, .max_attempts = 3, .delay_ms = 250, .reason = .overloaded } } });
    tester.frame(view);
    try tester.expectText("OMP retrying (1/3)…");
    try chat.apply(run, .{ .text_delta = "Final wording" });
    try chat.apply(run, .{ .progress = .awaiting_reply });
    tester.frame(view);
    try tester.expectText("Receiving reply…");
    const entries = chat.first.transcript.transcript();
    try t.expectEqual(agent.Entry.thought, @as(std.meta.Tag(agent.Entry), entries[1]));
    try t.expectEqualStrings("Planned wording", entries[1].text());
    try t.expectEqual(agent.Entry.assistant, @as(std.meta.Tag(agent.Entry), entries[2]));
    try t.expectEqualStrings("Final wording", entries[2].text());
    chat.finish(run, .completed, false);
    tester.frame(view);
    try tester.expectText("Turn completed");
}

test "model selection rejection is visible in the composer" {
    const t = std.testing;
    const View = struct {
        fn draw(chat: *Conversation, c: *ui.Context) void {
            _ = chat.view(c, .en, .{});
        }
    };
    var chat = Conversation.init(t.allocator);
    defer chat.deinit();
    chat.first.backend = .omp;
    chat.modelRejected(0);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 640, .h = 360 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&chat, View.draw));
    try tester.expectText("Engine did not confirm the selected model or effort; message not sent.");
}
