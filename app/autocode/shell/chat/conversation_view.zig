//! Active transcript, permissions, and composer presentation.
const std = @import("std");
const ui = @import("zigui_ui");
const agent = @import("autocode_transcript");
const conversation = @import("conversation.zig");
const Conversation = conversation.Conversation;
const Session = conversation.Session;
const markdown_view = @import("../editor/markdown_view.zig");
const events = @import("autocode_agent_events");
const strings = @import("conversation_labels.zig");
const Locale = @import("autocode_i18n").Locale;
const labels = strings.labels;
const composer = @import("composer_input.zig");
const Command = @import("../menus/app_menu.zig").Command;
const tr = @import("../settings/settings_content.zig").localized;
const activity = @import("conversation_activity.zig");
const content_width: f32 = 736;
const composer_radius: f32 = 22;
const action_size: f32 = 28;

/// Draws the active transcript and, for local sessions, its editable composer.
pub fn draw(self: *Conversation, c: *ui.Context, locale: Locale, sources: composer.Sources) ?Command {
    const m = c.theme.controls;
    const session = self.sessionAtMut(self.active);
    c.keyInt(self.active);
    const run = if (self.running != null and self.running.?.session == self.active) self.running else null;
    const outer = ui.div(c).wFull().h(0).grow(1).px(2 * m.gap).py(m.gap)
        .gap(m.gap).itemsCenter().clip();
    c.node(outer.index).style.padding.bottom = 4 * m.gap;
    defer outer.end();
    const scroll_remaining = drawTranscript(
        self,
        session,
        c,
        locale,
        if (run) |r| r.stopping else false,
    );
    return if (session.kind == .local) drawComposer(self, session, c, locale, scroll_remaining, run, sources) else null;
}

fn drawTranscript(
    self: *Conversation,
    session: *Session,
    c: *ui.Context,
    locale: Locale,
    stopping: bool,
) f32 {
    const th = c.theme;
    const m = th.controls;
    if (session.kind != .local) {
        const label: @import("autocode_i18n").Message = if (session.kind == .codex_replay)
            .codex_replay_read_only
        else
            .codex_replay_failed;
        const notice = ui.div(c).wFull().maxW(content_width);
        defer notice.end();
        ui.text(c, locale.text(label), .{ .color = th.muted, .wrap = true });
    }
    const scroll_remaining = blk: {
        const reveal = session.reveal_end;
        session.reveal_end = false;
        const body = ui.div(c).wFull().maxW(content_width).h(0).grow(1);
        _ = if (session.kind == .local and session.reveal_message == null) body.scrollYFollowEnd(reveal) else body.scrollY();
        _ = body.py(m.gap).gap(2 * m.gap);
        c.node(body.index).name = locale.text(.chat);
        c.node(body.index).semantic = .group;
        const remaining = c.scrollRemainingY(body.id());
        defer body.end();
        const entries = session.transcript.transcript();
        if (entries.len == 0) ui.text(c, labels(locale).empty, .{ .color = th.muted, .wrap = true });
        var index: usize = 0;
        while (index < entries.len) {
            const entry = &entries[index];
            c.keyInt(index);
            const message = ui.div(c).wFull().gap(m.inset);
            defer message.end();
            if (session.reveal_message == index) {
                if (c.revealScrollChild(body.id(), message.id())) session.reveal_message = null else c.changed = true;
            }
            if (activity.includes(entry.*)) {
                var end = index + 1;
                while (end < entries.len and end != session.transcript.start_index and activity.includes(entries[end])) : (end += 1) {}
                activity.draw(c, locale, message.id(), entries[index..end], self.compact_transcript);
                index = end;
            } else {
                const options: markdown_view.Typography = .{
                    .locale = locale,
                    .actions = .{
                        .resources = self.markdown_resources,
                        .viewport = body.id(),
                        // The same slot can also host a thought disclosure after replay.
                        .jump = c.useState(
                            @import("../editor/markdown_actions.zig").Jump,
                            message.id() ^ 0xf327_8672_fa14_eba3,
                        ),
                    },
                };
                if (renderEntry(c, options, session.transcript.generation, stopping, entry)) |reply|
                    self.intent = .{ .reply = reply };
                if (session.kind == .local and (entry.* == .user or entry.* == .assistant)) {
                    const saved = std.mem.indexOfScalar(usize, session.saved.items, index) != null;
                    const label = tr(locale, "Save message", "收藏消息");
                    if (ui.iconButton(c, "save-chat-message", label, .bookmark, .{ .size = 20, .icon_size = 12, .selected = saved }).clicked) {
                        session.toggleSaved(index) catch c.log.warn("app.conversation.bookmark_failed", .{});
                    }
                }
                index += 1;
            }
        }
        break :blk remaining;
    };
    if (session.kind == .codex_replay) {
        ui.text(c, locale.text(outcomeMessage(session.transcript.phase.finished)), .{
            .color = th.muted,
        });
    }
    return scroll_remaining;
}

