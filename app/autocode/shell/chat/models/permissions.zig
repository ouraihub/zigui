//! Permission footer and subpage in the model picker.
//! Interaction reference: autocode-dev/autocode crates/agent_chat/src/model_picker.rs.
const ui = @import("zigui_ui");
const events = @import("autocode_agent_events");
const Locale = @import("autocode_i18n").Locale;
const Props = @import("catalog.zig").Props;
const tr = @import("autocode_i18n").localized;

pub const padding = 6;
pub const gap = 4;
const modes = [_]events.OmpPermission{ .ask, .accept_edits, .auto, .full_access };

pub fn height(c: *ui.Context, p: Props, header_h: f32, row_h: f32) f32 {
    return 2 * padding + header_h + c.theme.controls.stroke + 2 * gap + modes.len * row_h + noticeHeight(p, header_h);
}

fn noticeHeight(p: Props, header_h: f32) f32 {
    return if (p.deny_requests or p.permission_locked) header_h + gap else 0;
}

pub fn footer(c: *ui.Context, p: Props, row_h: f32) bool {
    const th = c.theme;
    ui.divider(c);
    const label = tr(p.locale, "Permissions", "权限");
    const enabled = p.backend == .omp;
    const mode = if (p.deny_requests) tr(p.locale, "Deny", "拒绝") else if (p.backend == .omp)
        permissionText(p.locale, p.permission).label
    else
        tr(p.locale, "Ask", "询问");
    c.key("chat-model-permissions");
    const row = ui.div(c).row().wFull().h(row_h).itemsCenter().px(padding).gap(gap).rounded(th.radius).clip();
    defer row.end();
    const hit = row.interact(.{ .name = label, .focusable = enabled, .cursor = if (enabled) .hand else .arrow });
    c.node(row.index).semantic = .{ .button = .{ .disabled = !enabled } };
    if (enabled and hit.hovered) _ = row.bg(th.surface_hover);
    if (hit.focused) _ = row.border(th.focus, th.controls.focus_width);
    ui.text(c, label, .{ .color = if (enabled) th.text else th.muted, .truncate = true });
    ui.spacer(c);
    ui.text(c, mode, .{ .color = if (p.backend == .omp and !p.deny_requests and p.permission == .full_access) danger(c) else th.muted, .truncate = true });
    if (enabled) ui.iconColor(c, .chevron_right, null, th.muted);
    return enabled and hit.clicked;
}

pub const Action = union(enum) { back, pick: events.OmpPermission };

pub fn page(c: *ui.Context, p: Props, panel_h: f32, header_h: f32, row_h: f32) ?Action {
    const th = c.theme;
    const heading = ui.div(c).row().wFull().h(header_h).gap(gap).itemsCenter();
    const back = ui.iconButton(c, "chat-permissions-back", tr(p.locale, "Back to models", "返回模型"), .chevron_left, .{ .size = header_h });
    ui.text(c, tr(p.locale, "Permissions", "权限"), .{});
    heading.end();
    if (back.clicked) return .back;
    if (c.input.keyPressed(.escape, .{})) {
        c.input.clearEvents();
        return .back;
    }
    if (c.focus == 0) c.setFocus(back.id);
    ui.divider(c);
    const disabled = p.permission_locked or p.deny_requests;
    if (disabled) {
        const notice = ui.div(c).wFull().h(header_h).shrink(0).justifyCenter().px(padding);
        ui.text(c, if (p.deny_requests)
            tr(p.locale, "Chat policy is set to Deny", "会话权限策略已设为拒绝")
        else
            tr(p.locale, "Trust the project to change permissions", "信任项目后可更改权限"), .{ .color = th.muted, .truncate = true });
        notice.end();
    }
    const list = ui.scrollArea(c, "chat-permission-options", panel_h - 2 * padding - header_h - th.controls.stroke - 2 * gap - noticeHeight(p, header_h));
    defer list.end();
    for (modes) |mode| {
        const text = permissionText(p.locale, mode);
        const ink = if (disabled) th.muted else if (mode == .full_access) danger(c) else th.text;
        const selected = !p.deny_requests and p.permission == mode;
        c.key(@tagName(mode));
        const row = ui.div(c).row().wFull().h(row_h).shrink(0).itemsCenter().px(padding).gap(gap).rounded(th.radius).clip();
        defer row.end();
        const hit = row.interact(.{ .name = text.label, .focusable = !disabled, .cursor = if (disabled) .arrow else .hand });
        c.node(row.index).semantic = .{ .button = .{ .selected = selected, .disabled = disabled } };
        if (selected) _ = row.bg(th.tab_selected_background orelse th.surface_pressed) else if (hit.hovered and !disabled) _ = row.bg(th.surface_hover);
        if (hit.focused) _ = row.border(th.focus, th.controls.focus_width);
        const labels = ui.div(c).w(0).grow(1);
        ui.text(c, text.label, .{ .color = ink, .truncate = true });
        ui.text(c, text.description, .{ .size = th.font_size * 0.85, .color = th.muted, .truncate = true });
        labels.end();
        if (selected) ui.iconColor(c, .check, null, th.muted);
        if (hit.clicked and !disabled) return .{ .pick = mode };
    }
    return null;
}

fn danger(c: *const ui.Context) ui.Color {
    return if (c.theme.text.r > 0.5) .hex(0xff9393) else .hex(0xb32e36);
}

fn permissionText(l: Locale, mode: events.OmpPermission) struct { label: []const u8, description: []const u8 } {
    return switch (mode) {
        .ask => .{ .label = tr(l, "Ask", "询问"), .description = tr(l, "Ask before commands and file edits", "执行命令或编辑文件前询问") },
        .accept_edits => .{ .label = tr(l, "Accept edits", "接受编辑"), .description = tr(l, "Allow edits; ask before commands", "允许编辑文件，执行命令前询问") },
        .auto => .{ .label = tr(l, "Auto", "自动"), .description = tr(l, "Use OMP's permission settings", "遵循 OMP 自身的权限设置") },
        .full_access => .{ .label = tr(l, "Full access", "完全访问"), .description = tr(l, "Skip tool approval. Not sandboxed.", "跳过工具审批，不提供沙箱") },
    };
}
