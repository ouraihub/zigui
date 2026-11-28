//! Local conversation views over per-session transcripts and drafts.
const std = @import("std");
const ui = @import("zigui_ui");
const agent = @import("agent_session.zig");
const codex_replay = @import("codex_replay.zig");
const markdown_view = @import("markdown_view.zig");
const Locale = @import("autocode_i18n").Locale;

const Allocator = std.mem.Allocator;

const content_width: f32 = 736;
const composer_width: f32 = content_width + 32;
const composer_radius: f32 = 22;

const Session = struct {
    kind: enum { local, codex_replay, replay_failed } = .local,
    draft: ui.EditBuffer,
    transcript: agent.Session,
    submit_failed: bool = false,

    fn init(allocator: Allocator) Session {
        return .{ .draft = .init(allocator), .transcript = .init(allocator) };
    }

    fn deinit(self: *Session) void {
        self.transcript.deinit();
        self.draft.deinit();
        self.* = undefined;
    }
};

pub const Conversation = struct {
    allocator: Allocator,
    // The first session is inline so opening the conversation never allocates.
    first: Session,
    sessions: std.ArrayList(Session) = .empty,
    active: usize = 0,
    search: ui.EditBuffer,

    /// Maximum recording size accepted by the decoder and startup file reader.
    pub const max_replay_bytes = codex_replay.max_bytes;

    /// Installs a validated read-only recording before the first frame.
    pub fn importCodex(self: *Conversation, bytes: []const u8) codex_replay.Error!void {
        const transcript = try codex_replay.load(self.allocator, bytes);
        self.first.transcript.deinit();
        self.first.transcript = transcript;
        self.first.kind = .codex_replay;
    }

    /// Shows a startup import failure without exposing the source path or error text.
    pub fn showReplayFailure(self: *Conversation) void {
        self.first.kind = .replay_failed;
    }

    pub fn init(gpa: Allocator) Conversation {
        return .{
            .allocator = gpa,
            .first = Session.init(gpa),
            .search = ui.EditBuffer.init(gpa),
        };
    }

    pub fn deinit(self: *Conversation) void {
        for (self.sessions.items) |*session| session.deinit();
        self.sessions.deinit(self.allocator);
        self.first.deinit();
        self.search.deinit();
        self.* = undefined;
    }

    /// Returns the active title in frame memory.
    pub fn title(self: *const Conversation, c: *ui.Context, locale: Locale) []const u8 {
        return self.sessionTitle(c, locale, self.active);
    }

    fn sessionTitle(self: *const Conversation, c: *ui.Context, locale: Locale, index: usize) []const u8 {
        const session = self.sessionAt(index);
        if (session.kind == .codex_replay) return locale.text(.codex_replay);
        if (session.kind == .replay_failed) return locale.text(.codex_replay_failed);
        const entries = session.transcript.transcript();
        if (entries.len != 0) {
            const first = entries[0].text();
            const line = std.mem.sliceTo(first, '\n');
            var end = @min(line.len, 96);
            while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
            return std.mem.trim(u8, line[0..end], " \t\r");
        }
        return c.alloc().print("{s} {d}", .{
            labels(locale).conversation, index + 1,
        }) catch @panic("conversation title: out of memory");
    }

    /// Creates and selects a new local session, returning its stable zero-based index.
    pub fn newSession(self: *Conversation) Allocator.Error!usize {
        try self.sessions.append(self.allocator, Session.init(self.allocator));
        self.active = self.sessions.items.len;
        return self.active;
    }

    /// Draws the session list. Returns true when the caller should reveal/select this pane.
    pub fn sidebar(self: *Conversation, c: *ui.Context, locale: Locale) bool {
        const text = labels(locale);
        const th = c.theme;
        const m = th.controls;
        const pane = ui.div(c).wFull().hFull().gap(m.gap).clip();
        defer pane.end();

        var selected = false;
        {
            const heading = ui.div(c).row().wFull().itemsCenter().gap(m.inset);
            defer heading.end();
            ui.text(c, text.conversations, .{ .size = th.font_size * 0.875 });
            ui.spacer(c);
            if (ui.iconButton(c, "conversation-new", text.new_session, .plus, .{ .size = 24 }).clicked) {
                _ = self.newSession() catch @panic("conversation: out of memory");
                selected = true;
            }
        }
        _ = ui.textField(c, text.search, &self.search, .{
            .key = "conversation-search",
            .placeholder = text.search,
        });
        const list = ui.div(c).wFull().h(0).grow(1).scrollY().gap(m.inset);
        defer list.end();
        var visible: usize = 0;
        for (0..self.sessions.items.len + 1) |index| {
            const name = self.sessionTitle(c, locale, index);
            if (!self.matches(index, name)) continue;
            visible += 1;
            c.keyInt(index);
            const row = ui.div(c).row().wFull().h(28).shrink(0).px(m.gap).gap(m.gap)
                .itemsCenter().clip().rounded(th.radius);
            defer row.end();
            const accessible = std.fmt.allocPrint(c.alloc(), "{s}: {s}", .{
                text.conversations, name,
            }) catch @panic("conversation row: out of memory");
            const it = row.interact(.{ .name = accessible, .cursor = .hand });
            c.node(row.index).semantic = .{ .button = .{ .selected = self.active == index } };
            if (self.active == index or it.pressed) {
                _ = row.bg(th.tab_selected_background orelse th.surface_pressed);
            } else if (it.hovered) _ = row.bg(th.surface_hover);
            if (it.focused) _ = row.border(th.focus, m.focus_width);
            ui.icon(c, .chat, null);
            ui.text(c, name, .{ .size = th.font_size * 0.875, .truncate = true });
            if (it.clicked) {
                self.active = index;
                selected = true;
            }
        }
        if (visible == 0) ui.text(c, text.no_matches, .{ .color = th.muted, .wrap = true });
        return selected;
    }

    /// Draws the active local transcript and its editable composer into the caller's remaining area.
    pub fn view(self: *Conversation, c: *ui.Context, locale: Locale) void {
        const text = labels(locale);
        const th = c.theme;
        const m = th.controls;
        const session = self.sessionAtMut(self.active);
        c.keyInt(self.active);
        const outer = ui.div(c).wFull().h(0).grow(1).px(2 * m.gap).py(m.gap)
            .gap(m.gap).itemsCenter().clip();
        c.node(outer.index).style.padding.bottom = 4 * m.gap;
        defer outer.end();
        if (session.kind != .local) {
            const label: @import("autocode_i18n").Message = if (session.kind == .codex_replay)
                .codex_replay_read_only
            else
                .codex_replay_failed;
            const notice = ui.div(c).wFull().maxW(content_width);
            defer notice.end();
            ui.text(c, locale.text(label), .{ .color = th.muted, .wrap = true });
        }
        {
            const body = ui.div(c).wFull().maxW(content_width).h(0).grow(1).scrollY()
                .py(m.gap).gap(2 * m.gap);
            defer body.end();
            const entries = session.transcript.transcript();
            if (entries.len == 0) {
                ui.text(c, text.empty, .{ .color = th.muted, .wrap = true });
            } else for (entries, 0..) |*entry, index| {
                c.keyInt(index);
                const message = ui.div(c).wFull().gap(m.inset);
                defer message.end();
                renderEntry(c, locale, session, entry);
            }
        }
        if (session.kind != .local) {
            if (session.kind == .codex_replay) {
                ui.text(c, locale.text(outcomeMessage(session.transcript.phase.finished)), .{
                    .color = th.muted,
                });
            }
            return;
        }
        const frame = ui.div(c).wFull().maxW(composer_width - 32).shrink(0);
        defer frame.end();
        const pill = ui.div(c).wFull().p(m.gap).rounded(composer_radius)
            .border(th.border, m.stroke).bg(th.title_background orelse th.surface).clip();
        defer pill.end();
        const field = ui.textField(c, text.composer, &session.draft, .{
            .key = "conversation-composer",
            .rows = 2,
            .placeholder = text.composer,
            .inset = true,
        });
        const actions = ui.div(c).row().wFull().px(m.gap).itemsCenter();
        defer actions.end();
        const info = ui.div(c).wFull().clip();
        const phase = session.transcript.phase;
        const status = if (session.submit_failed) locale.text(.message_not_added) else switch (phase) {
            .idle => text.local_only,
            .running => locale.text(.agent_running),
            .waiting => locale.text(.permission_pending),
            .finished => |outcome| locale.text(outcomeMessage(outcome)),
        };
        ui.text(c, status, .{ .size = th.font_size * 0.75, .color = th.muted, .truncate = true });
        info.end();
        const draft = std.mem.trim(u8, session.draft.text(), " \t\r\n");
        const can_add = draft.len != 0 and phase != .running and phase != .waiting;
        const send = ui.iconButton(c, "conversation-send", text.send, .arrow_up, .{
            .size = 28,
            .disabled = !can_add,
            .selected = can_add,
        });
        if ((field.submitted or send.clicked) and can_add) {
            if (session.transcript.addLocal(draft)) {
                session.submit_failed = false;
                session.draft.setText("") catch unreachable; // Clearing cannot allocate.
            } else |_| session.submit_failed = true;
            c.changed = true;
        }
    }

    fn sessionAt(self: *const Conversation, index: usize) *const Session {
        return if (index == 0) &self.first else &self.sessions.items[index - 1];
    }

    fn sessionAtMut(self: *Conversation, index: usize) *Session {
        return if (index == 0) &self.first else &self.sessions.items[index - 1];
    }

    fn matches(self: *const Conversation, index: usize, name: []const u8) bool {
        const query = self.search.text();
        if (query.len == 0 or containsIgnoreCase(name, query)) return true;
        for (self.sessionAt(index).transcript.transcript()) |*entry| {
            if (containsIgnoreCase(entry.text(), query)) return true;
        }
        return false;
    }
};

