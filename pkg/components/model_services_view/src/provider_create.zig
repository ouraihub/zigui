//! Custom provider draft and dialog. The host owns image selection and persistence.
const std = @import("std");
const ui = @import("zigui_ui");
const model = @import("root.zig");
const Locale = model.Locale;
const types = @import("page_types.zig");
const avatar = @import("provider_avatar.zig");
const words = @import("page_widgets.zig");
const t = words.t;
const padding: f32 = 20;

pub const State = struct {
    gpa: std.mem.Allocator,
    name: ui.EditBuffer,
    url: ui.EditBuffer,
    key: @import("secret_field.zig").Field = .{},
    query: ui.EditBuffer,
    icon: union(enum) { initial, builtin: []const u8, image: []u8 } = .initial,
    cache: avatar.Cache = .{},
    generation: u64 = 0,
    protocol: usize = 0,
    preset: ?usize = null,
    more: bool = false,
    picker: bool = false,

    pub fn init(a: std.mem.Allocator) State {
        var result: State = .{ .gpa = a, .name = .init(a), .url = .init(a), .query = .init(a) };
        result.name.max_bytes = 256;
        result.url.max_bytes = 2048;
        result.query.max_bytes = 128;
        return result;
    }

    pub fn deinit(s: *State) void {
        s.close();
        s.name.deinit();
        s.url.deinit();
        s.query.deinit();
        s.cache.deinit(s.gpa);
    }

    pub fn prepare(s: *State) !void {
        s.close();
        s.generation +%= 1;
        try s.name.setText("");
        try s.url.setText("");
        try s.query.setText("");
        s.protocol = 0;
        s.preset = null;
        s.more = false;
    }

    pub fn close(s: *State) void {
        s.key.clear();
        s.setIcon(.initial);
        s.picker = false;
    }

    pub fn adoptImage(s: *State, bytes: []u8) void {
        s.setIcon(.{ .image = bytes });
    }

    fn setIcon(s: *State, icon: @FieldType(State, "icon")) void {
        if (s.icon == .image) s.gpa.free(s.icon.image);
        s.icon = icon;
    }

    fn iconValue(s: *const State) ?[]const u8 {
        return switch (s.icon) {
            .initial => null,
            .builtin => |id| id,
            .image => |bytes| bytes,
        };
    }

    pub fn draw(s: *State, c: *ui.Context, l: Locale, open: *bool, frame: types.Frame) void {
        const size: ui.Size = .{ .w = @min(576, @max(0, c.size.w - 24)), .h = @min(if (s.more) @as(f32, 678) else 604, @max(0, c.size.h - 16)) };
        const modal = ui.fixedDialog(c, "provider-create-dialog", open, size) orelse return;
        defer {
            modal.end();
            if (!open.*) s.close();
        }
        const heading = t(l, "Add custom provider", "添加自定义提供商");
        modal.setName(heading);
        _ = modal.panel.p(padding).gap(12).rounded(14).bg(c.theme.panel_background orelse c.theme.surface);
        const blocked = frame.blocked();
        {
            const row = ui.div(c).row().wFull().h(24).shrink(0).itemsCenter();
            defer row.end();
            ui.text(c, heading, .{ .weight = .semibold, .size = 16, .truncate = true });
            ui.spacer(c);
            if (ui.iconButton(c, "close-create", t(l, "Close", "关闭"), .close, .{ .size = 24, .icon_size = 12, .disabled = blocked }).clicked) {
                modal.dismiss();
                return;
            }
        }
        const name_field, const submitted, const url_valid = form: {
            c.keyInt(s.generation);
            const was_more = s.more;
            const viewport = ui.div(c).wFull().h(0).grow(1).scrollY().clip();
            defer viewport.end();
            const body = ui.div(c).wFull().gap(17).shrink(0);
            defer body.end();
            s.drawAvatar(c, l, frame);
            const name_label = t(l, "Provider name", "提供商名称");
            const name_field = field(c, "create-name", name_label, t(l, "For example, OpenAI", "例如 OpenAI"), &s.name, blocked, true);
            const key_submit = key: {
                const group = fieldGroup(c, t(l, "API key", "API 密钥"), false);
                defer group.end();
                const controls = c.theme.controls;
                defer c.theme.controls = controls;
                c.theme.controls.gap = 7;
                break :key s.key.drawWithHint(c, t(l, "API key", "API 密钥"), t(l, "Enter API key (optional)", "输入 API 密钥（可选）"), !blocked);
            };
            const url_field, const url_valid = s.endpoint(c, l, @max(0, size.w - padding * 2), frame);
            s.moreSettings(c, l, @max(0, size.w - padding * 2), frame);
            if (s.more and !was_more) c.node(viewport.index).style.reveal_scroll_end_y = true;
            break :form .{ name_field.id, name_field.submitted or key_submit or url_field.submitted, url_valid };
        };
        const name = words.trimmed(s.name.text());
        const url = words.trimmed(s.url.text());
        const key = s.key.value();
        if (frame.status.* != .saved) if (words.message(frame.status.*, l)) |text| {
            const feedback = ui.div(c).wFull().maxH(44).scrollY().shrink(0);
            words.note(c, text);
            feedback.end();
        };
        const footer = ui.div(c).row().wFull().shrink(0).justifyEnd().itemsCenter().gap(6);
        defer footer.end();
        if (compact(c, "cancel-create", t(l, "Cancel", "取消"), blocked)) {
            modal.dismiss();
            return;
        }
        const ready = !frame.blocked() and !s.picker and name.len != 0 and url_valid and !s.key.invalid and (key.len == 0 or url.len != 0);
        const add = ui.button(c, t(l, "Add", "添加"), .{ .key = "submit-provider", .height = 28, .pad_x = 10, .variant = if (ready) .primary else .secondary, .disabled = !ready });
        if (!s.picker and (c.focus == 0 or !c.hasNode(c.focus))) c.setFocus(name_field);
        if (ready and (add.clicked or submitted)) frame.action.* = .{ .create = .{
            .name = name,
            .url = url,
            .protocol = s.protocol,
            .key = if (key.len == 0) null else key,
            .avatar = s.iconValue(),
        } };
    }

    fn endpoint(s: *State, c: *ui.Context, l: Locale, width: f32, frame: types.Frame) struct { FieldResponse, bool } {
        const box = ui.div(c).wFull().gap(7).shrink(0);
        defer box.end();
        ui.text(c, t(l, "Endpoint settings", "端点设置"), .{ .size = 14, .weight = .semibold });
        const label = t(l, "Protocol", "协议");
        const protocols = frame.options.protocols;
        if (protocols.len != 0) {
            const group = fieldGroup(c, label, false);
            defer group.end();
            const selected = if (s.protocol < protocols.len) s.protocol else 0;
            if (ui.select(c, label, protocols, selected, .{ .width = width, .height = 28, .disabled = frame.blocked(), .key = "create-protocol" }).picked) |index| s.protocol = index;
        }
        const field_response = field(c, "create-endpoint", t(l, "API URL", "API 地址"), "Base URL: https://example.com", &s.url, frame.blocked(), false);
        const url = words.trimmed(s.url.text());
        var valid = url.len == 0 or protocols.len == 0;
        if (url.len != 0 and protocols.len != 0) {
            if (frame.options.preview_url(c.alloc(), url, s.protocol)) |preview| {
                ui.textf(c, .{ .size = 11, .mono = true, .wrap = true, .color = c.theme.muted }, "GET {s}", .{preview});
                valid = true;
            } else words.note(c, t(l, "Check the API URL and protocol.", "请检查 API 地址和协议。"));
        }
        if (url.len == 0 and s.key.value().len != 0) words.note(c, t(l, "Enter an API URL before saving a key.", "填写 API 地址后才能保存密钥。"));
        if (s.key.invalid) words.note(c, t(l, "Clear the API key and enter a valid token.", "请清空密钥并输入有效的 API 密钥。"));
        return .{ field_response, valid };
    }

    fn moreSettings(s: *State, c: *ui.Context, l: Locale, width: f32, frame: types.Frame) void {
        const presets = frame.options.presets;
        if (presets.len == 0) return;
        const box = ui.div(c).wFull().shrink(0).gap(7);
        defer box.end();
        ui.divider(c);
        {
            c.key("provider-more");
            const label = t(l, "More settings", "更多设置");
            const row = ui.div(c).row().wFull().h(28).itemsCenter().px(9).rounded(c.theme.radius);
            defer row.end();
            const hit = row.interact(.{ .name = label, .focusable = !frame.blocked() });
            c.node(row.index).semantic = .{ .button = .{ .disabled = frame.blocked(), .selected = s.more } };
            if (s.more or hit.hovered) _ = row.bg(c.theme.surface_hover);
            _ = row.border(if (hit.focused or s.more) c.theme.focus else c.theme.border, c.theme.controls.stroke);
            ui.text(c, label, .{ .size = 13 });
            ui.spacer(c);
            ui.icon(c, if (s.more) .chevrons else .chevron_down, null);
            if (hit.clicked and !frame.blocked()) {
                s.more = !s.more;
                c.changed = true;
            }
        }
        if (!s.more) return;
        const label = t(l, "Create from a preset (optional)", "从预设创建（可选）");
        ui.text(c, label, .{ .size = 13 });
        ui.text(c, t(l, "Create an independent provider. You can customize its API URL and key.", "按预设建立独立服务商，API 地址和密钥可单独配置。"), .{ .size = 12, .color = c.theme.muted, .wrap = true });
        const labels = c.alloc().alloc([]const u8, presets.len) catch @panic("provider preset labels");
        for (presets, labels) |preset, *item| item.* = preset.name;
        const response = ui.select(c, label, labels, s.preset, .{ .width = width, .key = "create-preset", .height = 28, .placeholder = t(l, "Choose a provider preset…", "选择服务商预设…"), .disabled = frame.blocked() });
        if (response.picked) |index| {
            const url = words.trimmed(s.url.text());
            if (url.len == 0 or (s.preset != null and std.mem.eql(u8, url, presets[s.preset.?].url))) {
                s.url.setText(presets[index].url) catch {
                    frame.status.* = .storage_failed;
                    return;
                };
            }
            s.protocol = presets[index].protocol;
            s.preset = index;
            frame.status.* = .idle;
            c.changed = true;
        }
    }

    fn drawAvatar(s: *State, c: *ui.Context, l: Locale, frame: types.Frame) void {
        const section = ui.div(c).wFull().itemsCenter().gap(8).shrink(0);
        defer section.end();
        avatar.draw(&s.cache, c, s.name.text(), s.iconValue(), 76);
        const row = ui.div(c).row().itemsCenter().gap(4).scrollX().maxW(@max(0, c.size.w - 2 * padding - 24));
        defer row.end();
        if (compact(c, "upload-avatar", t(l, "Upload image", "图片上传"), frame.blocked() or !frame.options.can_import_avatar)) frame.action.* = .{ .pick_provider_avatar = s.generation };
        const label = t(l, "Built-in avatars", "内置头像");
        c.key("choose-avatar");
        const trigger = ui.div(c).row().h(28).px(10).center().rounded(c.theme.radius);
        const hit = trigger.interact(.{ .name = label, .focusable = !frame.blocked(), .cursor = if (frame.blocked()) .arrow else .hand });
        c.node(trigger.index).semantic = .{ .button = .{ .disabled = frame.blocked(), .selected = s.picker } };
        _ = trigger.bg(if (hit.hovered or s.picker) c.theme.surface_hover else c.theme.surface)
            .border(if (hit.focused) c.theme.focus else c.theme.border, c.theme.controls.stroke);
        ui.text(c, label, .{ .truncate = true, .color = if (frame.blocked()) c.theme.muted else c.theme.text });
        trigger.end();
        if (hit.clicked and !frame.blocked()) {
            s.picker = !s.picker;
            s.query.setText("") catch {};
        }
        if (compact(c, "reset-avatar", t(l, "Reset avatar", "重置头像"), frame.blocked() or s.icon == .initial)) {
            s.setIcon(.initial);
            frame.status.* = .idle;
        }
        s.avatarPicker(c, l, hit.id, frame);
    }

    fn avatarPicker(s: *State, c: *ui.Context, l: Locale, anchor: ui.Id, frame: types.Frame) void {
        const width = @min(368, @max(0, c.size.w - 24));
        const height = @min(288, c.size.h * 0.55);
        const popup = ui.menuAboveEnd(c, "provider-avatars", &s.picker, anchor, .{ .w = width, .h = height }) orelse return;
        defer popup.end();
        popup.setName(t(l, "Choose a built-in avatar", "选择内置头像"));
        const search = t(l, "Search avatars", "搜索头像");
        const query = model.compactField(c, search, &s.query, .{ .placeholder = search });
        if (c.focus == 0) c.setFocus(query.id);
        const list = ui.scrollArea(c, t(l, "Avatar grid", "头像列表"), @max(0, height - 48));
        defer list.end();
        const columns: usize = 5;
        const cell: f32 = @max(1, @min(50, (width - 3 * c.theme.controls.gap - 16) / columns));
        var row: ?ui.Div = null;
        defer if (row) |group| group.end();
        var count: usize = 0;
        for (avatar.choices) |item| {
            if (!words.matches(item.label, s.query.text()) and !words.matches(item.id, s.query.text())) continue;
            if (count % columns == 0) {
                if (row) |group| group.end();
                row = ui.div(c).row().gap(4).shrink(0);
            }
            count += 1;
            c.key(item.id);
            const button = ui.div(c).size(cell, cell).center().rounded(cell / 2).border(c.theme.border, c.theme.controls.stroke);
            defer button.end();
            const hit = button.interact(.{ .name = item.label, .cursor = .hand });
            c.node(button.index).semantic = .{ .button = .{} };
            if (hit.hovered or hit.focused) _ = button.border(c.theme.focus, c.theme.controls.focus_width);
            avatar.draw(&s.cache, c, item.label, item.id, @max(1, cell - 4));
            ui.tooltip(c, hit.id, item.label);
            if (hit.clicked) {
                s.setIcon(.{ .builtin = item.id });
                frame.status.* = .idle;
                popup.dismiss();
                return;
            }
        }
        if (count == 0) words.note(c, t(l, "No matching avatars", "没有匹配的头像"));
    }
};

const FieldResponse = @typeInfo(@TypeOf(ui.textField)).@"fn".return_type.?;

fn fieldGroup(c: *ui.Context, label: []const u8, required: bool) ui.Div {
    const group = ui.div(c).wFull().gap(5).shrink(0);
    const row = ui.div(c).row().gap(3).itemsCenter();
    ui.text(c, label, .{ .size = 13, .weight = if (required) .semibold else null });
    if (required) ui.text(c, "*", .{ .size = 12, .color = c.theme.accent });
    row.end();
    return group;
}

fn field(c: *ui.Context, id: []const u8, label: []const u8, hint: []const u8, value: *ui.EditBuffer, blocked: bool, required: bool) FieldResponse {
    const group = fieldGroup(c, label, required);
    defer group.end();
    return ui.textField(c, label, value, .{ .key = id, .placeholder = hint, .read_only = blocked, .font_size = 13, .padding = 7 });
}

fn compact(c: *ui.Context, id: []const u8, label: []const u8, disabled: bool) bool {
    return ui.button(c, label, .{ .key = id, .height = 28, .pad_x = 10, .disabled = disabled, .truncate = true }).clicked;
}
