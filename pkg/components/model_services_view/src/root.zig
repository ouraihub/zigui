//! Model service components. Hosts own persistence, credentials and network requests.
const std = @import("std");
const ui = @import("zigui_ui");

pub const Locale = enum { en, zh_cn };
pub const Purpose = enum { chat, image, video, tts, stt, embedding, rerank, unknown };
pub const route = @import("route_dialog.zig");
pub const catalog = @import("catalog.zig");
pub const page = @import("page.zig");
pub const Page = page.Page;
pub const picker = @import("model_picker.zig");
pub const saved_models = @import("saved_models.zig");

/// Editable view data, independent of the host's catalog and storage schema.
pub const Settings = struct {
    name: []const u8 = "",
    group: []const u8 = "",
    purpose: Purpose = .chat,
    vision: bool = false,
    reasoning: bool = false,
    tools: bool = false,
    /// Bits 0–6: off, minimal, low, medium, high, extra high, max.
    efforts: u8 = 0,
};

pub const Intent = union(enum) {
    save: struct { model_id: []const u8, settings: Settings, create: bool },
    copy: []const u8,
};

const Draft = struct {
    id: ui.EditBuffer,
    name: ui.EditBuffer,
    group: ui.EditBuffer,
    create: bool,
    purpose: Purpose,
    vision: bool,
    reasoning: bool,
    tools: bool,
    efforts: u8,

    fn init(a: std.mem.Allocator, model_id: ?[]const u8, settings: Settings) !Draft {
        var d: Draft = .{
            .id = .init(a),
            .name = .init(a),
            .group = .init(a),
            .create = model_id == null,
            .purpose = settings.purpose,
            .vision = settings.vision,
            .reasoning = settings.reasoning,
            .tools = settings.tools,
            .efforts = settings.efforts,
        };
        errdefer d.deinit();
        try d.id.setText(model_id orelse "");
        try d.name.setText(settings.name);
        try d.group.setText(settings.group);
        return d;
    }

    fn deinit(d: *Draft) void {
        d.id.deinit();
        d.name.deinit();
        d.group.deinit();
    }

    fn save(d: *const Draft) Intent {
        return .{ .save = .{
            .model_id = d.id.text(),
            .settings = .{
                .name = d.name.text(),
                .group = d.group.text(),
                .purpose = d.purpose,
                .vision = d.vision,
                .reasoning = d.reasoning,
                .tools = d.tools,
                .efforts = d.efforts,
            },
            .create = d.create,
        } };
    }
};

