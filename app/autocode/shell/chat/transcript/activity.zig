//! Groups display-only engine events without hiding permission prompts or answers.
//! Interaction reference: autocode-dev/autocode crates/agent_chat/src/chat_view.rs.
const ui = @import("zigui_ui");
const Entry = @import("autocode_transcript").Entry;
const Locale = @import("autocode_i18n").Locale;
const tr = @import("autocode_i18n").localized;
const markdown = @import("../../editor/markdown/view.zig");

const header_height = 24;
const rail_width = 12;

pub fn includes(entry: Entry) bool {
    return entry == .thought or entry == .tool;
}

const Disclosure = struct { open: ?bool = null };

pub fn draw(c: *ui.Context, locale: Locale, id: ui.Id, entries: []const Entry, open_by_default: bool) void {
    var thoughts: usize = 0;
    var tools: usize = 0;
    var failed: usize = 0;
    var running = false;
    for (entries) |entry| switch (entry) {
        .thought => thoughts += 1,
        .tool => |tool| {
            tools += 1;
            failed += @intFromBool(tool.status == .failed);
            running = running or tool.status == .running;
        },
        else => unreachable,
    };
    const state = c.useState(Disclosure, id);
    const open = state.open orelse (open_by_default or running);
    const thought_label = tr(locale, "Thought process", "思考过程");
    const summary = groupSummary(c, locale, thought_label, thoughts, tools, failed);
    if (disclosure(c, "activity-group", summary, summary, open, null, null, c.theme.muted)) {
        state.open = !open;
        c.changed = true;
    }
    if (!open) return;

    const tree = ui.div(c).wFull().px(8);
    defer tree.end();
    var thought_index: usize = 0;
    for (entries, 0..) |*entry, i| {
        c.keyInt(i);
        const row = ui.div(c).row().wFull().gap(4);
        defer row.end();
        branch(c, i + 1 < entries.len);
        // Fill has zero flex basis without measuring wrapped text at zero width.
        const content = ui.div(c).wFull();
        defer content.end();
        const detail = c.useState(Disclosure, content.id());
        const expanded = detail.open orelse false;
        const th = c.theme;
        switch (entry.*) {
            .thought => |*doc| {
                thought_index += 1;
                const name = if (thoughts == 1 and tools == 0)
                    tr(locale, "Thought details", "思考详情")
                else if (thoughts == 1)
                    thought_label
                else
                    c.alloc().print("{s} {d}", .{ thought_label, thought_index }) catch @panic("activity label allocation");
                if (disclosure(c, "activity-thought", thought_label, name, expanded, .chat, null, th.muted)) {
                    detail.open = !expanded;
                    c.changed = true;
                }
                if (expanded) {
                    const body = ui.div(c).wFull().px(20).py(4).gap(4);
                    defer body.end();
                    markdown.renderBlocks(c, doc, .{ .locale = locale, .prose = .{ .size = th.font_size * 0.875 } });
                }
            },
            .tool => |tool| {
                const status = locale.text(switch (tool.status) {
                    .running => .tool_running,
                    .succeeded => .tool_succeeded,
                    .failed => .tool_failed,
                    .interrupted => .tool_interrupted,
                });
                const tint: ui.Color = if (tool.status != .failed) th.muted else if (th.text.r > 0.5) .hex(0xff9393) else .hex(0xb32e36);
                const label = c.alloc().print("{s} {s}", .{ tr(locale, "Tool", "工具"), tool.label }) catch @panic("activity label allocation");
                const preview = tool.input.len != 0 or tool.output.len != 0;
                if (disclosure(c, "activity-tool", label, label, if (preview) expanded else null, .terminal, status, tint)) {
                    detail.open = !expanded;
                    c.changed = true;
                }
                if (expanded and preview) {
                    const body = ui.div(c).wFull().px(20).py(4).gap(4);
                    defer body.end();
                    toolPreview(c, tr(locale, "Input", "输入"), tool.input);
                    toolPreview(c, tr(locale, "Output", "输出"), tool.output);
                }
            },
            else => unreachable,
        }
    }
}

fn groupSummary(c: *ui.Context, locale: Locale, thought_label: []const u8, thoughts: usize, tools: usize, failed: usize) []const u8 {
    const a = c.alloc();
    const zh = locale == .zh_cn;
    const thought_summary = switch (thoughts) {
        0 => "",
        1 => thought_label,
        else => (if (zh) a.print("思考了 {d} 次", .{thoughts}) else a.print("Thought {d} times", .{thoughts})) catch @panic("activity summary allocation"),
    };
    if (tools == 0) return thought_summary;
    const tool_summary = if (zh)
        a.print("调用了 {d} 个工具", .{tools}) catch @panic("activity summary allocation")
    else
        a.print("Called {d} tool{s}", .{ tools, if (tools == 1) "" else "s" }) catch @panic("activity summary allocation");
    const counts = if (thoughts == 0) tool_summary else a.print("{s} · {s}", .{ thought_summary, tool_summary }) catch @panic("activity summary allocation");
    if (failed == 0) return counts;
    return (if (zh) a.print("{s} · {d} 个失败", .{ counts, failed }) else a.print("{s} · {d} failed", .{ counts, failed })) catch @panic("activity summary allocation");
}

fn branch(c: *ui.Context, continues: bool) void {
    const rail = ui.div(c).w(rail_width).shrink(0);
    defer rail.end();
    if (continues) ui.div(c).w(1).hFull().bg(c.theme.border).end();
    const cv = ui.canvas(c, .{ .absolute = true, .width = .{ .px = rail_width }, .height = .{ .px = header_height } });
    cv.polyline(&.{ .{ .x = 0.5, .y = 0 }, .{ .x = 0.5, .y = 9 }, .{ .x = 3.5, .y = 12 }, .{ .x = rail_width, .y = 12 } }, .{ .color = c.theme.border });
}

fn toolPreview(c: *ui.Context, label: []const u8, value: []const u8) void {
    if (value.len == 0) return;
    ui.text(c, label, .{ .size = c.theme.font_size * 0.8, .color = c.theme.muted });
    ui.text(c, value, .{ .size = c.theme.font_size * 0.85, .mono = true, .wrap = true });
}

fn disclosure(c: *ui.Context, key: []const u8, label: []const u8, name: []const u8, open: ?bool, icon: ?ui.Icon, status: ?[]const u8, tint: ui.Color) bool {
    const th = c.theme;
    c.key(key);
    const row = ui.div(c).row().wFull().h(header_height).gap(6).px(2).itemsCenter().clip().rounded(th.radius);
    defer row.end();
    var clicked = false;
    if (open) |expanded| {
        const hit = row.interact(.{ .name = name });
        c.node(row.index).semantic = .{ .button = .{ .selected = expanded } };
        if (hit.hovered) _ = row.bg(th.surface_hover);
        if (hit.focused) _ = row.border(th.focus, th.controls.focus_width);
        if (icon == null) ui.iconColor(c, if (expanded) .chevron_down else .chevron_right, null, tint);
        clicked = hit.clicked;
    }
    if (icon) |glyph| ui.iconColor(c, glyph, null, tint);
    ui.text(c, label, .{ .size = th.font_size * 0.875, .color = tint, .truncate = true });
    if (status) |text| ui.text(c, text, .{ .size = th.font_size * 0.8, .color = tint, .truncate = true });
    if (icon != null) if (open) |expanded| ui.iconColor(c, if (expanded) .chevron_down else .chevron_right, null, tint);
    return clicked;
}
