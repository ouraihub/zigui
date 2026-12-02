//! Active transcript, permissions, and composer presentation.
const std = @import("std");
const ui = @import("zigui_ui");
const agent = @import("autocode_transcript");
const conversation = @import("conversation.zig");
const Conversation = conversation.Conversation;
const Session = conversation.Session;
const markdown_view = @import("markdown_view.zig");
const events = @import("autocode_agent_events");
const strings = @import("conversation_labels.zig");
const Locale = @import("autocode_i18n").Locale;
const labels = strings.labels;
const composer = @import("composer_input.zig");
const Command = @import("app_menu.zig").Command;

const content_width: f32 = 736;
const composer_radius: f32 = 22;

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
    const scroll_remaining = drawTranscript(session, c, locale, if (run) |r| r.stopping else false, self.compact_transcript, &self.intent);
    return if (session.kind == .local) drawComposer(self, session, c, locale, scroll_remaining, run, sources) else null;
}

fn drawTranscript(session: *Session, c: *ui.Context, locale: Locale, stopping: bool, compact: bool, intent: *?Conversation.Intent) f32 {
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
        _ = if (session.kind == .local) body.scrollYFollowEnd(reveal) else body.scrollY();
        _ = body.py(m.gap).gap(2 * m.gap);
        c.node(body.index).name = locale.text(.chat);
        c.node(body.index).semantic = .group;
        const remaining = c.scrollRemainingY(body.id());
        defer body.end();
        const entries = session.transcript.transcript();
        if (compact) {
            for (entries) |*entry| {
                if (!compactHidden(entry)) continue;
                const label = if (session.show_compact_details)
                    (if (locale == .zh_cn) "折叠活动详情" else "Collapse activity details")
                else
                    (if (locale == .zh_cn) "展开活动详情" else "Expand activity details");
                if (ui.button(c, label, .{ .key = "chat-compact-details", .variant = .ghost }).clicked) {
                    session.show_compact_details = !session.show_compact_details;
                    c.changed = true;
                }
                break;
            }
        }
        if (entries.len == 0) {
            ui.text(c, labels(locale).empty, .{ .color = th.muted, .wrap = true });
        } else for (entries, 0..) |*entry, index| {
            if (compact and !session.show_compact_details and compactHidden(entry)) continue;
            c.keyInt(index);
            const message = ui.div(c).wFull().gap(m.inset);
            defer message.end();
            if (renderEntry(c, locale, session.transcript.generation, stopping, entry)) |reply| intent.* = .{ .reply = reply };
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

fn compactHidden(entry: *const agent.Entry) bool {
    return switch (entry.*) {
        .tool => |item| item.status != .running,
        .permission => |item| item.status != .pending,
        else => false,
    };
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
    const pill = ui.div(c).wFull().p(m.gap).rounded(composer_radius)
        .border(th.border, m.stroke).bg(th.title_background orelse th.surface).clip();
    defer pill.end();
    const can_stop = if (run) |running| !running.stopping else false;
    // Leave room for the action row even when split or docked into a short pane.
    const line = @max(1, c.text.lineHeight(.{ .size = th.font_size }));
    const chrome = 10 * m.gap + 28 + (if (show_tail) @as(f32, 26) else 0);
    const available = sources.pane_height orelse c.size.h;
    const rows: u16 = @intFromFloat(std.math.clamp(@floor((available - chrome) / line), 1, 10));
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
    if (field.failed) session.submit_failed = true;
    if (field.action) |action| switch (action) {
        .command => |cmd| return cmd,
        .stop => {
            self.intent = .stop;
            return null;
        },
    };
    const actions = ui.div(c).row().wFull().px(m.gap).itemsCenter();
    defer actions.end();
    self.drawModels(c, locale, sources.providers, sources.picker_blocked);
    const info = ui.div(c).w(0).grow(1).clip();
    const phase = session.transcript.phase;
    const status = if (run != null and run.?.stopping)
        locale.text(.agent_stopping)
    else if (session.submit_failed)
        locale.text(.message_not_added)
    else if (session.model_rejected)
        locale.text(.agent_model_rejected)
    else if (session.source_failed)
        locale.text(.agent_source_unavailable)
    else if (session.missing_backend)
        locale.text(.agent_not_installed)
    else switch (phase) {
        .idle => if (session.backend == null) text.local_only else locale.text(if (self.agent_available) .agent_native else .agent_no_project),
        .running => locale.text(.agent_running),
        .waiting => locale.text(.permission_pending),
        .finished => |outcome| locale.text(outcomeMessage(outcome)),
    };
    ui.text(c, status, .{ .size = th.font_size * 0.75, .color = th.muted, .truncate = true });
    info.end();
    if (run) |active_run| {
        if (ui.iconButton(c, "conversation-stop", locale.text(.agent_stop), .close, .{
            .size = 28,
            .disabled = active_run.stopping,
        }).clicked) self.intent = .stop;
        return null;
    }
    const draft = std.mem.trim(u8, session.draft.text(), " \t\r\n");
    const live = session.backend != null;
    const can_run = self.agent_available and self.running == null;
    const can_add = draft.len != 0 and phase != .running and phase != .waiting and (!live or can_run);
    if (live and can_run and session.retry_enabled and phase == .finished and phase.finished != .completed) {
        if (ui.button(c, locale.text(.agent_retry), .{ .key = "conversation-retry", .truncate = true }).clicked) self.intent = .{ .retry = self.active };
    }
    const send = ui.iconButton(c, "conversation-send", if (live) locale.text(.agent_send) else text.send, .arrow_up, .{
        .size = 28,
        .disabled = !can_add,
        .selected = can_add,
    });
    if ((field.submitted or send.clicked) and can_add) {
        if (live) {
            self.intent = .{ .send = self.active };
        } else session.addLocal(draft);
        c.changed = true;
    }
    return null;
}

fn outcomeMessage(outcome: agent.Outcome) @import("autocode_i18n").Message {
    return switch (outcome) {
        .completed => .agent_completed,
        .canceled => .agent_canceled,
        .failed => .agent_failed,
        .timed_out => .agent_timed_out,
    };
}

fn renderEntry(c: *ui.Context, locale: Locale, turn: u64, stopping: bool, entry: *const agent.Entry) ?events.Reply {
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
                const allow = ui.button(c, locale.text(.permission_allow_once), .{ .key = "allow", .disabled = stopping });
                const deny = ui.button(c, locale.text(.permission_deny), .{ .key = "deny", .disabled = stopping });
                if (allow.clicked or deny.clicked) {
                    return .{ .turn = turn, .id = entry.permission.id, .decision = if (deny.clicked) .deny else .allow_once };
                }
            }
        },
    }
    return null;
}
