//! Active transcript, scroll tracking and placement of the local composer.
const std = @import("std");
const ui = @import("zigui_ui");
const agent = @import("autocode_transcript");
const conversation = @import("../conversation.zig");
const Conversation = conversation.Conversation;
const Session = conversation.Session;
const markdown_view = @import("../../editor/markdown/view.zig");
const events = @import("autocode_agent_events");
const strings = @import("../presentation/labels.zig");
const Locale = @import("autocode_i18n").Locale;
const labels = strings.labels;
const composer = @import("../composer/input.zig");
const Command = @import("../../menus/app_menu.zig").Command;
const tr = @import("autocode_i18n").localized;
const activity = @import("activity.zig");
const content_width: f32 = 736;
const bar = @import("../composer/bar.zig");
const permission_card = @import("permission.zig");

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
    if (session.kind != .local) return null;
    return bar.draw(self, session, c, locale, content_width, scroll_remaining, run, sources);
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
                const phase = session.transcript.phase;
                const live = end == entries.len and (phase == .running or phase == .waiting);
                activity.draw(c, locale, message.id(), entries[index..end], !self.compact_transcript or live);
                index = end;
            } else {
                const options: markdown_view.Typography = .{
                    .locale = locale,
                    .actions = .{
                        .resources = self.markdown_resources,
                        .viewport = body.id(),
                        // The same slot can also host a thought disclosure after replay.
                        .jump = c.useState(
                            @import("../../editor/markdown/actions.zig").Jump,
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
        ui.text(c, locale.text(strings.outcomeMessage(session.transcript.phase.finished)), .{
            .color = th.muted,
        });
    }
    return scroll_remaining;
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
    switch (entry.*) {
        .user, .assistant => |*doc| {
            const author = if (entry.* == .user) labels(locale).author else locale.text(.agent_author);
            ui.text(c, author, .{ .color = th.accent, .weight = .semibold });
            markdown_view.renderBlocks(c, doc, options);
        },
        .permission => |permission| {
            return permission_card.draw(c, locale, turn, stopping, permission);
        },
        .thought, .tool => unreachable,
    }
    return null;
}
