//! Shared provider workbench controls and localized status text.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("root.zig").Locale;
const Status = @import("page_types.zig").Status;

pub fn t(l: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (l == .zh_cn) zh else en;
}

pub fn title(c: *ui.Context, text: []const u8, scale: f32) void {
    ui.text(c, text, .{ .size = c.theme.font_size * scale, .weight = .semibold, .wrap = true });
}

pub fn note(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .color = c.theme.muted, .wrap = true });
}

pub fn caption(c: *ui.Context, label: []const u8) void {
    ui.text(c, label, .{ .size = c.theme.font_size * 0.875, .color = c.theme.muted });
}

pub fn section(c: *ui.Context) ui.Div {
    return ui.div(c).wFull().shrink(0).gap(6);
}

pub fn iconAction(c: *ui.Context, key: []const u8, label: []const u8, icon: ui.Icon, disabled: bool, full_width: bool) bool {
    c.key(key);
    const row = ui.div(c).row().h(26).shrink(0).px(3).gap(4).itemsCenter().rounded(4);
    defer row.end();
    _ = row.px(8).border(c.theme.border, c.theme.controls.stroke).bg(c.theme.surface);
    if (full_width) _ = row.wFull().justifyCenter();
    const it = row.interact(.{ .name = label, .focusable = !disabled });
    c.node(row.index).semantic = .{ .button = .{ .disabled = disabled } };
    if (!disabled and it.hovered) _ = row.bg(c.theme.surface_hover);
    if (it.focused) _ = row.border(c.theme.focus, c.theme.controls.focus_width);
    ui.icon(c, icon, null);
    ui.text(c, label, .{ .color = if (disabled) c.theme.muted else c.theme.text });
    return !disabled and it.clicked;
}

pub fn button(c: *ui.Context, key: []const u8, label: []const u8, disabled: bool) bool {
    return ui.button(c, label, .{ .key = key, .disabled = disabled }).clicked;
}

pub fn trimmed(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\n");
}

pub fn matches(text: []const u8, query: []const u8) bool {
    return std.ascii.findIgnoreCase(text, trimmed(query)) != null;
}

pub fn searchField(c: *ui.Context, key: []const u8, label: []const u8, buffer: *ui.EditBuffer, max_width: ?f32) void {
    c.key(key);
    const box = ui.div(c).row().w(0).grow(1).h(28).px(6).gap(3).itemsCenter().rounded(5).border(c.theme.border, c.theme.controls.stroke).clip();
    defer box.end();
    if (max_width) |width| _ = box.maxW(width);
    ui.icon(c, .search, null);
    const input = ui.div(c).w(0).grow(1);
    const m = c.theme.controls;
    c.theme.controls.gap = 3;
    _ = ui.textField(c, label, buffer, .{ .key = "query", .placeholder = label, .inset = true });
    c.theme.controls = m;
    input.end();
}

pub fn link(c: *ui.Context, key: []const u8, label: []const u8, disabled: bool) bool {
    c.key(key);
    const box = ui.div(c).h(24).px(3).justifyCenter().rounded(4);
    defer box.end();
    const hit = box.interact(.{ .name = label, .focusable = !disabled, .cursor = if (disabled) .arrow else .hand });
    c.node(box.index).semantic = .{ .button = .{ .disabled = disabled } };
    if (hit.focused) _ = box.border(c.theme.focus, c.theme.controls.focus_width);
    if (hit.hovered and !disabled) _ = box.bg(c.theme.surface_hover);
    ui.text(c, label, .{ .size = 12, .color = if (disabled) c.theme.muted else c.theme.accent });
    return hit.clicked and !disabled;
}

pub fn message(status: Status, l: Locale) ?[]const u8 {
    return switch (status) {
        .idle => null,
        .saved => t(l, "Changes saved.", "已保存更改。"),
        .detected => t(l, "Connection successful. Use Sync models to choose models to add.", "连接成功。使用同步模型选择要添加的模型。"),
        .synced => t(l, "Model list synchronized.", "模型列表已同步。"),
        .invalid_url => t(l, "Check the API URL and protocol.", "请检查 API 地址和协议。"),
        .request_failed => t(l, "Could not read models from this endpoint. Check the URL, API key and network connection.", "无法从此端点读取模型。请检查 URL、API 密钥和网络连接。"),
        .tls_failed => t(l, "TLS handshake failed. Check the server certificate chain and system trust settings.", "TLS 握手失败。请检查服务端证书链及系统信任设置。"),
        .storage_failed => t(l, "Could not save or load changes.", "无法保存或加载更改。"),
        .key_failed => t(l, "Could not protect or read this key.", "无法保护或读取此密钥。"),
        .key_origin_changed => t(l, "Remove stored keys before adding a new endpoint origin. The draft was kept.", "更换到新的线路来源前须先移除已存密钥。草稿已保留。"),
        .key_limit => t(l, "This provider reached its key limit.", "此服务商已达到密钥数量上限。"),
        .key_missing => t(l, "Save and enable an API key before checking the connection.", "请先保存并启用 API 密钥。"),
        .key_copied => t(l, "API key copied.", "已复制 API 密钥。"),
        .endpoint_copied => t(l, "API endpoint copied.", "已复制 API 地址。"),
        .clipboard_failed => t(l, "Could not copy the API endpoint.", "无法复制 API 地址。"),
        .model_id_copied => t(l, "Model ID copied.", "已复制模型 ID。"),
        .model_id_copy_failed => t(l, "Could not copy the model ID.", "无法复制模型 ID。"),
        .model_limit => t(l, "This provider reached its model limit.", "此服务商已达到模型数量上限。"),
        .catalog_changed => t(l, "Provider settings changed elsewhere. Reopen settings before trying again.", "服务商设置已在其他窗口修改。请重新打开设置后再试。"),
        .invalid_model_settings => t(l, "Check the model name, group and reasoning settings.", "请检查模型名称、分组和推理设置。"),
        .invalid_line_name => t(l, "Use a single-line endpoint name of at most 128 UTF-8 bytes.", "线路名称须为单行，且不超过 128 个 UTF-8 字节。"),
        .last_line => t(l, "The last endpoint cannot be removed.", "不能删除唯一的线路。"),
        .duplicate => t(l, "This entry already exists.", "此条目已存在。"),
        .invalid_input => t(l, "Enter a valid, nonempty value.", "请输入有效的非空值。"),
        .avatar_failed => t(l, "Could not read the avatar. Choose a PNG, JPEG, GIF, or ICO up to 512 KiB and 1024 pixels per side.", "无法读取头像。请选择不超过 512 KiB、边长不超过 1024 像素的 PNG、JPEG、GIF 或 ICO。"),
        .canceled => t(l, "Operation canceled.", "操作已取消。"),
    };
}
