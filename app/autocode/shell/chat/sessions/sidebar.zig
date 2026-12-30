//! Session selection, search, and the new-chat popup.
const std = @import("std");
const ui = @import("zigui_ui");
const Conversation = @import("../conversation.zig").Conversation;
const events = @import("autocode_agent_events");
const agent_icons = @import("../presentation/agent_icons.zig");
const strings = @import("../presentation/labels.zig");
const Locale = @import("autocode_i18n").Locale;
const labels = strings.labels;
const backendLabel = strings.backendLabel;
const tr = @import("autocode_i18n").localized;

pub fn sessionTitle(self: *const Conversation, c: *ui.Context, locale: Locale, index: usize, qualified: bool) []const u8 {
    const session = self.sessionAt(index);
    if (session.kind == .codex_replay) return locale.text(.codex_replay);
    if (session.kind == .replay_failed) return locale.text(.codex_replay_failed);
    const backend_name = if (session.backend) |backend| backendLabel(locale, backend) else null;
    const title = session.title_override orelse blk: {
        for (session.transcript.transcript()) |*entry| {
            if (entry.* != .user) continue;
            const line = std.mem.sliceTo(entry.text(), '\n');
            var end = @min(line.len, 96);
            while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
            const trimmed = std.mem.trim(u8, line[0..end], " \t\r");
            if (trimmed.len != 0) break :blk trimmed;
        }
        return c.alloc().print("{s} {d}", .{ backend_name orelse labels(locale).conversation, index + 1 }) catch @panic("conversation title");
    };
    if (qualified) if (backend_name) |name| return c.alloc().print("{s} · {s}", .{ name, title }) catch @panic("conversation title");
    return title;
}

pub fn newMenu(self: *Conversation, c: *ui.Context, locale: Locale, in_sidebar: bool) bool {
    const open = if (in_sidebar) &self.sidebar_menu else &self.central_menu;
    const trigger = ui.iconButton(c, "conversation-new", locale.text(if (in_sidebar) .agent_new_chat else .new_chat), .plus, .{ .size = 24, .selected = open.* });
    if (trigger.clicked) open.* = true;
    const m = c.theme.controls;
    const row_h = @max(28, c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * m.button_pad_y);
    var choices: [5]?events.Backend = @splat(null);
    var len: usize = 0;
    const configured = if (self.default_backend == .embedded) null else self.default_backend;
    const default_choice = if (configured) |engine| if (self.enabled_backends[@backingInt(engine)]) engine else blk: {
        for (std.enums.values(events.Backend)) |candidate| {
            if (candidate != .embedded and self.enabled_backends[@backingInt(candidate)]) break :blk candidate;
        }
        break :blk null;
    } else null;
    if (default_choice) |engine| choices[len] = engine;
    if (default_choice != null) len += 1;
    for (std.enums.values(events.Backend)) |engine| {
        if (!self.enabled_backends[@backingInt(engine)] or (default_choice != null and engine == default_choice.?)) continue;
        choices[len] = engine;
        len += 1;
    }
    choices[len] = null;
    len += 1;
    const count: f32 = @floatFromInt(len);
    const popup = ui.menu(c, "new-agent-chat", open, trigger.id, .{ .w = 190, .h = count * row_h + 2 * m.gap }) orelse {
        ui.tooltip(c, trigger.id, locale.text(.agent_new_chat));
        return false;
    };
    defer popup.end();
    popup.setName(locale.text(.agent_new_chat));
    _ = popup.panel.gap(0).scrollY();
    var rows: [5]ui.Id = undefined;
    var focused: ?usize = null;
    for (choices[0..len], 0..) |choice, index| {
        c.keyInt(index);
        const row = ui.div(c).row().wFull().h(row_h).px(m.gap).gap(m.gap).itemsCenter().rounded(c.theme.radius);
        defer row.end();
        const name = if (index == 0 and default_choice != null)
            locale.text(.new_chat)
        else if (choice) |engine| backendLabel(locale, engine) else locale.text(.agent_local);
        const it = row.interact(.{ .name = name });
        c.node(row.index).semantic = .{ .button = .{} };
        rows[index] = it.id;
        if (it.focused) focused = index;
        if (it.hovered or it.focused) _ = row.bg(c.theme.surface_hover);
        if (choice) |engine| agent_icons.draw(c, self.icons, engine) else ui.icon(c, .chat, null);
        ui.text(c, name, .{ .truncate = true });
        if (it.clicked and startChat(self, c, choice)) {
            popup.dismiss();
            return true;
        }
    }
    if (c.input.preedit == null and c.input.ime_commit == null) {
        const index = focused orelse 0;
        if (c.input.keyPressed(.down, .{})) c.setFocus(rows[(index + 1) % len]) else if (c.input.keyPressed(.up, .{})) c.setFocus(rows[(index + len - 1) % len]) else if (focused == null) c.setFocus(rows[0]);
    }
    return false;
}

