//! Groups display-only engine events without hiding permission prompts or answers.
const std = @import("std");
const ui = @import("zigui_ui");
const Entry = @import("autocode_transcript").Entry;
const Locale = @import("autocode_i18n").Locale;
const tr = @import("../settings/settings_content.zig").localized;

pub fn includes(entry: Entry) bool {
    return entry == .thought or entry == .tool;
}

const Disclosure = struct { open: ?bool = null };

pub fn draw(c: *ui.Context, locale: Locale, id: ui.Id, entries: []const Entry, compact: bool) void {
    const th = c.theme;
    var tools: usize = 0;
    var active = false;
    var thought = false;
    for (entries) |entry| switch (entry) {
        .tool => |item| {
            tools += 1;
            active = active or item.status == .running;
        },
        .thought => thought = true,
        else => unreachable,
    };
    const state = c.useState(Disclosure, id);
    const open = state.open orelse (!compact or active);
    const thought_label = tr(locale, "Thought process", "思考过程");
    const tool_summary = if (tools == 0) "" else if (locale == .zh_cn)
        c.alloc().print("调用了 {d} 个工具", .{tools}) catch @panic("activity summary allocation")
    else
        c.alloc().print("Called {d} tool{s}", .{ tools, if (tools == 1) "" else "s" }) catch @panic("activity summary allocation");
    const summary = if (!thought) tool_summary else if (tools == 0) thought_label else c.alloc().print("{s} · {s}", .{ thought_label, tool_summary }) catch @panic("activity summary allocation");
    if (disclosure(c, "activity-group", summary, open, false)) state.open = !open;
    if (!open) return;

    const tree = ui.div(c).row().wFull().px(8).gap(8);
    defer tree.end();
    ui.div(c).w(1).hFull().shrink(0).bg(th.border).end();
    // Measure wrapping details at their allotted width, not at a fixed zero width.
    const rows = ui.div(c).wFull().gap(2);
    defer rows.end();
    for (entries, 0..) |*entry, i| {
        c.keyInt(i);
        const row = ui.div(c).wFull();
        defer row.end();
        switch (entry.*) {
            .thought => |*doc| {
                const detail = c.useState(Disclosure, row.id());
                const expanded = detail.open orelse false;
                const label = if (tools == 0) tr(locale, "Thought details", "思考详情") else thought_label;
                if (disclosure(c, "activity-thought", label, expanded, true)) detail.open = !expanded;
                if (expanded) {
                    const body = ui.div(c).wFull().px(24).py(4);
                    defer body.end();
                    ui.text(c, doc.source(), .{ .size = th.font_size * 0.875, .color = th.muted, .wrap = true });
                }
            },
            .tool => |tool| {
                const status = locale.text(switch (tool.status) {
                    .running => .tool_running,
                    .succeeded => .tool_succeeded,
                    .failed => .tool_failed,
                    .interrupted => .tool_interrupted,
                });
                const line = ui.div(c).row().wFull().h(22).gap(6).itemsCenter().clip();
                defer line.end();
                ui.iconColor(c, .terminal, null, th.muted);
                ui.text(c, tool.label, .{ .size = th.font_size * 0.875, .truncate = true });
                ui.text(c, status, .{ .size = th.font_size * 0.80, .color = th.muted, .truncate = true });
            },
            else => unreachable,
        }
    }
}

fn disclosure(c: *ui.Context, key: []const u8, label: []const u8, open: bool, thought: bool) bool {
    const th = c.theme;
    c.key(key);
    const row = ui.div(c).row().wFull().h(24).gap(6).px(2).itemsCenter().clip().rounded(th.radius);
    defer row.end();
    const hit = row.interact(.{ .name = label });
    c.node(row.index).semantic = .{ .button = .{ .selected = open } };
    if (hit.hovered) _ = row.bg(th.surface_hover);
    if (hit.focused) _ = row.border(th.focus, th.controls.focus_width);
    ui.iconColor(c, if (open) .chevron_down else .chevron_right, null, th.muted);
    if (thought) ui.iconColor(c, .chat, null, th.muted);
    ui.text(c, label, .{ .size = th.font_size * 0.875, .color = th.muted, .truncate = true });
    return hit.clicked;
}
