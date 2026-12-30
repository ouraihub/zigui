//! Composition controls and submission intents for the active local session.
const std = @import("std");
const events = @import("autocode_agent_events");
const ui = @import("zigui_ui");
const locale_text = @import("autocode_i18n");
const Locale = locale_text.Locale;
const tr = locale_text.localized;
const conversation = @import("../conversation.zig");
const Conversation = conversation.Conversation;
const Session = conversation.Session;
const Command = @import("../../menus/app_menu.zig").Command;
const strings = @import("../presentation/labels.zig");
const labels = strings.labels;
const composer = @import("input.zig");
const composer_radius: f32 = 22;
const action_size: f32 = 28;

pub fn draw(
    self: *Conversation,
    session: *Session,
    c: *ui.Context,
    locale: Locale,
    content_width: f32,
    scroll_remaining: f32,
    run: ?Conversation.Run,
    sources: composer.Sources,
) ?Command {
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
    const catalog = @import("../models/catalog.zig");
    const provider = catalog.sessionSource(session.backend, session.source, sources.providers);
    const source_ready = session.backend != .embedded or catalog.selectedRow(.{
        .locale = locale,
        .backend = .embedded,
        .managed = provider,
        .selection = session.model,
    }) != null;
    const status = if (!source_ready and run == null)
        locale.text(.agent_source_unavailable)
    else
        composerStatus(self, session, c, locale, run);
    if (status) |notice| {
        const row = ui.div(c).row().wFull().gap(m.gap).itemsCenter();
        defer row.end();
        const caption: ui.TextOptions = .{ .size = th.font_size * 0.80, .color = th.muted, .truncate = true };
        ui.text(c, notice, caption);
        if (run) |current| if (current.started_ms) |started| {
            const elapsed = c.time_ms -| started;
            const seconds = elapsed / 1000;
            const next: u32 = @intCast(1000 - elapsed % 1000);
            c.frame_after_ms = @min(c.frame_after_ms orelse next, next);
            if (seconds < 60) {
                if (locale == .zh_cn) ui.textf(c, caption, "{d} 秒", .{seconds}) else ui.textf(c, caption, "{d}s", .{seconds});
            } else {
                if (locale == .zh_cn) ui.textf(c, caption, "{d} 分 {d} 秒", .{ seconds / 60, seconds % 60 }) else ui.textf(c, caption, "{d}m {d}s", .{ seconds / 60, seconds % 60 });
            }
        };
    }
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
    const add = ui.iconButton(c, "conversation-reference", add_label, .plus, .{
        .size = action_size,
        .disabled = field.field.composing,
    });
    ui.tooltip(c, add.id, add_label);
    if (add.clicked) {
        c.setFocus(field.field.id);
        session.completion.reference_requested = true;
        c.changed = true;
    }
    self.drawModels(c, locale, provider, sources.picker_blocked);
    ui.spacer(c);
    if (self.dictation) {
        const voice_label = tr(locale, "Windows voice typing", "Windows 语音输入");
        const mic = ui.iconButton(c, "conversation-dictation", voice_label, .microphone, .{
            .size = action_size,
            .disabled = field.field.composing,
        });
        ui.tooltip(c, mic.id, tr(
            locale,
            "Windows voice typing (Win+H; normally uses online recognition)",
            "Windows 语音输入（Win+H；通常使用在线识别）",
        ));
        if (mic.clicked) {
            c.setFocus(field.field.id);
            self.dictation_target = field.field.id;
            session.dictation_failed = false;
        }
    }
    if (run) |active_run| {
        if (primaryAction(
            c,
            "conversation-stop",
            locale.text(.agent_stop),
            true,
            !active_run.stopping,
        ))
            self.intent = .stop;
        return null;
    }
    const draft = std.mem.trim(u8, session.draft.text(), " \t\r\n");
    const live = session.backend != null;
    const phase = session.transcript.phase;
    const can_run = source_ready and self.agent_availability == .ready and self.running == null;
    const can_add = draft.len != 0 and phase != .running and phase != .waiting and
        (!live or can_run);
    if (live and can_run and session.retry_enabled and
        phase == .finished and phase.finished != .completed)
    {
        if (ui.button(c, locale.text(.agent_retry), .{
            .key = "conversation-retry",
            .truncate = true,
        }).clicked) self.intent = .{ .retry = self.active };
    }
    const sent = primaryAction(
        c,
        "conversation-send",
        if (live) locale.text(.agent_send) else text.send,
        false,
        can_add,
    );
    if ((field.submitted or sent) and can_add and self.dictation_target == null and !add.clicked) {
        if (live) {
            self.intent = .{ .send = self.active };
        } else session.addLocal(draft);
        c.changed = true;
    }
    return null;
}

