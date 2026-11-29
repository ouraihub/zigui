//! Saved catalog rows, grouped in committed order. The host consumes borrowed IDs after draw.
const std = @import("std");
const ui = @import("zigui_ui");
const view = @import("root.zig");
const catalog = @import("catalog.zig");
const Locale = view.Locale;

pub const Intent = union(enum) {
    remove: []const u8,
    remove_group: []const u8,
    edit: []const u8,
};

pub const State = struct {
    folded: [1024]u64 = undefined,
    len: usize = 0,

    fn hash(group: []const u8) u64 {
        return std.hash.Wyhash.hash(0, group);
    }

    fn isFolded(self: *const State, group: []const u8) bool {
        return std.mem.findScalar(u64, self.folded[0..self.len], hash(group)) != null;
    }

    fn toggle(self: *State, group: []const u8) void {
        const key = hash(group);
        if (std.mem.findScalar(u64, self.folded[0..self.len], key)) |i| {
            self.len -= 1;
            self.folded[i] = self.folded[self.len];
        } else if (self.len < self.folded.len) {
            self.folded[self.len] = key;
            self.len += 1;
        }
    }

    pub fn allFolded(self: *const State, p: catalog.Provider) bool {
        if (p.models.len == 0) return false;
        for (p.models) |model| if (!self.isFolded(catalog.group(model))) return false;
        return true;
    }

    pub fn setAll(self: *State, p: catalog.Provider, folded: bool) void {
        self.len = 0;
        if (folded) for (p.models) |model| {
            const group = catalog.group(model);
            if (!self.isFolded(group)) self.toggle(group);
        };
    }
};

const Group = struct { first: usize, last: usize, count: usize = 1 };
const end_of_group = std.math.maxInt(usize);

pub fn draw(self: *State, c: *ui.Context, locale: Locale, p: catalog.Provider, query: []const u8, filter: usize, blocked: bool) ?Intent {
    const needle = std.mem.trim(u8, query, " \t\r\n");
    var groups: std.StringArrayHashMapUnmanaged(Group) = .empty;
    const a = c.alloc();
    const next = a.alloc(usize, p.models.len) catch @panic("saved model rows");
    for (p.models, 0..) |model, i| {
        const settings = model.settings;
        if (std.ascii.findIgnoreCase(model.id, needle) == null and std.ascii.findIgnoreCase(settings.name, needle) == null) continue;
        if (!matchesCapability(settings, filter)) continue;
        const result = groups.getOrPut(a, catalog.group(model)) catch @panic("saved model groups");
        next[i] = end_of_group;
        if (result.found_existing) {
            next[result.value_ptr.last] = i;
            result.value_ptr.last = i;
            result.value_ptr.count += 1;
        } else result.value_ptr.* = .{ .first = i, .last = i };
    }
    if (groups.count() == 0) {
        empty(c, if (p.models.len == 0) tr(locale, "No models selected", "未选择模型") else tr(locale, "No matching models", "没有匹配的模型"));
        return null;
    }
    c.key("saved-model-list");
    const list = ui.div(c).wFull().shrink(0).rounded(6).border(c.theme.border, c.theme.controls.stroke).clip();
    defer list.end();
    var intent: ?Intent = null;
    for (groups.keys(), groups.values(), 0..) |name, group, at| {
        const label = if (name.len == 0) tr(locale, "Ungrouped", "未分组") else name;
        const folded = needle.len == 0 and self.isFolded(name);
        if (at != 0) ui.divider(c);
        c.key(name);
        const group_box = ui.div(c).wFull().shrink(0);
        defer group_box.end();
        {
            const header = ui.div(c).row().wFull().h(32).shrink(0).px(8).gap(6).itemsCenter().bg(c.theme.surface);
            defer header.end();
            const fold = ui.div(c).row().wFull().grow(1).hFull().itemsCenter().gap(7).clip();
            const hit = fold.interact(.{ .name = a.print("{s} {d}", .{ label, group.count }) catch unreachable, .focusable = needle.len == 0, .cursor = .hand });
            c.node(fold.index).semantic = .{ .button = .{ .selected = !folded, .disabled = needle.len != 0 } };
            if (hit.focused) _ = fold.border(c.theme.focus, c.theme.controls.focus_width);
            if (hit.clicked and needle.len == 0) self.toggle(name);
            ui.icon(c, if (folded) .chevron_right else .chevron_down, null);
            ui.text(c, label, .{ .truncate = true });
            ui.textf(c, .{ .size = 12, .color = c.theme.muted }, "{d}", .{group.count});
            fold.end();
            // Avoid a hidden-row deletion when the displayed group is filtered.
            if (ui.iconButton(c, "remove-group", named(c, tr(locale, "Remove group", "移除分组"), label), .minus, .{ .size = 24, .disabled = blocked or needle.len != 0 or filter != 0 }).clicked) intent = .{ .remove_group = name };
        }
        if (folded) continue;
        var i = group.first;
        while (i != end_of_group) : (i = next[i]) {
            ui.divider(c);
            if (row(c, locale, p.models[i], blocked)) |action| intent = action;
        }
    }
    return intent;
}