pub const State = struct {
    allocator: std.mem.Allocator,
    draft: ?Draft = null,
    is_open: bool = false,
    more: bool = false,
    other_types: bool = false,
    generation: u32 = 0,

    pub fn init(a: std.mem.Allocator) State {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *State) void {
        self.close();
    }

    pub fn show(self: *State, model_id: ?[]const u8, settings: Settings) !void {
        const next = try Draft.init(self.allocator, model_id, settings);
        self.close();
        self.draft = next;
        self.generation +%= 1;
        self.is_open = true;
    }

    pub fn close(self: *State) void {
        if (self.draft) |*d| d.deinit();
        self.draft = null;
        self.is_open = false;
        self.more = false;
        self.other_types = false;
    }

    /// Call while closed as well, so ui.dialog can restore the opener after a host save.
    /// Intent text is borrowed from the draft until the next edit, show, or close.
    /// Hosts consume intents outside the frame, copying any strings needed by async work.
    /// On rejection, draw with a notice and keep the draft; on success, call close.
    pub fn draw(self: *State, c: *ui.Context, key: []const u8, locale: Locale, failure: ?[]const u8, blocked: bool) ?Intent {
        const w = @min(400, @max(0, c.size.w - 16));
        const h = @min(if (self.more) @as(f32, 620) else 344, @max(0, c.size.h - 24));
        const popup = ui.dialog(c, key, &self.is_open, .{ .w = w, .h = h }) orelse {
            if (self.draft != null) self.close();
            return null;
        };
        const result = self.contents(c, locale, failure, blocked, popup, w);
        popup.end();
        if (!self.is_open) {
            self.close();
            return null;
        }
        return result;
    }

    fn contents(self: *State, c: *ui.Context, l: Locale, failure: ?[]const u8, blocked: bool, popup: anytype, width: f32) ?Intent {
        const d = if (self.draft) |*draft| draft else return null;
        const heading = t(l, "Model settings", "模型设置");
        popup.setName(heading);
        _ = popup.panel.p(12).gap(10);
        {
            const title = ui.div(c).wFull().shrink(0);
            defer title.end();
            ui.text(c, heading, .{ .size = 16, .weight = .semibold });
        }
        var copy = false;
        var submitted = false;
        var edit_failed = false;
        {
            // Reset the scroll and field selection when opening another model, but
            // keep the outer dialog identity stable for opener focus restoration.
            c.keyInt(self.generation);
            const viewport = ui.div(c).wFull().h(0).grow(1).scrollY();
            defer viewport.end();
            const form = ui.div(c).wFull().gap(9).shrink(0);
            defer form.end();
            {
                const label = t(l, "Model ID", "模型 ID");
                const group = fieldGroup(c, label);
                defer group.end();
                if (d.create) {
                    const result = compactField(c, label, &d.id, .{ .key = "id", .placeholder = label, .read_only = blocked });
                    submitted = result.submitted;
                    edit_failed = result.failure != null;
                } else {
                    const row = ui.div(c).row().wFull().h(28).itemsCenter().gap(4).px(6)
                        .bg(c.theme.content_background orelse c.theme.background).border(c.theme.border, c.theme.controls.stroke).rounded(4);
                    defer row.end();
                    const value = ui.div(c).w(0).grow(1).clip();
                    ui.text(c, d.id.text(), .{ .size = 12, .truncate = true, .color = c.theme.muted });
                    value.end();
                    copy = ui.iconButton(c, "copy-id", t(l, "Copy model ID", "复制模型 ID"), .copy, .{ .size = 24, .disabled = blocked }).clicked;
                }
            }
            const name = field(c, "name", t(l, "Model name", "模型名称"), t(l, "Leave blank to use the model ID", "留空使用模型 ID"), &d.name, blocked);
            const group = field(c, "group", t(l, "Group name", "分组名称"), t(l, "Leave blank to group automatically", "留空自动分组"), &d.group, blocked);
            submitted = submitted or name.submitted or group.submitted;
            edit_failed = edit_failed or name.failure != null or group.failure != null;
            {
                const label = t(l, "Purpose", "用途");
                const purpose_group = fieldGroup(c, label);
                defer purpose_group.end();
                const picked = ui.select(c, label, &.{ t(l, "Conversation", "对话"), t(l, "Image generation", "图像生成") }, switch (d.purpose) {
                    .chat => 0,
                    .image => 1,
                    else => null,
                }, .{
                    .key = "purpose",
                    .width = @max(0, width - 30),
                    .placeholder = purposeLabel(l, d.purpose),
                    .compact = true,
                    .disabled = blocked,
                });
                if (picked.picked) |index| d.purpose = if (index == 0) .chat else .image;
                note(c, switch (d.purpose) {
                    .chat => t(l, "For text conversation.", "用于文本对话。"),
                    .image => t(l, "Generates images from text descriptions.", "根据文字描述生成图像。"),
                    else => t(l, "Change this model type in More settings.", "可在更多设置中调整当前模型类型。"),
                });
            }
            {
                const row = chipRow(c);
                defer row.end();
                if (chip(c, "more", if (self.more) t(l, "Less settings", "收起设置") else t(l, "More settings", "更多设置"), self.more, blocked, if (self.more) .chevrons else .chevron_down)) {
                    self.more = !self.more;
                    c.changed = true;
                }
            }
            if (self.more) self.advanced(c, l, d, blocked, @max(0, width - 24));
        }
        const need_id = std.mem.trim(u8, d.id.text(), " \t\r\n").len == 0;
        const local_failure: ?[]const u8 = if (edit_failed) t(l, "Could not apply the text edit.", "无法应用文本编辑。") else null;
        if (failure orelse local_failure) |message| {
            const notice = ui.div(c).wFull().maxH(44).shrink(0).scrollY().px(6).py(3)
                .rounded(c.theme.radius).border(c.theme.accent, c.theme.controls.stroke);
            defer notice.end();
            ui.text(c, message, .{ .size = 12, .wrap = true });
        }
        const save = actions: {
            const footer = ui.div(c).row().wFull().shrink(0).justifyEnd().itemsCenter().gap(6);
            defer footer.end();
            if (ui.button(c, t(l, "Cancel", "取消"), .{ .key = "cancel" }).clicked) {
                popup.dismiss();
                return null;
            }
            break :actions ui.button(c, t(l, "Save", "保存"), .{ .key = "save", .variant = .primary, .disabled = blocked or need_id or edit_failed }).clicked;
        };
        if (c.focus == 0 or !c.hasNode(c.focus)) c.setFocus(c.preferredFocusWithin(popup.panel.id()) orelse 0);
        if (!blocked and !need_id and !edit_failed and (save or submitted)) return d.save();
        if (copy) return .{ .copy = d.id.text() };
        return null;
    }

    fn advanced(self: *State, c: *ui.Context, l: Locale, d: *Draft, blocked: bool, width: f32) void {
        const section = ui.div(c).wFull().gap(8);
        defer section.end();
        const main_types = [_]Purpose{ .chat, .image, .embedding, .rerank };
        const other_types = [_]Purpose{ .video, .tts, .stt, .unknown };
        caption(c, t(l, "Model type", "模型类型"));
        typeRow(c, l, d, &main_types, blocked, width);
        const is_other = std.mem.findScalar(Purpose, &other_types, d.purpose) != null;
        const show_other = self.other_types or is_other;
        {
            const row = chipRow(c);
            defer row.end();
            if (chip(c, "other-types", t(l, "Other types", "其他类型"), show_other, blocked or is_other, .chevron_down)) self.other_types = !self.other_types;
        }
        if (show_other) typeRow(c, l, d, &other_types, blocked, width);
        if (d.purpose == .chat) {
            caption(c, t(l, "Model capabilities", "模型能力"));
            {
                const row = chipRow(c);
                defer row.end();
                if (chip(c, "reasoning", t(l, "Reasoning", "推理"), d.reasoning, blocked, null)) d.reasoning = !d.reasoning;
                if (chip(c, "tools", t(l, "Tool calling", "工具调用"), d.tools, blocked, null)) d.tools = !d.tools;
            }
            if (d.reasoning) {
                caption(c, t(l, "Reasoning effort", "推理强度"));
                const labels = [_][]const u8{
                    t(l, "Off", "关闭"),
                    t(l, "Minimal", "最低"),
                    t(l, "Low", "低"),
                    t(l, "Medium", "中"),
                    t(l, "High", "高"),
                    t(l, "Extra high", "极高"),
                    t(l, "Max", "最高"),
                };
                var flow = ChipFlow{ .c = c, .width = width };
                for (labels, effort_keys, 0..) |label, key, bit| {
                    const mask = @as(u8, 1) << @as(u3, @intCast(bit));
                    if (flow.add(key, label, d.efforts & mask != 0, blocked)) d.efforts ^= mask;
                }
                flow.end();
                note(c, t(l, "Choose supported levels. How these settings are used depends on the host application.", "勾选模型支持的档位。实际请求如何使用这些设置，由宿主应用决定。"));
            }
        }
        caption(c, t(l, "Input modalities", "输入模态"));
        const row = chipRow(c);
        defer row.end();
        if (chip(c, "vision", t(l, "Vision input", "视觉输入"), d.vision, blocked, null)) d.vision = !d.vision;
    }
};

