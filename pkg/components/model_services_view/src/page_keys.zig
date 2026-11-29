//! API-key controls, drafts and short-lived reveals.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("root.zig").Locale;
const widgets = @import("page_widgets.zig");
const t = widgets.t;
const caption = widgets.caption;
const section = widgets.section;
const link = widgets.link;
const button = widgets.button;
const trimmed = widgets.trimmed;
const catalog = @import("catalog.zig");
const forms = @import("page_forms.zig");
const types = @import("page_types.zig");
const Frame = types.Frame;
const KeyTarget = types.KeyTarget;
const secret_field = @import("secret_field.zig");
const max_secret_bytes = secret_field.max_bytes;
const reveal_duration_ms = 15_000;

pub const Check = struct {
    id: u32,
    result: union(enum) { success: usize, unauthorized, tls_failed, timeout, failed },
};

const Props = struct {
    secret: *secret_field.Field,
    icons: ?*ui.SvgCache,
    checks: []const Check,
    line_index: usize,
    form: *forms.Mode,
    form_open: *bool,
};

pub const State = struct {
    key_action_ids: [4]ui.Id = @splat(0),
    revealed: struct {
        bytes: [max_secret_bytes]u8 = undefined,
        len: usize = 0,
        until: u64 = 0,
        target: ?KeyTarget = null,
    } = .{},
    key_label: ui.EditBuffer,
    editing_key: ?u32 = null,
    confirming_key: ?u32 = null,

    pub fn init(a: std.mem.Allocator) State {
        return .{ .key_label = .init(a) };
    }

    pub fn deinit(self: *State) void {
        _ = self.mask();
        self.key_label.deinit();
    }

    pub fn mask(self: *State) bool {
        const visible = self.revealed.target != null;
        secret_field.wipe(self.revealed.bytes[0..self.revealed.len]);
        self.revealed.len = 0;
        self.revealed.target = null;
        return visible;
    }

    pub fn reveal(self: *State, request: @FieldType(types.Action, "reveal_key"), bytes: []const u8) !void {
        _ = self.mask();
        if (bytes.len == 0 or bytes.len > max_secret_bytes or !secret_field.plainToken(bytes)) return error.InvalidProviderKey;
        @memcpy(self.revealed.bytes[0..bytes.len], bytes);
        self.revealed.len = bytes.len;
        self.revealed.target = request.target;
        self.revealed.until = request.requested_at + reveal_duration_ms;
    }

    pub fn clearDraft(self: *State, secret: *secret_field.Field) void {
        _ = self.mask();
        secret.clear();
        self.editing_key = null;
        self.confirming_key = null;
        self.key_label.setText("") catch unreachable;
    }

    pub fn finish(self: *State, secret: *secret_field.Field, action: types.Action, status: types.Status, busy: bool) void {
        switch (action) {
            .save_key, .test_key => {
                if (status == .saved or (action == .test_key and busy)) self.clearDraft(secret);
            },
            .remove_key => |key| if (status == .saved) {
                self.confirming_key = null;
                if (self.editing_key == key.key_id) self.clearDraft(secret);
            },
            else => unreachable,
        }
    }

    fn editKey(self: *State, key: catalog.Key, secret: *secret_field.Field, status: *types.Status) void {
        self.clearDraft(secret);
        self.key_label.setText(key.label) catch {
            status.* = .storage_failed;
            return;
        };
        self.editing_key = key.id;
        status.* = .idle;
    }

    fn openManager(self: *State, props: Props, frame: Frame) void {
        self.clearDraft(props.secret);
        props.form.* = .keys;
        props.form_open.* = true;
        frame.status.* = .idle;
    }

    pub fn draw(self: *State, c: *ui.Context, l: Locale, p: catalog.Provider, frame: Frame, props: Props) void {
        {
            const box = section(c);
            defer box.end();
            {
                const row = ui.div(c).row().itemsCenter().gap(8);
                defer row.end();
                ui.text(c, t(l, "API key", "API 密钥"), .{ .size = 12 });
                if (p.has_key_site and link(c, "key-site", t(l, "Get API key", "获取密钥"), frame.blocked())) frame.action.* = .{ .key_site = p.id };
            }
            const saved = p.primaryKey();
            {
                const bar = ui.div(c).row().wFull().itemsCenter().gap(c.theme.controls.gap);
                defer bar.end();
                if (saved) |key| {
                    self.drawSavedKey(c, l, p, key, frame, props);
                } else {
                    _ = self.mask();
                    const field = ui.div(c).w(0).grow(1);
                    defer field.end();
                    if (props.form.* != .keys and props.secret.draw(c, t(l, "Enter API key", "API 密钥"), !frame.blocked()) and !frame.blocked()) frame.action.* = .{ .save_key = .{ .id = p.id, .key = props.secret.value() } };
                }
                if (ui.iconButton(c, "manage-keys", t(l, "Manage keys", "管理密钥"), .key, .{
                    .size = 24,
                    .disabled = frame.blocked(),
                    .svg = if (props.icons) |cache| .{ .cache = cache, .source = @embedFile("icons/key-round.svg") } else null,
                }).clicked) self.openManager(props, frame);
                const value = props.secret.value();
                if (props.secret.invalid) frame.status.* = .key_failed;
                if (frame.busy) {
                    if (button(c, "cancel-probe", t(l, "Cancel check", "取消检测"), frame.action.* != null)) frame.action.* = .cancel_probe;
                } else if (button(c, "detect", t(l, "Detect", "检测"), frame.blocked() or props.line_index >= p.lines.len or props.secret.invalid or (value.len == 0 and p.enabledKeyCount() == 0))) {
                    frame.action.* = if (value.len != 0)
                        .{ .test_key = .{ .id = p.id, .index = props.line_index, .key = value } }
                    else
                        .{ .detect = .{ .id = p.id, .index = props.line_index } };
                }
            }
            drawChecks(c, l, p, props.checks);
        }
        if (frame.options.key_strategy == .round_robin) {
            const strategy = section(c);
            defer strategy.end();
            caption(c, t(l, "Key usage strategy", "密钥使用方式"));
            ui.text(c, t(l, "Round robin", "轮询"), .{});
            caption(c, t(l, "Rotate between enabled keys.", "轮换使用已启用的密钥。"));
        }
    }

    fn drawChecks(c: *ui.Context, l: Locale, p: catalog.Provider, checks: []const Check) void {
        for (checks) |check| {
            for (p.keys) |key| {
                if (key.id != check.id) continue;
                const label = keyName(c, l, key);
                switch (check.result) {
                    .success => |count| if (l == .zh_cn)
                        ui.textf(c, .{ .size = 12, .color = c.theme.muted, .wrap = true }, "{s} — 检测到 {d} 个模型；原模型列表未修改。", .{ label, count })
                    else
                        ui.textf(c, .{ .size = 12, .color = c.theme.muted, .wrap = true }, "{s} — Found {d} models; saved models unchanged.", .{ label, count }),
                    else => ui.textf(c, .{ .color = c.theme.muted, .wrap = true }, "{s} — {s}", .{ label, switch (check.result) {
                        .unauthorized => t(l, "Authentication failed", "鉴权失败"),
                        .tls_failed => t(l, "TLS handshake failed", "TLS 握手失败"),
                        .timeout => t(l, "Connection timed out", "连接超时"),
                        .failed => t(l, "Connection failed", "连接失败"),
                        .success => unreachable,
                    } }),
                }
                break;
            }
        }
    }

    fn drawSavedKey(self: *State, c: *ui.Context, l: Locale, p: catalog.Provider, key: catalog.Key, frame: Frame, props: Props) void {
        const target: KeyTarget = .{ .id = p.id, .key_id = key.id };
        if (self.revealed.target) |shown| {
            if (!std.meta.eql(shown, target) or !c.window_active or c.time_ms >= self.revealed.until or
                frame.busy or c.input.keyPressed(.escape, .{})) _ = self.mask();
        }
        const visible = self.revealed.target != null;
        if (visible) c.frame_after_ms = @intCast(self.revealed.until - c.time_ms);

        const disabled = frame.blocked();
        c.key("saved-key");
        const field = ui.div(c).row().w(0).grow(1).h(28).px(8).gap(4).itemsCenter().rounded(5).clip();
        defer field.end();
        const group = field.interact(.{ .focusable = false });
        const pick = ui.div(c).row().w(0).grow(1).hFull().itemsCenter().gap(4).clip();
        const hit = pick.interact(.{ .name = t(l, "Open API key management", "打开 API 密钥管理"), .focusable = !disabled, .cursor = .hand });
        c.node(pick.index).semantic = .{ .button = .{ .disabled = disabled } };
        if (visible) {
            const style: ui.text_system.TextStyle = .{ .size = 12, .mono = true };
            const cv = ui.canvas(c, .{ .width = .fill, .height = .{ .px = c.text.lineHeight(style) } });
            cv.secretAscii(self.revealed.bytes[0..self.revealed.len], if (c.rectOf(hit.id)) |r| r.w else 0, style, c.theme.text);
        } else {
            ui.text(c, "********", .{ .size = 12, .mono = true, .color = c.theme.muted });
            if (key.label.len != 0) ui.text(c, c.alloc().dupe(u8, key.label) catch @panic("key label"), .{ .size = 12, .color = c.theme.muted, .truncate = true });
            if (p.keys.len > 1) ui.textf(c, .{ .size = 12, .color = c.theme.muted }, "+{d}", .{p.keys.len - 1});
        }
        pick.end();

        const focus_inside = hit.focused or (c.focus != 0 and std.mem.indexOfScalar(ui.Id, &self.key_action_ids, c.focus) != null);
        _ = field.border(if (focus_inside) c.theme.focus else c.theme.border, c.theme.controls.stroke);
        if (hit.clicked and !disabled) self.openManager(props, frame);
        if (!props.form_open.* and (group.hovered or focus_inside or visible)) {
            const opts: ui.IconButtonOptions = .{ .size = 22, .disabled = disabled };
            const copy = ui.iconButton(c, "copy-key", t(l, "Copy key", "复制密钥"), .copy, opts);
            const edit = ui.iconButton(c, "edit-key", t(l, "Edit key", "编辑密钥"), .pencil, opts);
            const remove = if (p.keys.len == 1) ui.iconButton(c, "delete-key", t(l, "Delete key", "删除密钥"), .trash, opts) else null;
            const eye = ui.iconButton(c, "show-key", if (visible) t(l, "Hide key", "隐藏密钥") else t(l, "Show key", "显示密钥"), if (visible) .eye else .eye_off, opts);
            self.key_action_ids = .{ copy.id, edit.id, if (remove) |r| r.id else 0, eye.id };
            if (copy.clicked) frame.action.* = .{ .copy_key = target };
            if (edit.clicked) {
                self.openManager(props, frame);
                self.editKey(key, props.secret, frame.status);
            }
            if (remove != null and remove.?.clicked) {
                self.openManager(props, frame);
                self.confirming_key = key.id;
            }
            if (eye.clicked) {
                if (visible) {
                    _ = self.mask();
                } else if (c.window_active) {
                    frame.action.* = .{ .reveal_key = .{ .target = target, .requested_at = c.time_ms } };
                }
            }
        }
    }

    pub fn drawManager(self: *State, c: *ui.Context, l: Locale, provider: ?catalog.Provider, secret: *secret_field.Field, frame: Frame, popup: forms.Popup) void {
        if (provider) |p| self.drawManagerContents(c, l, p, secret, frame);
        if (button(c, "close-keys", t(l, "Close keys", "关闭密钥管理"), frame.blocked())) popup.dismiss();
        if (c.focus == 0) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
    }

    fn drawManagerContents(self: *State, c: *ui.Context, l: Locale, p: catalog.Provider, secret: *secret_field.Field, frame: Frame) void {
        caption(c, t(l, "Saved keys", "已保存的密钥"));
        for (p.keys) |key| {
            c.keyInt(key.id);
            const row = ui.div(c).row().wFull().minH(32).px(6).gap(6).itemsCenter().rounded(6).border(c.theme.border, 1);
            defer row.end();
            const label = keyName(c, l, key);
            if (self.confirming_key == key.id) {
                ui.text(c, t(l, "Delete this key?", "删除此密钥？"), .{});
                ui.spacer(c);
                if (button(c, "confirm", t(l, "Delete", "删除"), frame.blocked())) frame.action.* = .{ .remove_key = .{ .id = p.id, .key_id = key.id } };
                if (button(c, "cancel", t(l, "Cancel", "取消"), frame.blocked())) self.confirming_key = null;
                continue;
            }
            {
                const name = ui.div(c).w(0).grow(1).clip();
                defer name.end();
                ui.text(c, label, .{ .truncate = true });
            }
            caption(c, "••••••••");
            if (ui.iconButton(c, "copy", t(l, "Copy key", "复制密钥"), .copy, .{ .size = 24, .disabled = frame.blocked() }).clicked) frame.action.* = .{ .copy_key = .{ .id = p.id, .key_id = key.id } };
            if (ui.iconButton(c, "edit", t(l, "Edit key", "编辑密钥"), .pencil, .{ .size = 24, .disabled = frame.blocked() }).clicked) self.editKey(key, secret, frame.status);
            if (ui.iconButton(c, "delete", t(l, "Delete key", "删除密钥"), .trash, .{ .size = 24, .disabled = frame.blocked() }).clicked) self.confirming_key = key.id;
            const toggle = c.alloc().print("{s}: {s}", .{ t(l, "Enable key", "启用密钥"), label }) catch @panic("key toggle label");
            var enabled = key.enabled;
            if (!frame.blocked() and ui.toggleStyled(c, toggle, &enabled, .{ .key = "enabled", .show_label = false, .track_width = 32, .inactive_thumb = c.theme.muted }).clicked) frame.action.* = .{ .enable_key = .{ .id = p.id, .key_id = key.id, .enabled = enabled } };
        }
        const editing = self.editing_key != null;
        {
            const row = ui.div(c).row().wFull().itemsCenter().gap(6);
            defer row.end();
            const label_submit = blk: {
                const wrap = ui.div(c).w(120).shrink(1);
                defer wrap.end();
                const label = t(l, "Key label", "密钥标签");
                break :blk ui.textField(c, label, &self.key_label, .{ .key = "key-label", .placeholder = label, .read_only = frame.blocked() }).submitted;
            };
            const key_submit = blk: {
                const wrap = ui.div(c).w(0).grow(1);
                defer wrap.end();
                break :blk secret.draw(c, t(l, "New API key", "新 API 密钥"), !frame.blocked());
            };
            const value = secret.value();
            const disabled = frame.blocked() or secret.invalid or (!editing and (value.len == 0 or p.keys.len >= frame.options.max_keys));
            if ((button(c, "save-key", if (editing) t(l, "Save", "保存") else t(l, "Add", "添加"), disabled) or label_submit or key_submit) and !disabled) {
                frame.action.* = .{ .save_key = .{ .id = p.id, .key_id = self.editing_key, .label = trimmed(self.key_label.text()), .key = if (value.len == 0) null else value } };
            }
        }
        if (editing) {
            caption(c, t(l, "Leave empty to keep the saved value", "留空则保留已保存的密钥"));
            if (button(c, "cancel-edit", t(l, "Cancel edit", "取消编辑"), frame.blocked())) self.clearDraft(secret);
        }
    }
};

fn keyName(c: *ui.Context, l: Locale, key: catalog.Key) []const u8 {
    return if (key.label.len == 0)
        c.alloc().print("{s} {d}", .{ t(l, "Key", "密钥"), key.id }) catch @panic("key label")
    else
        c.alloc().dupe(u8, key.label) catch @panic("key label");
}