fn startChat(self: *Conversation, c: *ui.Context, backend: ?events.Backend) bool {
    _ = self.newSession(backend) catch {
        c.log.warn("app.conversation.create_failed", .{});
        return false;
    };
    return true;
}

fn emptyState(self: *Conversation, c: *ui.Context, locale: Locale) bool {
    const th = c.theme;
    const m = th.controls;
    c.key("empty-conversations");
    const content = ui.div(c).wFull().maxW(220).py(2 * m.gap).gap(m.gap).itemsCenter().shrink(0);
    defer content.end();
    ui.iconColor(c, .chat, null, th.muted);
    ui.text(c, tr(locale, "No chats yet", "还没有对话"), .{ .wrap = true });
    if (std.mem.indexOfScalar(bool, &self.enabled_backends, true) == null) {
        ui.text(c, tr(locale, "Enable an agent in Settings, or use + to start a local chat.", "在设置中启用智能体，或点击＋新建本地对话。"), .{ .color = th.muted, .wrap = true });
        return false;
    }
    ui.text(c, tr(locale, "Choose an agent to start a chat.", "选择一个智能体开始对话。"), .{ .size = th.font_size * 0.875, .color = th.muted, .wrap = true });
    const buttons = ui.div(c).wFull().gap(m.inset);
    defer buttons.end();
    for (std.enums.values(events.Backend)) |engine| {
        if (!self.enabled_backends[@backingInt(engine)]) continue;
        c.key(@tagName(engine));
        const row = ui.div(c).row().wFull().px(m.button_pad_x).py(m.button_pad_y).gap(m.gap).itemsCenter().rounded(th.radius);
        defer row.end();
        const name = backendLabel(locale, engine);
        const accessible = (if (locale == .zh_cn)
            c.alloc().print("新建 {s} 对话", .{name})
        else
            c.alloc().print("New {s} chat", .{name})) catch @panic("agent shortcut label");
        const it = row.interact(.{ .name = accessible, .cursor = .hand });
        c.node(row.index).semantic = .{ .button = .{} };
        _ = row.bg(if (it.pressed) th.surface_pressed else if (it.hovered) th.surface_hover else th.surface);
        _ = row.border(if (it.focused) th.focus else th.border, if (it.focused) m.focus_width else m.stroke);
        agent_icons.draw(c, self.icons, engine);
        ui.text(c, name, .{ .size = th.font_size * 0.875, .truncate = true });
        if (it.clicked and startChat(self, c, engine)) return true;
    }
    return false;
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
        ui.text(c, if (self.history_ui.showing_saved) tr(locale, "Saved Messages", "收藏消息") else text.conversations, .{ .size = th.font_size * 0.875 });
        ui.spacer(c);
        selected = newMenu(self, c, locale, true);
        const filter = if (self.history_ui.showing_saved) tr(locale, "Back to Chats", "返回对话") else tr(locale, "Saved Messages", "收藏消息");
        const bookmark = ui.iconButton(c, "saved-chat-messages", filter, .bookmark, .{ .size = 24, .selected = self.history_ui.showing_saved });
        if (bookmark.clicked) {
            self.history_ui.showing_saved = !self.history_ui.showing_saved;
            self.search.setText("") catch unreachable;
        }
        if (!self.sidebar_menu) ui.tooltip(c, bookmark.id, filter);
        const label = locale.text(.model_services);
        const services = ui.iconButton(c, "agent-model-services", label, .server, .{ .size = 24 });
        if (services.clicked) self.open_services = true;
        if (!self.sidebar_menu) ui.tooltip(c, services.id, label);
    }
    const search = if (self.history_ui.showing_saved) tr(locale, "Search saved messages…", "搜索收藏消息…") else text.search;
    _ = ui.textField(c, search, &self.search, .{
        .key = "conversation-search",
        .placeholder = search,
    });
    if (self.history_unavailable) ui.text(c, tr(locale, "Local history could not be fully loaded or saved.", "部分本地对话记录无法读取或保存。"), .{ .color = th.muted, .wrap = true });
    if (self.history_ui.notice) |notice| ui.text(c, switch (notice) {
        .rename_failed => tr(locale, "Could not rename the conversation.", "无法重命名对话。"),
        .fork_failed => tr(locale, "Could not fork the conversation.", "无法分叉对话。"),
        .copy_failed => tr(locale, "Could not copy the session ID.", "无法复制会话 ID。"),
    }, .{ .color = th.muted, .wrap = true });
    if (self.history_ui.showing_saved) return savedMessages(self, c, locale) or selected;
    const list_toggle = ui.button(c, tr(locale, "Conversation history", "历史对话"), .{ .key = "chat-history-toggle", .variant = .ghost });
    if (list_toggle.clicked) self.history_ui.collapsed = !self.history_ui.collapsed;
    if (self.history_ui.collapsed) return selected;
    const list = ui.div(c).wFull().h(0).grow(1).scrollY().gap(m.inset);
    defer list.end();
    var visible: usize = 0;
    for ([_]bool{ true, false }) |pinned| {
        for (0..self.sessions.items.len + 1) |reverse| {
            const index = self.sessions.items.len - reverse;
            if (index == 0 and self.first_reserved) continue;
            const session = self.sessionAt(index);
            if (session.deleted or session.pinned != pinned) continue;
            const name = sessionTitle(self, c, locale, index, false);
            if (!matches(self, index, sessionTitle(self, c, locale, index, true))) continue;
            visible += 1;
            c.keyInt(index);
            const row = ui.div(c).row().wFull().h(28).shrink(0).px(m.gap).gap(m.gap)
                .itemsCenter().clip().rounded(th.radius);
            defer row.end();
            const accessible = c.alloc().print("{s}: {s}", .{ text.conversations, name }) catch @panic("conversation row");
            const it = row.interact(.{ .name = accessible, .cursor = .hand });
            const active = self.active == index and session.tab_open;
            c.node(row.index).semantic = .{ .button = .{ .selected = active } };
            if (active or it.pressed) {
                _ = row.bg(th.tab_selected_background orelse th.surface_pressed);
            } else if (it.hovered) _ = row.bg(th.surface_hover);
            if (it.focused) _ = row.border(th.focus, m.focus_width);
            if (session.backend) |backend| agent_icons.draw(c, self.icons, backend) else ui.icon(c, .chat, null);
            if (pinned) ui.iconColor(c, .pin, null, th.muted);
            if (!self.sidebar_menu and !selected) self.history_ui.row(c, index, it);
            ui.text(c, name, .{ .size = th.font_size * 0.875, .truncate = true });
            if (it.clicked) {
                self.select(index);
                selected = true;
            }
        }
    }
    if (visible == 0) {
        if (self.search.text().len == 0) {
            _ = list.center();
            return emptyState(self, c, locale) or selected;
        }
        ui.text(c, text.no_matches, .{ .color = th.muted, .wrap = true });
    }
    return selected;
}