fn outcomeMessage(outcome: agent.Outcome) @import("autocode_i18n").Message {
    return switch (outcome) {
        .completed => .agent_completed,
        .canceled => .agent_canceled,
        .failed => .agent_failed,
        .timed_out => .agent_timed_out,
    };
}

fn renderEntry(c: *ui.Context, locale: Locale, session: *Session, entry: *const agent.Entry) void {
    const th = c.theme;
    const m = th.controls;
    switch (entry.*) {
        .user, .assistant => |*doc| {
            const author = if (entry.* == .user) labels(locale).author else locale.text(.agent_author);
            ui.text(c, author, .{ .color = th.accent, .weight = .semibold });
            markdown_view.renderBlocks(c, doc);
        },
        .tool, .permission => {
            const card = ui.div(c).wFull().p(m.gap).gap(m.inset).rounded(th.radius)
                .border(th.border, m.stroke).bg(th.surface);
            defer card.end();
            const status = switch (entry.*) {
                .tool => |item| switch (item.status) {
                    .running => locale.text(.tool_running),
                    .succeeded => locale.text(.tool_succeeded),
                    .failed => locale.text(.tool_failed),
                    .interrupted => locale.text(.tool_interrupted),
                },
                .permission => |item| switch (item.status) {
                    .pending => locale.text(.permission_pending),
                    .allowed => locale.text(.permission_allowed),
                    .denied => locale.text(.permission_denied),
                    .expired => locale.text(.permission_expired),
                },
                else => unreachable,
            };
            ui.text(c, status, .{ .color = th.muted, .weight = .semibold });
            ui.text(c, entry.text(), .{ .wrap = true });
            if (entry.* == .permission and entry.permission.status == .pending) {
                const row = ui.div(c).row().wFull().gap(m.gap).itemsCenter();
                defer row.end();
                const allow = ui.button(c, locale.text(.permission_allow_once), .{ .key = "allow" });
                const deny = ui.button(c, locale.text(.permission_deny), .{ .key = "deny" });
                if (allow.clicked or deny.clicked) {
                    const transcript = &session.transcript;
                    const decision: agent.Decision = if (deny.clicked) .deny else .allow_once;
                    transcript.decide(transcript.generation, entry.permission.id, decision) catch {
                        c.log.warn("app.conversation.permission_rejected", .{});
                    };
                }
            }
        },
    }
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}