fn primaryAction(
    c: *ui.Context,
    key: []const u8,
    label: []const u8,
    stop: bool,
    enabled: bool,
) bool {
    const th = c.theme;
    c.key(key);
    const button = ui.div(c).size(action_size, action_size)
        .shrink(0).center().rounded(action_size / 2);
    defer button.end();
    const hit = button.interact(.{
        .name = label,
        .focusable = enabled,
        .cursor = if (enabled) .hand else .arrow,
    });
    c.node(button.index).semantic = .{ .button = .{ .disabled = !enabled } };
    const alpha: f32 = if (!enabled) 0.35 else if (hit.hovered or hit.pressed) 0.85 else 1;
    _ = button.bg(th.text.withAlpha(alpha));
    if (hit.focused and enabled) _ = button.border(th.focus, th.controls.focus_width);
    const ink = th.title_background orelse th.surface;
    if (stop) {
        ui.div(c).size(9, 9).rounded(2).bg(ink).end();
    } else ui.iconColor(c, .arrow_up, null, ink);
    return hit.clicked and enabled;
}

fn composerStatus(
    self: *const Conversation,
    session: *const Session,
    c: *ui.Context,
    locale: Locale,
    run: ?Conversation.Run,
) ?[]const u8 {
    if (session.dictation_failed) return tr(
        locale,
        "Could not open Windows voice typing. Focus the draft and press Win+H.",
        "无法打开 Windows 语音输入。请聚焦草稿后按 Win+H。",
    );
    if (run != null and run.?.stopping) return locale.text(.agent_stopping);
    if (session.submit_failed) return locale.text(.message_not_added);
    if (session.model_rejected) return locale.text(.agent_model_rejected);
    if (session.source_failed) return locale.text(.agent_source_unavailable);
    if (session.missing_backend) return locale.text(.agent_not_installed);
    const phase = session.transcript.phase;
    if (session.backend != null and (phase == .idle or phase == .finished) and
        (session.draft.text().len != 0 or (phase == .finished and phase.finished != .completed and session.retry_enabled)))
    {
        if (self.agent_availability != .ready) return locale.text(switch (self.agent_availability) {
            .ready => unreachable,
            .restricted_workspace => .agent_workspace_restricted,
            .missing_directory => .agent_no_project,
            .engine_busy => .agent_engine_busy,
            .unavailable => .chat_unavailable,
        });
    }
    return switch (phase) {
        .idle => if (session.backend == null) labels(locale).local_only else null,
        .running => if (session.backend == .omp) switch (session.transcript.progress) {
            .preparing => tr(locale, "Preparing OMP…", "正在准备 OMP…"),
            .awaiting_reply => tr(locale, "Waiting for the first reply…", "正在等待回复首字…"),
            .responding => tr(locale, "Receiving reply…", "正在接收回复…"),
            .retrying => |retry| retryStatus(c, locale, retry),
        } else locale.text(.agent_running),
        .waiting => locale.text(.permission_pending),
        .finished => |outcome| locale.text(strings.outcomeMessage(outcome)),
    };
}

fn retryStatus(c: *ui.Context, locale: Locale, retry: events.Progress.Retry) []const u8 {
    const args = .{ retry.attempt, retry.max_attempts };
    const a = c.alloc();
    return (switch (locale) {
        .en => a.print("OMP retrying ({d}/{d})…", args),
        .zh_cn => a.print("OMP 正在重试（{d}/{d}）…", args),
    }) catch tr(locale, "OMP retrying…", "OMP 正在重试…");
}