fn savedMessages(self: *Conversation, c: *ui.Context, locale: Locale) bool {
    const list = ui.div(c).wFull().h(0).grow(1).scrollY().gap(c.theme.controls.gap);
    defer list.end();
    var found = false;
    for (0..self.sessions.items.len + 1) |reverse| {
        const index = self.sessions.items.len - reverse;
        const session = self.sessionAtMut(index);
        if (session.deleted or session.saved.items.len == 0) continue;
        const entries = session.transcript.transcript();
        c.keyInt(index);
        const group = ui.div(c).wFull().gap(4);
        defer group.end();
        for (session.saved.items) |message| {
            const content = entries[message].text();
            if (!containsIgnoreCase(content, self.search.text())) continue;
            found = true;
            c.keyInt(message);
            const card = ui.div(c).wFull().p(6).gap(4).rounded(c.theme.radius).bg(c.theme.surface);
            defer card.end();
            const title = sessionTitle(self, c, locale, index, false);
            if (ui.button(c, title, .{ .key = "open-saved-chat", .variant = .ghost, .truncate = true }).clicked) {
                self.select(index);
                self.sessionAtMut(index).reveal_message = message;
                return true;
            }
            ui.text(c, std.mem.sliceTo(content, '\n'), .{ .truncate = true });
            if (ui.iconButton(c, "remove-bookmark", tr(locale, "Remove bookmark", "取消收藏"), .bookmark, .{ .size = 22, .selected = true }).clicked) {
                session.toggleSaved(message) catch unreachable;
                return false;
            }
        }
    }
    if (!found) ui.text(c, tr(locale, "No matching saved messages.", "没有匹配的收藏消息。"), .{ .color = c.theme.muted, .wrap = true });
    return false;
}

fn matches(self: *const Conversation, index: usize, name: []const u8) bool {
    const query = self.search.text();
    if (query.len == 0 or containsIgnoreCase(name, query)) return true;
    for (self.sessionAt(index).transcript.transcript()) |*entry| {
        if (containsIgnoreCase(entry.text(), query)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}
