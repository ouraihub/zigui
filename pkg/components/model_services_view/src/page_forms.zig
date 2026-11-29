//! Shared provider dialog and create, rename and delete forms.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("root.zig").Locale;
const widgets = @import("page_widgets.zig");
const t = widgets.t;
const message = widgets.message;
const note = widgets.note;
const title = widgets.title;
const button = widgets.button;
const trimmed = widgets.trimmed;
const Frame = @import("page_types.zig").Frame;
const Status = @import("page_types.zig").Status;

pub const Mode = enum { none, create, rename, delete, keys };
pub const Popup = @typeInfo(@typeInfo(@TypeOf(ui.dialog)).@"fn".return_type.?).optional.child;

pub const State = struct {
    draft: ui.EditBuffer,
    endpoint_draft: ui.EditBuffer,

    pub fn init(a: std.mem.Allocator) State {
        return .{ .draft = .init(a), .endpoint_draft = .init(a) };
    }

    pub fn deinit(self: *State) void {
        self.draft.deinit();
        self.endpoint_draft.deinit();
    }

    pub fn prepare(self: *State, mode: Mode, text: []const u8) !void {
        try self.draft.setText(text);
        if (mode == .create) try self.endpoint_draft.setText("");
    }

    pub fn draw(self: *State, c: *ui.Context, l: Locale, mode: Mode, id: u32, frame: Frame, popup: Popup) void {
        var submitted = false;
        if (mode != .delete) {
            const label = t(l, "Provider name", "服务商名称");
            submitted = ui.textField(c, label, &self.draft, .{ .key = "form-value", .placeholder = label }).submitted;
            if (mode == .create) {
                const endpoint = t(l, "New provider endpoint", "新服务商 API 地址");
                submitted = ui.textField(c, endpoint, &self.endpoint_draft, .{ .key = "create-endpoint", .placeholder = "https://api.example.com/v1" }).submitted or submitted;
            }
        }
        const row = ui.div(c).row().gap(c.theme.controls.gap);
        defer row.end();
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
        const save = button(c, "commit-form", if (mode == .delete) t(l, "Confirm delete", "确认删除") else t(l, "Save", "保存"), frame.blocked());
        if (button(c, "cancel-form", t(l, "Cancel", "取消"), frame.blocked())) {
            popup.dismiss();
            return;
        }
        if (frame.blocked() or !(save or submitted)) return;
        const value = trimmed(self.draft.text());
        if (mode != .delete and value.len == 0) {
            frame.status.* = .invalid_input;
            c.changed = true;
            return;
        }
        frame.action.* = switch (mode) {
            .none, .keys => unreachable,
            .create => .{ .create = .{ .name = value, .url = trimmed(self.endpoint_draft.text()) } },
            .rename => .{ .rename = .{ .id = id, .name = value } },
            .delete => .{ .delete = id },
        };
    }
};

pub fn begin(c: *ui.Context, l: Locale, mode: Mode, open: *bool, status: Status) ?Popup {
    const width: f32 = if (mode == .keys) 520 else 440;
    const height: f32 = if (mode == .keys) 384 else if (mode == .create) 252 else 184;
    const popup = ui.dialog(c, "provider-dialog", open, .{ .w = @max(0, @min(width, c.size.w - 32)), .h = @max(0, @min(height, c.size.h - 32)) }) orelse return null;
    _ = popup.panel.scrollY();
    const heading = switch (mode) {
        .none => return popup,
        .create => t(l, "New provider", "新建服务商"),
        .rename => t(l, "Provider settings", "服务商设置"),
        .delete => t(l, "Delete this provider and its configuration?", "删除此服务商及其配置？"),
        .keys => t(l, "Manage keys", "管理密钥"),
    };
    popup.setName(heading);
    if (status != .idle and status != .saved) if (message(status, l)) |text| note(c, text);
    title(c, heading, 1.05);
    return popup;
}
