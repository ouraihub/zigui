//! Panel controls and owned, revision-checked document pin.
const std = @import("std");
const ui = @import("zigui_ui");
const Language = @import("autocode_language_contract").State;
const outline = @import("outline_panel.zig");
const Shell = @import("../root.zig").Shell;
const tr = @import("../settings/settings_content.zig").localized;
const samePath = @import("../editor/document_tabs.zig").samePath;
const Sha = std.crypto.hash.sha2.Sha256;
pub const Pinned = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    hash: [Sha.digest_length]u8,
    token: u64,
    symbols: []const Language.Annotation,
};

pub const State = struct {
    filter: ?ui.EditBuffer = null,
    pinned: ?Pinned = null,
    picked: ?Language.Position = null,

    pub fn deinit(s: *State) void {
        s.unpin();
        if (s.filter) |*filter| filter.deinit();
        s.* = .{};
    }

    pub fn unpin(s: *State) void {
        s.picked = null;
        if (s.pinned) |*snapshot| snapshot.arena.deinit();
        s.pinned = null;
    }

    fn pin(s: *State, c: *ui.Context, path: []const u8, text: []const u8, source: outline.Source) void {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        const owned = arena.allocator();
        const symbols = outline.copySymbols(owned, c.alloc(), text, source);
        var hash: [Sha.digest_length]u8 = undefined;
        Sha.hash(text, &hash, .{});
        const copy = owned.dupe(u8, path) catch @panic("outline pin");
        s.unpin();
        s.pinned = .{ .arena = arena, .path = copy, .hash = hash, .token = source.token, .symbols = symbols };
    }
};

pub fn draw(s: *Shell, c: *ui.Context, height: f32) void {
    const controls = &s.outline;
    const space = &s.workspace;
    const locale = s.locale;
    const m = c.theme.controls;
    const editor_visible = s.workspace_open and s.active_tab == .workspace;
    const source = if (editor_visible) outline.current(c, space) else null;
    const path = space.selection;
    const can_pin = source != null and path != null;
    if (controls.pinned) |pinned| {
        if (can_pin and samePath(pinned.path, path.?) and pinned.token != source.?.token)
            controls.pin(c, path.?, space.edit.?.text(), source.?);
    }
    if (controls.filter == null) {
        controls.filter = ui.EditBuffer.init(c.gpa);
        controls.filter.?.max_bytes = 256;
        controls.filter.?.reject_nul = true;
    }
    const filter = &controls.filter.?;
    const label = tr(locale, "Search buffer symbols…", "搜索缓冲区符号…");
    const bar_h = @max(31, c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * m.inset);
    var filter_changed = false;
    {
        const bar = ui.div(c).row().wFull().h(bar_h).shrink(0).px(m.gap).gap(m.inset).itemsCenter();
        defer bar.end();
        ui.iconColor(c, .search, null, c.theme.muted);
        const input = ui.div(c).w(0).grow(1).clip();
        const reply = ui.textField(c, label, filter, .{ .key = "outline-filter", .placeholder = label, .inset = true, .borderless = true, .padding = 0 });
        input.end();
        filter_changed = reply.changed;
        if (filter.text().len != 0 and ui.iconButton(c, "clear-outline", tr(locale, "Clear outline filter", "清除大纲筛选"), .close, .{ .size = 20 }).clicked) {
            filter.setText("") catch @panic("outline filter");
            filter_changed = true;
            c.setFocus(reply.id);
        }
        const pinned = controls.pinned != null;
        const pin_label = if (pinned) tr(locale, "Unpin Outline", "取消固定大纲") else tr(locale, "Pin Active Outline", "固定当前大纲");
        const button = ui.iconButton(c, "pin-outline", pin_label, .pin, .{ .size = 22, .icon_size = 13, .selected = pinned, .disabled = !pinned and !can_pin });
        ui.tooltip(c, button.id, pin_label);
        if (button.clicked) {
            if (pinned) controls.unpin() else controls.pin(c, path.?, space.edit.?.text(), source.?);
            c.changed = true;
        }
    }
    ui.divider(c);
    const body_h = @max(0, height - bar_h - m.stroke);
    if (body_h == 0) return;
    const query = std.mem.trim(u8, filter.text(), " \t");
    const git = if (s.git_panel) |*result| result else null;
    if (controls.pinned) |*pin| {
        const active = path != null and samePath(path.?, pin.path);
        // If the pinned file is currently being edited, never display stale symbols over its new content.
        if (active and (space.masked or space.edit_private or space.edit_read_only)) {
            controls.unpin();
        } else if (active and editor_visible and outline.useDocument(space)) {
            if (source) |live| if (outline.drawDocument(c, locale, space, body_h, git, query, filter_changed, live)) return;
        } else if (outline.drawPinned(c, locale, space, body_h, git, query, filter_changed, pin, &controls.picked)) return;
    } else if (editor_visible and outline.draw(c, locale, space, body_h, git, query, filter_changed)) return;
    const empty = ui.div(c).wFull().h(body_h).shrink(0).center().gap(m.inset).px(m.gap).clip();
    defer empty.end();
    ui.text(c, if (query.len == 0) tr(locale, "No outlines available", "没有可用的大纲") else tr(locale, "No matches for query", "没有匹配的符号"), .{ .truncate = true });
    const shortcut = s.menu.commandShortcut(.sidebar);
    const hint = tr(locale, "Toggle panel", "切换面板");
    if (shortcut.len != 0) {
        const keys = if (std.mem.eql(u8, shortcut, "ctrl-b")) "Ctrl-B" else shortcut;
        ui.textf(c, .{ .truncate = true, .color = c.theme.muted }, "{s}:  {s}", .{ hint, keys });
    } else ui.text(c, hint, .{ .truncate = true, .color = c.theme.muted });
}