const Labels = struct {
    conversation: []const u8,
    conversations: []const u8,
    new_session: []const u8,
    search: []const u8,
    no_matches: []const u8,
    empty: []const u8,
    composer: []const u8,
    send: []const u8,
    local_only: []const u8,
    author: []const u8,
};

fn labels(locale: Locale) Labels {
    return if (locale == .zh_cn) .{
        .conversation = "新对话",
        .conversations = "对话",
        .new_session = "新建",
        .search = "搜索会话…",
        .no_matches = "没有匹配的会话。",
        .empty = "暂无消息",
        .composer = "输入消息…",
        .send = "添加消息",
        .local_only = "未连接模型 · 消息仅保留在本次运行中",
        .author = "你",
    } else .{
        .conversation = "New conversation",
        .conversations = "Conversations",
        .new_session = "New",
        .search = "Search conversations…",
        .no_matches = "No matching conversations.",
        .empty = "No messages yet",
        .composer = "Write a message…",
        .send = "Add message",
        .local_only = "No model connected · messages are kept until exit",
        .author = "You",
    };
}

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
            self.chat.view(c, .en);
        }
    };
    var harness: Harness = .{ .chat = .init(t.allocator) };
    defer harness.chat.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 1040, .h = 520 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&harness, Harness.draw));
    try tester.click("Write a message…");
    tester.typeText("first draft");
    try tester.click("New");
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
            chat.view(c, .en);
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
    try turn_state.apply(turn, .{ .tool_started = .{ .id = 8, .label = "Read metadata" } });
    try turn_state.apply(turn, .{ .permission_requested = .{ .id = 9, .summary = "Read notes" } });
    tester.frame(view);
    try t.expectEqual(heading, (try tester.node("Summary")).id);
    try tester.expectText("First result");
    try tester.expectText("Tool running");
    try tester.click("Deny");
    try t.expectEqual(agent.Reply{ .turn = turn, .id = 9, .decision = .deny }, turn_state.takeReply().?);
    try t.expect(turn_state.takeReply() == null);
    try turn_state.apply(turn, .{ .permission_requested = .{ .id = 10, .summary = "Read log" } });
    try turn_state.apply(turn, .{ .done = .canceled });
    tester.frame(view);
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
            chat.view(c, .en);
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
    _ = try chat.newSession();
    tester.frame(view);
    try tester.expectText("Write a message…");
    try t.expect(!tester.has("Review"));
}