fn drawComposer(self: *Conversation, session: *Session, c: *ui.Context, locale: Locale, scroll_remaining: f32, run: ?Conversation.Run, sources: composer.Sources) ?Command {
    const text = labels(locale);
    const th = c.theme;
    const m = th.controls;
    const frame = ui.div(c).wFull().maxW(content_width).shrink(0);
    defer frame.end();
    const show_tail = scroll_remaining > 2 * m.gap;
    const tail_clicked = show_tail and ui.iconButton(
        c,
        "conversation-tail",
        locale.text(.agent_latest),
        .chevron_down,
        .{ .size = 26 },
    ).clicked;
    if (tail_clicked) {
        session.reveal_end = true;
        c.changed = true;
    }
    const status = composerStatus(self, session, locale, run);
    if (status) |notice| ui.text(c, notice, .{ .size = th.font_size * 0.80, .color = th.muted, .truncate = true });
    const pill = ui.div(c).wFull().gap(2).py(10).rounded(composer_radius)
        .border(th.border, m.stroke).bg(th.title_background orelse th.surface).clip();
    defer pill.end();
    const can_stop = if (run) |running| !running.stopping else false;
    const line = @max(1, th.font_size * composer.line_height);
    const chrome = 7 * m.gap + action_size + 26 +
        (if (show_tail) @as(f32, 26) else 0) + (if (status != null) line else 0);
    const available = sources.pane_height orelse c.size.h;
    const rows: u16 = @intFromFloat(std.math.clamp(@floor((available - chrome) / line), 1, 10));
    const text_area = ui.div(c).wFull().px(18).py(2);
    const field = composer.draw(
        c,
        &session.completion,
        &session.draft,
        text.composer,
        locale,
        pill.id(),
        self.submit,
        sources,
        can_stop,
        rows,
    );
    text_area.end();
    if (field.field.changed) session.dictation_failed = false;
    if (field.failed) session.submit_failed = true;
    if (field.action) |action| switch (action) {
        .command => |cmd| return cmd,
        .stop => {
            self.intent = .stop;
            return null;
        },
    };
    const actions = ui.div(c).row().wFull().h(action_size).px(12).gap(8).itemsCenter();
    defer actions.end();
    const add_label = tr(locale, "Reference a project file", "引用项目文件");
    const add = ui.iconButton(c, "conversation-reference", add_label, .plus, .{ .size = action_size, .disabled = field.field.composing });
    ui.tooltip(c, add.id, add_label);
    if (add.clicked) {
        c.setFocus(field.field.id);
        session.completion.reference_requested = true;
        c.changed = true;
    }
    self.drawModels(c, locale, sources.providers, sources.picker_blocked);
    ui.spacer(c);
    if (self.dictation) {
        const voice_label = tr(locale, "Windows voice typing", "Windows 语音输入");
        const mic = ui.iconButton(c, "conversation-dictation", voice_label, .microphone, .{ .size = action_size, .disabled = field.field.composing });
        ui.tooltip(c, mic.id, tr(locale, "Windows voice typing (Win+H; normally uses online recognition)", "Windows 语音输入（Win+H；通常使用在线识别）"));
        if (mic.clicked) {
            c.setFocus(field.field.id);
            self.dictation_target = field.field.id;
            session.dictation_failed = false;
        }
    }
    if (run) |active_run| {
        if (primaryAction(c, "conversation-stop", locale.text(.agent_stop), true, !active_run.stopping)) self.intent = .stop;
        return null;
    }
    const draft = std.mem.trim(u8, session.draft.text(), " \t\r\n");
    const live = session.backend != null;
    const phase = session.transcript.phase;
    const can_run = self.agent_available and self.running == null;
    const can_add = draft.len != 0 and phase != .running and phase != .waiting and (!live or can_run);
    if (live and can_run and session.retry_enabled and phase == .finished and phase.finished != .completed) {
        if (ui.button(c, locale.text(.agent_retry), .{ .key = "conversation-retry", .truncate = true }).clicked) self.intent = .{ .retry = self.active };
    }
    const sent = primaryAction(c, "conversation-send", if (live) locale.text(.agent_send) else text.send, false, can_add);
    if ((field.submitted or sent) and can_add and self.dictation_target == null and !add.clicked) {
        if (live) {
            self.intent = .{ .send = self.active };
        } else session.addLocal(draft);
        c.changed = true;
    }
    return null;
}