fn fieldGroup(c: *ui.Context, title: []const u8) ui.Div {
    const group = ui.div(c).wFull().gap(3);
    caption(c, title);
    return group;
}

fn field(c: *ui.Context, key: []const u8, label: []const u8, hint: []const u8, buffer: *ui.EditBuffer, blocked: bool) @typeInfo(@TypeOf(ui.textField)).@"fn".return_type.? {
    const group = fieldGroup(c, label);
    defer group.end();
    return compactField(c, label, buffer, .{ .key = key, .placeholder = hint, .read_only = blocked });
}

pub fn compactField(c: *ui.Context, label: []const u8, buffer: *ui.EditBuffer, options: ui.TextFieldOptions) @typeInfo(@TypeOf(ui.textField)).@"fn".return_type.? {
    const old_font = c.theme.font_size;
    const old_gap = c.theme.controls.gap;
    c.theme.font_size = 12;
    c.theme.controls.gap = 6;
    defer {
        c.theme.font_size = old_font;
        c.theme.controls.gap = old_gap;
    }
    var opts = options;
    opts.background = c.theme.content_background orelse c.theme.background;
    return ui.textField(c, label, buffer, opts);
}

fn caption(c: *ui.Context, label: []const u8) void {
    ui.text(c, label, .{ .size = 12, .weight = .semibold });
}

fn note(c: *ui.Context, message: []const u8) void {
    ui.text(c, message, .{ .size = 12, .wrap = true, .color = c.theme.muted });
}