fn row(c: *ui.Context, locale: Locale, model: catalog.Model, blocked: bool) ?Intent {
    const id = model.id;
    c.key(id);
    const line = ui.div(c).row().wFull().h(32).shrink(0).px(8).gap(6).itemsCenter();
    defer line.end();
    const settings = model.settings;
    const name = if (settings.name.len != 0) settings.name else id;
    avatar(c, name, 24, 6);
    {
        const label = ui.div(c).row().w(0).grow(1).gap(6).itemsCenter().clip();
        defer label.end();
        ui.text(c, name, .{ .size = 14, .truncate = true });
        if (!std.mem.eql(u8, name, id)) ui.text(c, id, .{ .size = 12, .color = c.theme.muted, .truncate = true });
    }
    if (settings.purpose != .chat) ui.text(c, purposeLabel(locale, settings.purpose), .{ .size = 12, .color = c.theme.muted, .truncate = true });
    if (settings.vision) badge(c, tr(locale, "Vision", "视觉"));
    if (settings.reasoning) badge(c, tr(locale, "Reasoning", "推理"));
    if (settings.tools) badge(c, tr(locale, "Tools", "工具"));
    if (ui.iconButton(c, "model-settings", named(c, tr(locale, "Model settings", "模型设置"), id), .filter, .{ .size = 24, .disabled = blocked }).clicked) return .{ .edit = id };
    if (ui.iconButton(c, "remove-model", named(c, tr(locale, "Remove model", "移除模型"), id), .minus, .{ .size = 24, .disabled = blocked }).clicked) return .{ .remove = id };
    return null;
}

pub fn avatar(c: *ui.Context, name: []const u8, size: f32, radius: f32) void {
    if (name.len == 0) return;
    const len = @min(std.unicode.utf8ByteSequenceLength(name[0]) catch 1, name.len);
    const box = ui.div(c).size(size, size).shrink(0).center().rounded(radius).bg(c.theme.accent.withAlpha(0.13));
    defer box.end();
    if (len == 1 and std.ascii.isLower(name[0])) {
        const letter = [_]u8{std.ascii.toUpper(name[0])};
        ui.text(c, c.alloc().dupe(u8, &letter) catch unreachable, .{ .size = 12, .color = c.theme.accent });
    } else ui.text(c, name[0..len], .{ .size = 12, .color = c.theme.accent });
}

fn empty(c: *ui.Context, label: []const u8) void {
    c.key("models-empty");
    const box = ui.div(c).wFull().h(48).shrink(0).center().rounded(6);
    defer box.end();
    if (c.rectOf(box.id())) |r| {
        const w = @max(4, r.w - 1);
        const cv = ui.canvas(c, .{ .absolute = true, .width = .{ .px = w }, .height = .{ .px = 48 } });
        cv.polyline(&.{ .{ .x = 3, .y = 0.5 }, .{ .x = w - 3, .y = 0.5 }, .{ .x = w - 0.5, .y = 3 }, .{ .x = w - 0.5, .y = 45 }, .{ .x = w - 3, .y = 47.5 }, .{ .x = 3, .y = 47.5 }, .{ .x = 0.5, .y = 45 }, .{ .x = 0.5, .y = 3 }, .{ .x = 3, .y = 0.5 } }, .{ .color = c.theme.border, .dash = .{ 2, 2 } });
    } else c.changed = true;
    ui.text(c, label, .{ .size = 12, .color = c.theme.muted });
}

fn matchesCapability(settings: view.Settings, filter: usize) bool {
    return switch (filter) {
        0 => true,
        1 => settings.vision,
        2 => settings.reasoning,
        3 => settings.tools,
        else => false,
    };
}

fn badge(c: *ui.Context, label: []const u8) void {
    const box = ui.div(c).px(4).py(2).shrink(0).rounded(6).bg(c.theme.accent.withAlpha(0.13));
    defer box.end();
    ui.text(c, label, .{ .size = 11, .color = c.theme.accent });
}

fn purposeLabel(locale: Locale, kind: view.Purpose) []const u8 {
    return switch (kind) {
        .chat => tr(locale, "Chat", "聊天"),
        .image => tr(locale, "Image", "图片"),
        .video => tr(locale, "Video", "视频"),
        .tts => tr(locale, "Speech synthesis", "语音合成"),
        .stt => tr(locale, "Speech recognition", "语音识别"),
        .embedding => tr(locale, "Embedding", "向量"),
        .rerank => tr(locale, "Rerank", "重排"),
        .unknown => tr(locale, "Unknown", "未知"),
    };
}

fn named(c: *ui.Context, label: []const u8, id: []const u8) []const u8 {
    return c.alloc().print("{s}: {s}", .{ label, id }) catch unreachable;
}

fn tr(locale: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .zh_cn) zh else en;
}
