//! Endpoint selector, inline URL draft, preview and route editor.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("root.zig").Locale;
const widgets = @import("page_widgets.zig");
const t = widgets.t;
const link = widgets.link;
const note = widgets.note;
const message = widgets.message;
const trimmed = widgets.trimmed;
const catalog = @import("catalog.zig");
const route_editor = @import("route_dialog.zig");
const types = @import("page_types.zig");
const Frame = types.Frame;
const Item = types.Item;

pub const Dialog = union(enum) { add, edit: usize };
pub const PendingDialog = struct { mode: Dialog, locale: Locale };

pub const State = struct {
    focused: bool = false,
    dialog_index: ?usize = null,
};

/// Borrow Page's host-writable endpoint and route editor fields; the view has
/// no secondary draft to reconcile with host writes.
pub const View = struct {
    state: *State,
    settings: *route_editor.State,
    endpoint: *ui.EditBuffer,
    target: *?Item,
    failed: *bool,

    pub fn close(self: View) void {
        self.settings.close();
        self.target.* = null;
        self.state.focused = false;
        self.failed.* = false;
    }

    pub fn finish(self: View, action: types.Action, status: types.Status, providers: []const catalog.Provider, line_index: *usize) void {
        switch (action) {
            .edit_line => self.failed.* = status != .saved,
            .save_line => |line| if (status == .saved) {
                self.settings.close();
                self.target.* = null;
                if (line.index) |index| {
                    line_index.* = index;
                } else {
                    for (providers) |p| {
                        if (p.id == line.id and p.lines.len != 0) line_index.* = p.lines.len - 1;
                    }
                }
            },
            .remove_line => |line| if (status == .saved) {
                self.settings.close();
                self.target.* = null;
                for (providers) |p| {
                    if (p.id == line.id) line_index.* = @min(line.index, p.lines.len -| 1);
                }
            },
            else => unreachable,
        }
    }

    const InlineResult = enum { none, failed, settings };

    pub fn drawInline(self: View, c: *ui.Context, l: Locale, p: catalog.Provider, frame: Frame, index: usize, modal_open: bool, provider_form_open: bool) InlineResult {
        if (p.lines.len == 0) return .none;
        const row = ui.div(c).row().wFull().h(36).shrink(0).itemsCenter().gap(6);
        defer row.end();
        {
            const endpoint = ui.div(c).row().w(0).grow(1).h(28).px(4).itemsCenter().rounded(5).border(c.theme.border, c.theme.controls.stroke);
            defer endpoint.end();
            const target: Item = .{ .id = p.id, .index = index };
            if (self.target.* == null or !std.meta.eql(self.target.*.?, target)) {
                if (self.endpoint.setText(p.lines[index])) {
                    self.target.* = target;
                    self.state.focused = false;
                    self.failed.* = false;
                } else |_| {
                    frame.status.* = .storage_failed;
                    return .failed;
                }
            }
            c.keyInt(index);
            const input = ui.div(c).w(0).grow(1);
            const edit = compactField(c, t(l, "API endpoint", "API 地址"), self.endpoint, "inline-endpoint", frame.busy or modal_open);
            input.end();
            if (edit.changed) self.failed.* = false;
            const focused = c.focusWithin(input.id());
            const ime = c.input.preedit != null or c.input.ime_commit != null;
            if (!ime and focused and c.input.keyPressed(.escape, .{})) {
                self.endpoint.setText(p.lines[index]) catch {
                    frame.status.* = .storage_failed;
                    return .failed;
                };
                self.failed.* = false;
                frame.status.* = .idle;
                c.input.clearEvents();
                c.changed = true;
            } else if (ui.iconButton(c, "copy-endpoint", t(l, "Copy API endpoint", "复制 API 地址"), .copy, .{ .size = 24, .disabled = frame.blocked() }).clicked) {
                frame.action.* = .{ .copy_endpoint = target };
            } else if (!ime and (edit.submitted or (self.state.focused and !focused and !c.input.pointer_down and !self.failed.*))) {
                if (changedEndpoint(target, self.endpoint.text(), p.lines[index])) |action| {
                    if (!frame.blocked() and !modal_open) frame.action.* = action;
                } else {
                    self.failed.* = false;
                }
            }
            if (focused or !c.input.pointer_down) self.state.focused = focused;
        }
        const saving_inline = frame.action.* != null and frame.action.*.? == .edit_line and !provider_form_open;
        if (ui.iconButton(c, "edit-line", t(l, "Endpoint settings", "线路设置"), .filter, .{ .size = 28, .disabled = frame.blocked() and !saving_inline }).clicked) return .settings;
        return .none;
    }

    pub fn drawPreview(self: View, c: *ui.Context, l: Locale, p: catalog.Provider, options: *const types.Options, index: usize) void {
        if (index >= p.lines.len) return;
        const source = if (self.target.* != null and std.meta.eql(self.target.*.?, Item{ .id = p.id, .index = index })) trimmed(self.endpoint.text()) else p.lines[index];
        const protocol = p.lineProtocol(index);
        if (protocol < options.protocols.len) {
            if (options.preview_url(c.alloc(), source, protocol)) |url| {
                ui.textf(c, .{ .size = 11, .mono = true, .color = c.theme.muted, .wrap = true }, "{s} · GET {s}", .{ options.protocols[protocol], url });
            } else note(c, message(.invalid_url, l).?);
        }
    }

    pub fn open(self: View, l: Locale, p: catalog.Provider, mode: Dialog, status: *types.Status) void {
        const index: ?usize = switch (mode) {
            .add => null,
            .edit => |i| i,
        };
        const initial: ?route_editor.Settings = if (index) |i| blk: {
            if (i >= p.lines.len) return;
            const name = p.lineName(i);
            break :blk .{ .name = if (name.len != 0) name else if (i == 0) t(l, "Default endpoint", "默认线路") else "", .url = p.lines[i], .protocol = p.lineProtocol(i) };
        } else null;
        self.settings.show(initial) catch {
            status.* = .storage_failed;
            return;
        };
        self.state.dialog_index = index;
        status.* = .idle;
    }

    pub fn drawDialog(self: View, c: *ui.Context, l: Locale, p: catalog.Provider, frame: Frame) void {
        const route_notice = switch (frame.status.*) {
            .invalid_url, .storage_failed, .invalid_input, .invalid_line_name, .last_line, .catalog_changed, .duplicate, .key_origin_changed => message(frame.status.*, l),
            else => null,
        };
        if (self.settings.draw(c, "route-settings", l, .{
            .protocols = frame.options.protocols,
            .can_remove = self.state.dialog_index != null and (p.lines.len > 1 or (frame.options.allow_remove_last_line and p.lines.len == 1)),
            .blocked = frame.blocked(),
            .notice = route_notice,
            .validate_url = frame.options.preview_url,
        })) |intent| frame.action.* = switch (intent) {
            .save => |x| .{ .save_line = .{ .id = p.id, .index = self.state.dialog_index, .name = trimmed(x.name), .url = trimmed(x.url), .protocol = x.protocol } },
            .remove => .{ .remove_line = .{ .id = p.id, .index = self.state.dialog_index orelse unreachable } },
        };
    }
};

