//! Session tabs share the document strip, but closing one never deletes its history.
const icons = @import("../presentation/agent_icons.zig");
const ui = @import("zigui_ui");
const Shell = @import("../../root.zig").Shell;
const sidebar = @import("sidebar.zig");
const tr = @import("autocode_i18n").localized;

pub fn draw(app: *Shell, c: *ui.Context) void {
    const chat = app.conversation.?;
    const th = c.theme;
    const prefs = &app.workspace.editor_settings;
    const left = prefs.choice(enum { left, right }, .tabs_close_position, null) == .left;
    const policy = prefs.choice(enum { always, hover, hidden }, .tabs_show_close_button, null);
    for (0..chat.sessions.items.len + 1) |index| {
        const session = chat.sessionAt(index);
        if (!session.tab_open) continue;
        c.keyInt(index);
        const group = ui.div(c).row().h(28).px(th.controls.inset).gap(2).itemsCenter().shrink(0).rounded(th.radius);
        defer group.end();
        const selected = app.active_tab == .chat and chat.active == index;
        const hovered = if (c.rectOf(group.id())) |r| r.contains(c.input.pointer) else false;
        if (selected or hovered) _ = group.bg(if (selected) th.tab_selected_background orelse th.surface else th.surface_hover);
        const show_close = !app.general.accessible_mode and (policy == .always or (policy == .hover and (selected or hovered)));
        const title = sidebar.sessionTitle(chat, c, app.locale, index, false);
        if (show_close and left and closeButton(app, c, index)) {
            app.closeConversation(c, index);
            return;
        }
        c.key("chat-tab");
        const tab = ui.div(c).row().maxW(210).hFull().gap(6).px(4).itemsCenter().clip().rounded(th.radius);
        const hit = tab.interact(.{ .name = title });
        c.node(tab.index).semantic = .{ .button = .{ .selected = selected } };
        if (hit.focused) _ = tab.border(th.focus, th.controls.focus_width);
        if (session.backend) |backend| {
            icons.draw(c, chat.icons, backend);
        } else ui.icon(c, .chat, null);
        ui.text(c, title, .{ .truncate = true });
        tab.end();
        if (hit.hovered or hit.focused) ui.tooltip(c, hit.id, sidebar.sessionTitle(chat, c, app.locale, index, true));
        if (show_close and !left and closeButton(app, c, index)) {
            app.closeConversation(c, index);
            return;
        }
        if (hit.clicked) {
            chat.select(index);
            app.revealConversation(c);
        }
    }
}

pub fn closeButton(app: *const Shell, c: *ui.Context, index: usize) bool {
    const prefix = tr(app.locale, "Close chat tab", "关闭对话标签页");
    const title = sidebar.sessionTitle(app.conversation.?, c, app.locale, index, false);
    const label = c.alloc().print("{s}: {s}", .{ prefix, title }) catch @panic("chat tab label");
    return ui.iconButton(c, "close-chat", label, .close, .{ .size = 20, .icon_size = 12 }).clicked;
}
