//! Route settings draft. The host owns the target, validation rules and persistence.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("root.zig").Locale;
const compactField = @import("root.zig").compactField;

pub const Settings = struct {
    name: []const u8,
    url: []const u8,
    protocol: usize = 0,
};

pub const Props = struct {
    /// Unique labels in index order. Accepts up to 64 choices (the UI select limit).
    protocols: []const []const u8,
    can_remove: bool = false,
    blocked: bool = false,
    notice: ?[]const u8 = null,
    /// Pure validation: return the model-list URL to preview, or null for invalid input.
    /// Any temporary allocations should use the supplied frame allocator.
    validate_url: *const fn (std.mem.Allocator, []const u8, usize) ?[]const u8,
    /// Optional destructive button fill. The dialog chooses contrasting text.
    danger_color: ?ui.Color = null,
};

pub const Intent = union(enum) {
    save: Settings,
    remove,
};

const Draft = struct {
    name: ui.EditBuffer,
    url: ui.EditBuffer,
    protocol: usize,
    adding: bool,

    fn init(a: std.mem.Allocator, initial: ?Settings) !Draft {
        const settings = initial orelse Settings{ .name = "", .url = "" };
        var d: Draft = .{
            .name = .init(a),
            .url = .init(a),
            .protocol = settings.protocol,
            .adding = initial == null,
        };
        errdefer d.deinit();
        try d.name.setText(settings.name);
        try d.url.setText(settings.url);
        return d;
    }

    fn deinit(d: *Draft) void {
        d.name.deinit();
        d.url.deinit();
    }
};

const padding = 12;