pub fn inlineEdit(draft_target: ?Item, text: []const u8, providers: []const catalog.Provider, target: Item) ?types.Action {
    if (!std.meta.eql(draft_target orelse return null, target)) return null;
    for (providers) |p| {
        if (p.id == target.id and target.index < p.lines.len) return changedEndpoint(target, text, p.lines[target.index]);
    }
    return null;
}

fn changedEndpoint(target: Item, text: []const u8, saved: []const u8) ?types.Action {
    const url = trimmed(text);
    if (std.mem.eql(u8, url, saved)) return null;
    return .{ .edit_line = .{ .id = target.id, .index = target.index, .url = url } };
}

pub fn drawAdd(c: *ui.Context, l: Locale, p: catalog.Provider, frame: Frame) bool {
    const row = ui.div(c).row().itemsCenter().gap(c.theme.controls.gap);
    defer row.end();
    ui.text(c, t(l, "API endpoint", "API 地址"), .{ .size = 12 });
    return link(c, "add-line", t(l, "Add endpoint", "添加线路"), frame.blocked() or p.lines.len >= @min(frame.options.max_lines, 64));
}

pub fn drawSelector(c: *ui.Context, l: Locale, p: catalog.Provider, frame: Frame, index: usize) ?usize {
    if (p.lines.len == 0) note(c, t(l, "No endpoints configured.", "尚未配置端点。"));
    if (p.lines.len <= 1) return null;
    var labels: [64][]const u8 = undefined;
    const count = @min(p.lines.len, labels.len);
    for (labels[0..count], 0..) |*label, i| {
        const name = p.lineName(i);
        label.* = c.alloc().print("{d} · {s}", .{ i + 1, if (name.len == 0) p.lines[i] else name }) catch unreachable;
    }
    const picked = ui.select(c, t(l, "Select endpoint", "选择线路"), labels[0..count], if (index < count) index else null, .{ .key = "select-line", .width = @min(420, c.size.w * 0.5), .disabled = frame.blocked() }).picked orelse return null;
    return if (picked == index) null else picked;
}

fn compactField(c: *ui.Context, label: []const u8, buffer: *ui.EditBuffer, key: []const u8, read_only: bool) @typeInfo(@TypeOf(ui.textField)).@"fn".return_type.? {
    const m = c.theme.controls;
    c.theme.controls.gap = 4;
    defer c.theme.controls = m;
    return ui.textField(c, label, buffer, .{ .key = key, .inset = true, .read_only = read_only });
}