fn chipRow(c: *ui.Context) ui.Div {
    return ui.div(c).row().wFull().gap(4).itemsCenter();
}

fn chip(c: *ui.Context, key: []const u8, label: []const u8, selected: bool, disabled: bool, icon: ?ui.Icon) bool {
    c.key(key);
    const box = ui.div(c).row().h(23).px(6).gap(3).itemsCenter().rounded(4).clip();
    defer box.end();
    const hit = box.interact(.{ .name = label, .focusable = !disabled, .cursor = if (disabled) .arrow else .hand });
    c.node(box.index).semantic = .{ .button = .{ .disabled = disabled, .selected = selected } };
    const theme = c.theme;
    if (hit.pressed and !disabled) {
        _ = box.bg(theme.surface_pressed);
    } else if (selected or (hit.hovered and !disabled)) {
        _ = box.bg(if (selected) theme.tab_selected_background orelse theme.surface_hover else theme.surface_hover);
    }
    const border = if (hit.focused and !disabled) theme.focus else if (selected) theme.accent else theme.border;
    _ = box.border(border, if (hit.focused and !disabled) theme.controls.focus_width else theme.controls.stroke);
    ui.text(c, label, .{ .size = 12, .truncate = true, .color = if (disabled) theme.muted else if (selected) theme.accent else theme.text });
    if (icon) |kind| ui.icon(c, kind, null);
    return hit.clicked and !disabled;
}

fn typeRow(c: *ui.Context, l: Locale, d: *Draft, types: []const Purpose, blocked: bool, width: f32) void {
    var flow = ChipFlow{ .c = c, .width = width };
    defer flow.end();
    for (types) |kind| {
        if (flow.add(@tagName(kind), purposeLabel(l, kind), d.purpose == kind, blocked)) d.purpose = kind;
    }
}

const effort_keys = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

const ChipFlow = struct {
    c: *ui.Context,
    width: f32,
    used: f32 = 0,
    row: ?ui.Div = null,

    fn add(self: *ChipFlow, key: []const u8, label: []const u8, selected: bool, disabled: bool) bool {
        const size = self.c.text.width(label, .{ .size = 12 }) + 12;
        if (self.row == null or self.used + 4 + size > self.width) {
            self.end();
            self.row = chipRow(self.c);
        }
        self.used += (if (self.used > 0) @as(f32, 4) else 0) + size;
        return chip(self.c, key, label, selected, disabled, null);
    }

    fn end(self: *ChipFlow) void {
        if (self.row) |row| row.end();
        self.row = null;
        self.used = 0;
    }
};

fn purposeLabel(l: Locale, kind: Purpose) []const u8 {
    return switch (kind) {
        .chat => t(l, "Chat", "聊天"),
        .image => t(l, "Image", "图片"),
        .embedding => t(l, "Embedding", "向量"),
        .rerank => t(l, "Rerank", "重排"),
        .video => t(l, "Video", "视频"),
        .tts => t(l, "Speech synthesis", "语音合成"),
        .stt => t(l, "Speech recognition", "语音识别"),
        .unknown => t(l, "Unknown", "未知"),
    };
}

fn t(l: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (l == .zh_cn) zh else en;
}

test {
    _ = picker;
    _ = page;
}

test "draft owns model text and preserves metadata" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    var id = "existing".*;
    var name = "Display".*;
    var group = "Custom".*;
    try state.show(&id, .{ .name = &name, .group = &group, .purpose = .image, .vision = true, .efforts = 0b0101010 });
    id[0] = 'X';
    name[0] = 'X';
    group[0] = 'X';
    const saved = state.draft.?.save().save;
    try std.testing.expectEqualStrings("existing", saved.model_id);
    try std.testing.expectEqualStrings("Display", saved.settings.name);
    try std.testing.expectEqualStrings("Custom", saved.settings.group);
    try std.testing.expectEqual(Purpose.image, saved.settings.purpose);
    try std.testing.expect(saved.settings.vision and !saved.create);
    try std.testing.expectEqual(@as(u8, 0b0101010), saved.settings.efforts);

    state.more = true;
    try state.show(null, .{});
    try std.testing.expect(state.is_open and !state.more);
    try std.testing.expect(state.draft.?.save().save.create);
    try std.testing.expectEqualStrings("", state.draft.?.id.text());
    state.close();
    try std.testing.expect(!state.is_open and state.draft == null);
}