pub const State = struct {
    allocator: std.mem.Allocator,
    draft: ?Draft = null,
    is_open: bool = false,
    confirming: bool = false,
    generation: u64 = 0,

    pub fn init(a: std.mem.Allocator) State {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *State) void {
        self.close();
    }

    pub fn close(self: *State) void {
        if (self.draft) |*d| d.deinit();
        self.draft = null;
        self.is_open = false;
        self.confirming = false;
    }

    /// Starts an add draft for null, or copies the route settings into an edit draft.
    pub fn show(self: *State, initial: ?Settings) !void {
        const next = try Draft.init(self.allocator, initial);
        self.close();
        self.draft = next;
        self.generation +%= 1;
        self.is_open = true;
    }

    /// Keep calling with the same key while closed so the dialog can restore its opener.
    /// On host failure keep the dialog open and pass a notice; on success call close.
    /// Save strings borrow draft storage until the next edit, show or close.
    pub fn draw(self: *State, c: *ui.Context, key: []const u8, locale: Locale, props: Props) ?Intent {
        self.confirming = self.is_open and self.confirming and props.can_remove;
        const width = @min(640, @max(0, c.size.w - 16));
        const height = @min(if (self.confirming) @as(f32, 164) else 308, @max(0, c.size.h - 16));
        const popup = ui.dialog(c, key, &self.is_open, .{ .w = width, .h = height }) orelse {
            if (self.confirming) {
                // Clicking outside the confirmation backs out to the edit form.
                self.confirming = false;
                self.is_open = true;
            } else {
                self.close();
            }
            return null;
        };
        const result = self.contents(c, locale, props, popup, width);
        popup.end();
        if (!self.is_open) {
            self.close();
            return null;
        }
        return result;
    }

    fn contents(self: *State, c: *ui.Context, l: Locale, props: Props, popup: anytype, width: f32) ?Intent {
        const d = if (self.draft) |*draft| draft else return null;
        const heading = if (self.confirming)
            t(l, "Delete route?", "删除线路？")
        else if (d.adding)
            t(l, "Add route", "新增线路")
        else
            t(l, "Route settings", "线路设置");
        popup.setName(heading);
        _ = popup.panel.p(padding).gap(8);
        {
            const title = ui.div(c).wFull().shrink(0);
            defer title.end();
            ui.text(c, heading, .{ .size = 16, .weight = .semibold, .truncate = true });
        }

        if (self.confirming) {
            if (c.input.preedit == null and c.input.ime_commit == null and c.input.keyPressed(.escape, .{})) {
                c.input.clearEvents();
                self.confirming = false;
                c.changed = true;
                return null;
            }
            {
                c.key("remove-body");
                const body = viewport(c);
                defer body.end();
                const text = ui.div(c).wFull().shrink(0).gap(8);
                defer text.end();
                note(c, t(l, "This will remove the route.", "此操作将删除该线路。"));
                if (props.notice) |message| note(c, message);
            }
            const actions = footer(c);
            defer actions.end();
            ui.spacer(c);
            if (ui.button(c, t(l, "Cancel", "取消"), .{ .key = "cancel-remove", .truncate = true }).clicked) {
                self.confirming = false;
                c.changed = true;
                return null;
            }
            const remove = dangerButton(c, "confirm-remove", t(l, "Confirm delete", "确认删除"), props.blocked, props.danger_color);
            focusDialog(c, popup.panel.id());
            return if (remove) .remove else null;
        }

        const ready, const submitted = form: {
            // Reset field and scroll state for a new draft without changing the modal key.
            c.keyInt(self.generation);
            const body = viewport(c);
            defer body.end();
            const fields = ui.div(c).wFull().shrink(0).gap(8);
            defer fields.end();
            if (props.notice) |message| note(c, message);
            const name = field(c, "name", t(l, "Route name", "线路名称"), t(l, "Optional", "选填"), &d.name, props.blocked);
            const url = field(c, "url", t(l, "API URL", "API 地址"), "https://api.example.com/v1", &d.url, props.blocked);
            protocolField(c, l, d, props, @max(0, width - 2 * padding));
            const preview = requestPreview(c, l, d, props);
            const edit_failed = name.failure != null or url.failure != null;
            if (!d.adding and !props.can_remove) note(c, t(l, "This route cannot be deleted.", "无法删除此线路。"));
            if (edit_failed) note(c, t(l, "Could not apply the text edit.", "无法应用文本编辑。"));
            break :form .{ !props.blocked and preview and !edit_failed, name.submitted or url.submitted };
        };
        const actions = footer(c);
        defer actions.end();
        if (!d.adding and dangerButton(c, "delete", t(l, "Delete route…", "删除线路…"), props.blocked or !props.can_remove, props.danger_color)) {
            self.confirming = true;
            c.changed = true;
            return null;
        }
        ui.spacer(c);
        if (ui.button(c, t(l, "Cancel", "取消"), .{ .key = "cancel", .truncate = true }).clicked) {
            popup.dismiss();
            return null;
        }
        const save = ui.button(c, t(l, "Save", "保存"), .{ .key = "save", .variant = .primary, .disabled = !ready, .truncate = true });
        focusDialog(c, popup.panel.id());
        if (ready and (save.clicked or submitted)) return .{ .save = .{
            .name = trimmed(d.name.text()),
            .url = trimmed(d.url.text()),
            .protocol = d.protocol,
        } };
        return null;
    }
};

fn viewport(c: *ui.Context) ui.Div {
    return ui.div(c).wFull().h(0).grow(1).scrollY();
}

fn footer(c: *ui.Context) ui.Div {
    return ui.div(c).row().wFull().shrink(0).itemsCenter().gap(6);
}

fn focusDialog(c: *ui.Context, panel: ui.Id) void {
    if (c.focus == 0 or !c.hasNode(c.focus)) c.setFocus(c.preferredFocusWithin(panel) orelse 0);
}

fn fieldGroup(c: *ui.Context, label: []const u8) ui.Div {
    const group = ui.div(c).wFull().gap(3);
    ui.text(c, label, .{ .size = 12, .weight = .semibold });
    return group;
}

fn field(c: *ui.Context, key: []const u8, label: []const u8, hint: []const u8, buffer: *ui.EditBuffer, blocked: bool) @typeInfo(@TypeOf(ui.textField)).@"fn".return_type.? {
    const group = fieldGroup(c, label);
    defer group.end();
    return compactField(c, label, buffer, .{ .key = key, .placeholder = hint, .read_only = blocked });
}