fn primaryAction(c: *ui.Context, key: []const u8, label: []const u8, stop: bool, enabled: bool) bool {
    const th = c.theme;
    c.key(key);
    const button = ui.div(c).size(action_size, action_size).shrink(0).center().rounded(action_size / 2);
    defer button.end();
    const hit = button.interact(.{ .name = label, .focusable = enabled, .cursor = if (enabled) .hand else .arrow });
    c.node(button.index).semantic = .{ .button = .{ .disabled = !enabled } };
    _ = button.bg(th.text.withAlpha(if (!enabled) 0.35 else if (hit.hovered or hit.pressed) 0.85 else 1));
    if (hit.focused and enabled) _ = button.border(th.focus, th.controls.focus_width);
    const ink = th.title_background orelse th.surface;
    if (stop) ui.div(c).size(9, 9).rounded(2).bg(ink).end() else ui.iconColor(c, .arrow_up, null, ink);
    return hit.clicked and enabled;
}

fn composerStatus(self: *const Conversation, session: *const Session, locale: Locale, run: ?Conversation.Run) ?[]const u8 {
    if (session.dictation_failed) return tr(locale, "Could not open Windows voice typing. Focus the draft and press Win+H.", "无法打开 Windows 语音输入。请聚焦草稿后按 Win+H。");
    if (run != null and run.?.stopping) return locale.text(.agent_stopping);
    if (session.submit_failed) return locale.text(.message_not_added);
    if (session.model_rejected) return locale.text(.agent_model_rejected);
    if (session.source_failed) return locale.text(.agent_source_unavailable);
    if (session.missing_backend) return locale.text(.agent_not_installed);
    return switch (session.transcript.phase) {
        .idle => if (session.backend == null) labels(locale).local_only else if (!self.agent_available and session.draft.text().len != 0) locale.text(.agent_no_project) else null,
        .running => locale.text(.agent_running),
        .waiting => locale.text(.permission_pending),
        .finished => |outcome| locale.text(outcomeMessage(outcome)),
    };
}

fn outcomeMessage(outcome: agent.Outcome) @import("autocode_i18n").Message {
    return switch (outcome) {
        .completed => .agent_completed,
        .canceled => .agent_canceled,
        .failed => .agent_failed,
        .timed_out => .agent_timed_out,
    };
}

fn renderEntry(
    c: *ui.Context,
    options: markdown_view.Typography,
    turn: u64,
    stopping: bool,
    entry: *const agent.Entry,
) ?events.Reply {
    const locale = options.locale;
    const th = c.theme;
    const m = th.controls;
    switch (entry.*) {
        .user, .assistant => |*doc| {
            const author = if (entry.* == .user) labels(locale).author else locale.text(.agent_author);
            ui.text(c, author, .{ .color = th.accent, .weight = .semibold });
            markdown_view.renderBlocks(c, doc, options);
        },
        .permission => |permission| {
            const card = ui.div(c).wFull().p(m.gap).gap(m.inset).rounded(th.radius)
                .border(th.border, m.stroke).bg(th.surface);
            defer card.end();
            const status = locale.text(switch (permission.status) {
                .pending => .permission_pending,
                .allowed => .permission_allowed,
                .denied => .permission_denied,
                .expired => .permission_expired,
            });
            ui.text(c, status, .{ .color = th.muted, .weight = .semibold });
            ui.text(c, entry.text(), .{ .wrap = true });
            if (permission.status == .pending) {
                const row = ui.div(c).row().wFull().gap(m.gap).itemsCenter();
                defer row.end();
                const allow = ui.button(c, locale.text(.permission_allow_once), .{ .key = "allow", .disabled = stopping });
                const deny = ui.button(c, locale.text(.permission_deny), .{ .key = "deny", .disabled = stopping });
                if (allow.clicked or deny.clicked) {
                    return .{ .turn = turn, .id = permission.id, .decision = if (deny.clicked) .deny else .allow_once };
                }
            }
        },
        .thought, .tool => unreachable,
    }
    return null;
}
