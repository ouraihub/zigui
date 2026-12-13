//! Project-scoped operation intents. The host validates and performs every filesystem action.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const Entry = @import("autocode_project_contract").Entry;
const Allocator = std.mem.Allocator;
const Kind = @FieldType(Entry, "kind");

pub const Action = enum { create, rename, delete, copy, cut, paste, duplicate, drop };
pub const Result = enum { failed, restricted, dirty, exists, unchanged, trashed };

const Item = struct {
    path: []const u8,
    kind: Kind,

    fn free(self: Item, gpa: Allocator) void {
        gpa.free(self.path);
    }
};

pub const Request = struct {
    action: Action,
    item: Item,
    name: []const u8,
    moving: bool,

    pub fn deinit(self: Request, gpa: Allocator) void {
        self.item.free(gpa);
        gpa.free(self.name);
    }
};

pub const State = struct {
    enabled: bool = false,
    result: ?Result = null,
    open: bool = false,
    target: ?Item = null,
    mode: ?Action = null,
    value: ?ui.EditBuffer = null,
    clipboard: ?Item = null,
    cut: bool = false,
    request: ?Request = null,
    drag: ?struct { item: Item, id: ui.Id, from: ui.Point } = null,

    pub fn deinit(self: *State, gpa: Allocator) void {
        self.clearDialog(gpa);
        self.clearClipboard(gpa);
        self.clearDrag(gpa);
        if (self.request) |req| req.deinit(gpa);
    }

    fn clearDialog(self: *State, gpa: Allocator) void {
        if (self.target) |item| item.free(gpa);
        self.target = null;
        if (self.value) |*value| value.deinit();
        self.value = null;
        self.mode = null;
    }

    pub fn clearClipboard(self: *State, gpa: Allocator) void {
        if (self.clipboard) |item| item.free(gpa);
        self.clipboard = null;
        self.cut = false;
    }

    pub fn clearDrag(self: *State, gpa: Allocator) void {
        if (self.drag) |drag| drag.item.free(gpa);
        self.drag = null;
    }

    pub fn queue(self: *State, gpa: Allocator, action: Action, path: []const u8, kind: Kind, name: []const u8, moving: bool) void {
        if (self.request != null) return;
        self.result = null;
        self.request = .{ .action = action, .item = .{ .path = owned(gpa, path), .kind = kind }, .name = owned(gpa, name), .moving = moving };
    }

    pub fn remember(self: *State, gpa: Allocator, path: []const u8, kind: Kind, cut: bool) void {
        self.clearClipboard(gpa);
        self.clipboard = .{ .path = owned(gpa, path), .kind = kind };
        self.cut = cut;
    }

    pub fn begin(self: *State, c: *ui.Context, path: []const u8, kind: Kind) void {
        self.clearDialog(c.gpa);
        self.result = null;
        self.open = true;
        self.target = .{ .path = owned(c.gpa, path), .kind = kind };
        c.changed = true;
    }

    pub fn row(self: *State, c: *ui.Context, entry: Entry, it: ui.input.Interaction, allow_drag: bool) bool {
        if (!self.enabled or self.open or entry.linked or c.modal_scope != std.math.maxInt(u32)) return false;
        if ((it.hovered and c.input.secondary_pressed == .right) or (it.focused and c.input.keyPressed(.f10, .{ .shift = true }))) {
            c.setFocus(it.id);
            self.begin(c, entry.id, entry.kind);
            return true;
        }
        if (it.focused) {
            if (c.input.keyPressed(.delete, .{}) and entry.id.len != 0) {
                self.begin(c, entry.id, entry.kind);
                self.mode = .delete;
                return true;
            }
            if (c.input.keyPressed(.f2, .{}) and entry.id.len != 0) {
                self.begin(c, entry.id, entry.kind);
                self.mode = .rename;
                return true;
            }
            for ([_]Action{ .copy, .cut, .paste }, [_]ui.input.Key{ .c, .x, .v }) |action, key| {
                if (c.input.keyPressed(key, .{ .ctrl = true }) and self.available(action, .{ .path = entry.id, .kind = entry.kind })) {
                    self.activate(c, action, .{ .path = entry.id, .kind = entry.kind });
                    return true;
                }
            }
        }
        if (!allow_drag) return false;
        if (it.pressed and c.input.pressed and entry.id.len != 0) {
            self.clearDrag(c.gpa);
            self.drag = .{ .item = .{ .path = owned(c.gpa, entry.id), .kind = entry.kind }, .id = it.id, .from = c.input.pointer };
        }
        if (self.drag) |drag| {
            const moved = @abs(c.input.pointer.x - drag.from.x) >= 5 or @abs(c.input.pointer.y - drag.from.y) >= 5;
            if (moved and c.input.released and c.released_active == drag.id) {
                if (it.hovered and entry.kind == .directory and !std.mem.eql(u8, entry.id, drag.item.path)) {
                    self.queue(c.gpa, .drop, drag.item.path, drag.item.kind, entry.id, !c.input.ctrl_down);
                    return true;
                }
                return it.id == drag.id; // A drag back onto its own row isn't a click.
            }
        }
        return false;
    }

    fn available(self: *const State, action: Action, item: Item) bool {
        return switch (action) {
            .create => true,
            .paste => self.clipboard != null,
            .drop => false,
            else => item.path.len != 0,
        };
    }

    fn activate(self: *State, c: *ui.Context, action: Action, item: Item) void {
        switch (action) {
            .create, .rename, .delete => {
                self.mode = action;
                c.setFocus(0);
            },
            .paste => if (self.clipboard) |clip| self.queue(c.gpa, .paste, clip.path, clip.kind, directory(item), self.cut),
            else => self.queue(c.gpa, action, item.path, item.kind, "", false),
        }
        c.changed = true;
    }

    pub fn header(self: *State, c: *ui.Context, locale: Locale) f32 {
        if (!self.enabled and self.result == null) return 0;
        const height = @max(c.theme.font_size * 1.5, c.theme.controls.icon_size + 2 * c.theme.controls.inset);
        const bar = ui.div(c).row().wFull().h(height).itemsCenter().gap(c.theme.controls.inset);
        defer bar.end();
        if (self.enabled) {
            if (ui.iconButton(c, "project-root-actions", tr(locale, "Project Actions", "项目操作"), .ellipsis, .{ .size = height }).clicked) self.begin(c, "", .directory);
        }
        if (self.result) |result| ui.text(c, switch (result) {
            .failed => tr(locale, "Project action failed", "项目操作失败"),
            .restricted => tr(locale, "Protected or unavailable path", "路径受保护或不可用"),
            .dirty => tr(locale, "Save or discard affected drafts first", "请先保存或放弃相关草稿"),
            .exists => tr(locale, "That name already exists", "该名称已存在"),
            .unchanged => tr(locale, "Nothing to change", "无需更改"),
            .trashed => tr(locale, "Moved to .zigui-trash", "已移至 .zigui-trash"),
        }, .{ .truncate = true, .color = c.theme.muted });
        return height;
    }

    pub fn dialog(self: *State, c: *ui.Context, locale: Locale) void {
        if (!self.enabled) self.open = false;
        const line = @max(c.text.lineHeight(.{ .size = c.theme.font_size }), c.theme.font_size);
        const m = c.theme.controls;
        const height = if (self.mode == null) 9 * (line + 2 * m.button_pad_y + m.gap) else 7 * line + 8 * m.gap + 2 * m.button_pad_y;
        const popup = ui.dialog(c, "project-tree-actions", &self.open, .{ .w = 440, .h = height }) orelse {
            self.clearDialog(c.gpa);
            return;
        };
        defer popup.end();
        const item = self.target orelse return;
        const mode = self.mode;
        c.keyInt(if (mode) |action| 1 + @backingInt(action) else 0);
        const title = if (mode) |action| label(action, locale) else tr(locale, "Project Actions", "项目操作");
        popup.setName(title);
        ui.text(c, title, .{ .weight = .semibold });
        ui.text(c, if (item.path.len == 0) tr(locale, "Project root", "项目根目录") else owned(c.alloc(), item.path), .{ .truncate = true });
        const action = mode orelse {
            const list = ui.scrollArea(c, "project-action-list", @max(line * 2, @min(height, c.size.h) - 5 * (line + m.gap)));
            {
                defer list.end();
                for ([_]Action{ .create, .rename, .delete, .copy, .cut, .paste, .duplicate }) |choice| {
                    if (!self.available(choice, item)) continue;
                    if (ui.button(c, label(choice, locale), .{ .variant = .ghost }).clicked) {
                        self.activate(c, choice, item);
                        if (self.mode == null) popup.dismiss();
                    }
                }
            }
            if (ui.button(c, tr(locale, "Cancel", "取消"), .{ .variant = .ghost }).clicked) popup.dismiss();
            if (c.focus == 0) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
            return;
        };
        var submitted = false;
        if (action == .delete) {
            ui.text(c, tr(locale, "Move this item to the project's .zigui-trash folder? It can be recovered manually.", "将此项目移至项目中的 .zigui-trash 文件夹？之后可以手动恢复。"), .{ .wrap = true });
        } else {
            if (self.value == null) {
                self.value = ui.EditBuffer.init(c.gpa);
                self.value.?.max_bytes = 1020;
                self.value.?.reject_nul = true;
                if (action == .rename) self.value.?.setText(basename(item.path)) catch @panic("project name: out of memory");
                c.setFocus(0);
            }
            const field = ui.textField(c, tr(locale, "Name", "名称"), &self.value.?, .{ .key = "tree-name" });
            if (c.focus == 0) c.setFocus(field.id);
            submitted = field.submitted;
        }
        const buttons = ui.div(c).row().gap(m.gap);
        defer buttons.end();
        const cancel = ui.button(c, tr(locale, "Cancel", "取消"), .{ .variant = .ghost });
        const apply = ui.button(c, if (action == .delete) tr(locale, "Confirm Move to Trash", "确认移至废纸篓") else title, .{ .key = "apply" });
        // Focus Cancel by default for the destructive confirmation.
        if (action == .delete and c.focus == 0) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
        if (cancel.clicked) popup.dismiss() else if (apply.clicked or submitted) {
            const name = if (self.value) |*value| value.text() else "";
            self.queue(c.gpa, action, if (action == .create) directory(item) else item.path, item.kind, name, false);
            popup.dismiss();
        }
    }
};

fn directory(item: Item) []const u8 {
    return if (item.kind == .directory) item.path else if (std.mem.lastIndexOfScalar(u8, item.path, '/')) |i| item.path[0..i] else "";
}

fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
}

fn owned(gpa: Allocator, value: []const u8) []const u8 {
    return gpa.dupe(u8, value) catch @panic("project actions: out of memory");
}

fn tr(locale: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .en) en else zh;
}

fn label(action: Action, locale: Locale) []const u8 {
    return switch (action) {
        .create => tr(locale, "New Folder", "新建文件夹"),
        .rename => tr(locale, "Rename", "重命名"),
        .delete => tr(locale, "Move to Trash", "移至废纸篓"),
        .copy => tr(locale, "Copy", "复制"),
        .cut => tr(locale, "Cut", "剪切"),
        .paste => tr(locale, "Paste", "粘贴"),
        .duplicate => tr(locale, "Duplicate", "创建副本"),
        .drop => unreachable,
    };
}