fn protocolField(c: *ui.Context, l: Locale, d: *Draft, props: Props, width: f32) void {
    const label = t(l, "Protocol", "协议");
    const group = fieldGroup(c, label);
    defer group.end();
    switch (props.protocols.len) {
        0 => note(c, t(l, "No protocols available.", "没有可用的协议。")),
        1 => {
            d.protocol = 0;
            const row = ui.div(c).row().wFull().h(26).itemsCenter().px(6).clip()
                .bg(c.theme.content_background orelse c.theme.background).border(c.theme.border, c.theme.controls.stroke).rounded(c.theme.radius);
            ui.text(c, props.protocols[0], .{ .size = 12, .truncate = true });
            row.end();
            note(c, t(l, "Only this protocol is available.", "仅支持此协议。"));
        },
        else => {
            const selected = if (d.protocol < props.protocols.len) d.protocol else null;
            const pick = ui.select(c, label, props.protocols, selected, .{
                .key = "protocol",
                .width = width,
                .placeholder = t(l, "Choose a protocol", "选择协议"),
                .compact = true,
                .disabled = props.blocked,
            });
            if (pick.picked) |index| d.protocol = index;
        },
    }
}

fn requestPreview(c: *ui.Context, l: Locale, d: *const Draft, props: Props) bool {
    const group = fieldGroup(c, t(l, "Model list request", "模型列表请求"));
    defer group.end();
    const url = trimmed(d.url.text());
    if (url.len == 0) {
        note(c, t(l, "Enter an API URL to preview the request.", "输入 API 地址以预览请求。"));
    } else if (d.protocol < props.protocols.len) {
        if (props.validate_url(c.alloc(), url, d.protocol)) |preview| {
            ui.textf(c, .{ .size = 11, .mono = true, .wrap = true, .color = c.theme.muted }, "GET {s}", .{preview});
            return true;
        }
        note(c, t(l, "Invalid API URL.", "API 地址无效。"));
    } else {
        note(c, t(l, "A protocol is required to preview the request.", "需要指定协议才能预览请求。"));
    }
    return false;
}

fn dangerButton(c: *ui.Context, key: []const u8, label: []const u8, disabled: bool, color: ?ui.Color) bool {
    if (disabled) return ui.button(c, label, .{ .key = key, .disabled = true, .truncate = true }).clicked;

    const theme = c.theme;
    defer c.theme = theme;
    const fill = if (color) |custom| custom.withAlpha(1) else ui.Color.hex(0xb42318);
    // Choose the higher-contrast ink and shift backgrounds away from it on interaction.
    const use_dark_ink = color != null and
        0.2126 * linearChannel(fill.r) + 0.7152 * linearChannel(fill.g) + 0.0722 * linearChannel(fill.b) > 0.179;
    c.theme.accent = fill;
    c.theme.accent_text = if (use_dark_ink) .black else .white;
    const toward: f32 = if (use_dark_ink) 1 else 0;
    c.theme.accent_hover = mix(fill, toward, 0.12);
    c.theme.accent_pressed = mix(fill, toward, 0.24);
    return ui.button(c, label, .{ .key = key, .variant = .primary, .truncate = true }).clicked;
}

fn linearChannel(channel: f32) f32 {
    return if (channel <= 0.04045) channel / 12.92 else std.math.pow(f32, (channel + 0.055) / 1.055, 2.4);
}

fn mix(color: ui.Color, toward: f32, amount: f32) ui.Color {
    return .{
        .r = color.r + (toward - color.r) * amount,
        .g = color.g + (toward - color.g) * amount,
        .b = color.b + (toward - color.b) * amount,
    };
}

fn note(c: *ui.Context, message: []const u8) void {
    ui.text(c, message, .{ .size = 12, .wrap = true, .color = c.theme.muted });
}

fn trimmed(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\n");
}

fn t(l: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (l == .zh_cn) zh else en;
}
