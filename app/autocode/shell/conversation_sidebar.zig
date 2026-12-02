//! Session selection, search, and the new-chat popup.
const std = @import("std");
const ui = @import("zigui_ui");
const Conversation = @import("conversation.zig").Conversation;
const events = @import("autocode_agent_events");
const agent_icons = @import("agent_icons.zig");
const strings = @import("conversation_labels.zig");
const Locale = @import("autocode_i18n").Locale;
const labels = strings.labels;
const backendLabel = strings.backendLabel;

pub fn sessionTitle(self: *const Conversation, c: *ui.Context, locale: Locale, index: usize) []const u8 {
    const session = self.sessionAt(index);
    if (session.kind == .codex_replay) return locale.text(.codex_replay);
    if (session.kind == .replay_failed) return locale.text(.codex_replay_failed);
    const backend_name = if (session.backend) |backend| backendLabel(backend) else null;
    const entries = session.transcript.transcript();
    if (entries.len != 0) {
        const first = entries[0].text();
        const line = std.mem.sliceTo(first, '\n');
        var end = @min(line.len, 96);
        while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
        const title_text = std.mem.trim(u8, line[0..end], " \t\r");
        if (backend_name) |name| return c.alloc().print("{s} · {s}", .{ name, title_text }) catch @panic("conversation title");
        return title_text;
    }
    return c.alloc().print("{s} {d}", .{
        backend_name orelse labels(locale).conversation, index + 1,
    }) catch @panic("conversation title: out of memory");
}

pub fn newMenu(self: *Conversation, c: *ui.Context, locale: Locale, in_sidebar: bool) bool {
    const open = if (in_sidebar) &self.sidebar_menu else &self.central_menu;
    const trigger = ui.iconButton(c, "conversation-new", locale.text(if (in_sidebar) .agent_new_chat else .new_chat), .plus, .{ .size = 24, .selected = open.* });
    if (trigger.clicked) open.* = true;
    const m = c.theme.controls;
    const row_h = @max(28, c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * m.button_pad_y);
    var choices: [5]?events.Backend = @splat(null);
    var len: usize = 0;
    const configured = self.default_backend;
    const default_choice = if (configured) |engine| if (self.enabled_backends[@backingInt(engine)]) engine else blk: {
        for ([_]events.Backend{ .pi, .omp, .dsh }) |candidate| {
            if (self.enabled_backends[@backingInt(candidate)]) break :blk candidate;
        }
        break :blk null;
    } else null;
    if (default_choice) |engine| choices[len] = engine;
    if (default_choice != null) len += 1;
    for ([_]events.Backend{ .pi, .omp, .dsh }) |engine| {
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
        const name = if (index == 0 and default_choice != null) locale.text(.new_chat) else if (choice) |engine| backendLabel(engine) else locale.text(.agent_local);
        const it = row.interact(.{ .name = name });
        c.node(row.index).semantic = .{ .button = .{} };
        rows[index] = it.id;
        if (it.focused) focused = index;
        if (it.hovered or it.focused) _ = row.bg(c.theme.surface_hover);
        if (choice) |engine| agent_icons.draw(c, self.icons, engine) else ui.icon(c, .chat, null);
        ui.text(c, name, .{ .truncate = true });
        if (it.clicked) {
            _ = self.newSession(if (index == 0 and default_choice != null) default_choice else choice) catch {
                c.log.warn("app.conversation.create_failed", .{});
                return false;
            };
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
        ui.text(c, text.conversations, .{ .size = th.font_size * 0.875 });
        ui.spacer(c);
        selected = newMenu(self, c, locale, true);
        const label = locale.text(.model_services);
        const services = ui.iconButton(c, "agent-model-services", label, .server, .{ .size = 24 });
        if (services.clicked) self.open_services = true;
        if (!self.sidebar_menu) ui.tooltip(c, services.id, label);
    }
    _ = ui.textField(c, text.search, &self.search, .{
        .key = "conversation-search",
        .placeholder = text.search,
    });
    const list = ui.div(c).wFull().h(0).grow(1).scrollY().gap(m.inset);
    defer list.end();
    var visible: usize = 0;
    for (0..self.sessions.items.len + 1) |index| {
        const name = sessionTitle(self, c, locale, index);
        if (!matches(self, index, name)) continue;
        visible += 1;
        c.keyInt(index);
        const row = ui.div(c).row().wFull().h(28).shrink(0).px(m.gap).gap(m.gap)
            .itemsCenter().clip().rounded(th.radius);
        defer row.end();
        const accessible = std.fmt.allocPrint(c.alloc(), "{s}: {s}", .{
            text.conversations, name,
        }) catch @panic("conversation row: out of memory");
        const it = row.interact(.{ .name = accessible, .cursor = .hand });
        c.node(row.index).semantic = .{ .button = .{ .selected = self.active == index } };
        if (self.active == index or it.pressed) {
            _ = row.bg(th.tab_selected_background orelse th.surface_pressed);
        } else if (it.hovered) _ = row.bg(th.surface_hover);
        if (it.focused) _ = row.border(th.focus, m.focus_width);
        ui.icon(c, .chat, null);
        ui.text(c, name, .{ .size = th.font_size * 0.875, .truncate = true });
        if (it.clicked) {
            self.active = index;
            selected = true;
        }
    }
    if (visible == 0) ui.text(c, text.no_matches, .{ .color = th.muted, .wrap = true });
    return selected;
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
