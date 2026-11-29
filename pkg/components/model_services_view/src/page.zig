//! Provider management view. The host owns persistence, credentials and requests.
const std = @import("std");
const ui = @import("zigui_ui");
const model_editor = @import("root.zig");
const Locale = model_editor.Locale;
const catalog = @import("catalog.zig");
const secret_field = @import("secret_field.zig");
const picker = @import("model_picker.zig");
const saved_list = @import("saved_models.zig");
const route_editor = model_editor.route;
const types = @import("page_types.zig");
const keys = @import("page_keys.zig");
const routes = @import("page_routes.zig");
const forms = @import("page_forms.zig");
const models = @import("page_models.zig");
const widgets = @import("page_widgets.zig");
const t = widgets.t;
const title = widgets.title;
const note = widgets.note;
const iconAction = widgets.iconAction;
const matches = widgets.matches;
const searchField = widgets.searchField;
const message = widgets.message;

pub const Options = types.Options;
const Intent = types.Action;
pub const Action = Intent;
pub const Status = types.Status;
pub const KeyCheck = keys.Check;

pub const Page = struct {
    pub const Action = Intent;

    /// Borrowed, credential-free snapshot. Keep it alive through draw and action handling.
    providers: []const catalog.Provider = &.{},
    options: Options = .{},
    busy: bool = false,
    status: Status = .idle,
    /// Consume after draw; payload strings are borrowed until clearAction or another draw.
    action: ?Intent = null,
    selected: ?u32 = null,
    line_index: usize = 0,
    form_open: bool = false,
    capability_filter: usize = 0,
    inline_endpoint: ui.EditBuffer,
    inline_target: ?types.Item = null,
    inline_failed: bool = false,
    secret: secret_field.Field = .{},
    icons: ?*ui.SvgCache = null,
    key_checks: [64]KeyCheck = undefined,
    key_check_len: usize = 0,
    discovery: picker.State,
    model_settings: model_editor.State,
    route_settings: route_editor.State,

    // Keep host-writable fields above as the authoritative state. Subviews
    // borrow these fields for the frame and own only their private UI state.
    key_ui: keys.State,
    route_ui: routes.State = .{},
    model_ui: models.State,
    provider_form: forms.State,
    form: forms.Mode = .none,
    filter: usize = 0,
    search: ui.EditBuffer,
    /// Workbench navigation can queue a switch behind the current endpoint commit.
    pending_provider: ?u32 = null,
    pending_line: ?usize = null,
    pending_endpoint_form: ?routes.PendingDialog = null,

    /// Borrow candidates until the next discovery, provider selection, dismissal or hide.
    pub fn showDiscovery(self: *Page, candidates: []const []const u8) void {
        self.status = .idle;
        self.discovery.open(candidates, self.options.candidate_purpose, self.options.candidate_group);
        self.secret.clear();
    }

    pub fn init(gpa: std.mem.Allocator) Page {
        return .{
            .search = .init(gpa),
            .inline_endpoint = .init(gpa),
            .key_ui = .init(gpa),
            .provider_form = .init(gpa),
            .model_ui = .init(gpa),
            .discovery = .init(gpa),
            .model_settings = .init(gpa),
            .route_settings = .init(gpa),
        };
    }

    pub fn deinit(self: *Page) void {
        self.hide();
        self.search.deinit();
        self.inline_endpoint.deinit();
        self.key_ui.deinit();
        self.provider_form.deinit();
        self.model_ui.deinit();
        self.discovery.deinit();
        self.model_settings.deinit();
        self.route_settings.deinit();
    }

    pub fn clearAction(self: *Page) void {
        if (self.action) |action| switch (action) {
            .save_key, .test_key, .remove_key => self.key_ui.finish(&self.secret, action, self.status, self.busy),
            .create, .rename, .delete => {
                if (self.status == .saved) self.form_open = false;
            },
            .save_model => if (self.status == .saved) self.model_settings.close(),
            .edit_line, .save_line, .remove_line => {
                self.routeView().finish(action, self.status, self.providers, &self.line_index);
            },
            else => {},
        };
        self.action = null;
        if (self.status == .saved) {
            if (self.pending_provider) |id| self.select(id);
            if (self.pending_line) |index| self.changeLine(index);
            if (self.pending_endpoint_form) |pending| {
                if (self.selectedProvider()) |p| self.openEndpoint(pending.locale, p, pending.mode);
            }
        }
        self.pending_provider = null;
        self.pending_line = null;
        self.pending_endpoint_form = null;
    }

    pub fn hide(self: *Page) void {
        self.clearAction();
        self.key_ui.clearDraft(&self.secret);
        self.key_check_len = 0;
        self.discovery.close();
        self.model_settings.close();
        self.routeView().close();
        self.form = .none;
        self.form_open = false;
    }

    fn blocked(self: *const Page) bool {
        return self.busy or self.action != null;
    }

    fn frame(self: *Page) types.Frame {
        return .{ .options = &self.options, .action = &self.action, .status = &self.status, .busy = self.busy };
    }

    fn modalOpen(self: *const Page) bool {
        return self.form_open or self.route_settings.is_open or self.model_settings.is_open or self.discovery.is_open;
    }

    fn selectedProvider(self: *const Page) ?catalog.Provider {
        for (self.providers) |p| if (p.id == self.selected) return p;
        return null;
    }

    fn select(self: *Page, id: ?u32) void {
        self.selected = id;
        self.form = .none;
        self.line_index = 0;
        self.discovery.close();
        self.model_settings.close();
        self.routeView().close();
        self.capability_filter = 0;
        self.status = .idle;
        self.key_ui.clearDraft(&self.secret);
        self.key_check_len = 0;
        self.model_ui.reset() catch {
            self.status = .storage_failed;
        };
    }

    fn changeLine(self: *Page, index: usize) void {
        self.maskKey();
        self.line_index = index;
        self.discovery.close();
        self.model_settings.close();
        self.routeView().close();
        self.status = .idle;
        self.key_check_len = 0;
    }

    pub fn commitInline(self: *Page) bool {
        if (self.blocked()) return false;
        const target = self.inline_target orelse return false;
        self.action = self.inlineEdit(target.id, target.index) orelse return false;
        return true;
    }

    pub fn inlineEdit(self: *const Page, id: u32, index: usize) ?Intent {
        if (self.modalOpen()) return null;
        return routes.inlineEdit(self.inline_target, self.inline_endpoint.text(), self.providers, .{ .id = id, .index = index });
    }

    pub fn maskKey(self: *Page) void {
        _ = self.key_ui.mask();
    }

    /// Copies an explicitly requested reveal; the host still owns and wipes its source.
    pub fn revealKey(self: *Page, request: @FieldType(Intent, "reveal_key"), bytes: []const u8) !void {
        try self.key_ui.reveal(request, bytes);
    }

    fn openForm(self: *Page, form: forms.Mode, text: []const u8) void {
        self.provider_form.prepare(form, text) catch {
            self.status = .storage_failed;
            return;
        };
        self.key_ui.clearDraft(&self.secret);
        self.form = form;
        self.form_open = true;
        self.status = .idle;
    }

    pub fn draw(self: *Page, c: *ui.Context, l: Locale, width: f32) ?ui.Id {
        const m = c.theme.controls;
        c.key("model-services");
        const page = ui.div(c).wFull().h(0).grow(1).p(16).gap(12)
            .bg(c.theme.content_background orelse c.theme.background);
        defer page.end();
        const body_width = @max(0, width - 32);
        const gap: f32 = 16;
        const rail_width: f32 = 208;
        const wide = body_width >= rail_width + gap + 360;
        const detail_width = if (wide) body_width - rail_width - gap else body_width;
        if (!wide) _ = page.scrollY();
        {
            const heading = ui.div(c).wFull().shrink(0);
            defer heading.end();
            title(c, t(l, "Model Services", "模型服务"), 1.05);
        }
        if (self.selected == null) {
            for (self.providers) |p| {
                if (p.preferred) {
                    self.selected = p.id;
                    break;
                }
            }
            if (self.selected == null and self.providers.len != 0) self.selected = self.providers[0].id;
        }
        var first: ?ui.Id = null;
        const columns = ui.div(c).wFull().gap(if (wide) gap else 12);
        if (wide) {
            _ = columns.row().h(0).grow(1);
        } else _ = columns.shrink(0);
        {
            const rail = ui.div(c).shrink(0).gap(4);
            if (wide) _ = rail.w(rail_width).hFull().scrollY() else _ = rail.wFull();
            defer rail.end();
            const search = t(l, "Search model services…", "搜索模型平台…");
            {
                const search_row = ui.div(c).row().wFull().itemsCenter().gap(4);
                defer search_row.end();
                searchField(c, "provider-search", search, &self.search, null);
                const choices = [_][]const u8{ t(l, "All providers", "全部服务商"), t(l, "Enabled", "已启用"), t(l, "Disabled", "已禁用") };
                if (ui.select(c, t(l, "Filter providers", "筛选服务商"), &choices, self.filter, .{ .key = "filter", .width = 144, .icon_only = .filter, .disabled = self.blocked() }).picked) |filter| self.filter = filter;
            }
            first = c.preferredFocusWithin(rail.id());
            var shown = false;
            for (self.providers) |p| {
                if (!matches(p.name, self.search.text()) or (self.filter == 1 and !p.enabled) or (self.filter == 2 and p.enabled)) continue;
                shown = true;
                c.keyInt(p.id);
                const selected = self.selected == p.id and self.form != .create;
                const row = ui.div(c).row().wFull().h(36).shrink(0).px(8).itemsCenter().gap(4).rounded(6);
                defer row.end();
                if (selected) _ = row.bg(c.theme.surface_pressed);
                {
                    const pick = ui.div(c).row().w(0).grow(1).hFull().itemsCenter().gap(8).rounded(6);
                    defer pick.end();
                    const hit = pick.interact(.{ .name = p.name, .cursor = .hand, .focusable = !self.blocked() });
                    c.node(pick.index).semantic = .{ .button = .{ .selected = selected, .disabled = self.blocked() } };
                    if (!selected and hit.hovered) _ = pick.bg(c.theme.surface_hover);
                    if (hit.focused) _ = pick.border(c.theme.focus, m.focus_width);
                    if (hit.clicked and !self.blocked() and !selected) {
                        if (self.commitInline()) self.pending_provider = p.id else self.select(p.id);
                    }
                    saved_list.avatar(c, p.name, 24, 12);
                    {
                        const name_box = ui.div(c).w(0).grow(1).clip();
                        defer name_box.end();
                        ui.text(c, p.name, .{ .truncate = true });
                    }
                    if (p.enabled) ui.div(c).size(5, 5).shrink(0).rounded(2.5).bg(if (p.enabledKeyCount() == 0) c.theme.accent else .hex(0x46985b)).end();
                }
                const actions = [_][]const u8{ t(l, "Edit provider", "编辑服务商"), t(l, "Delete provider", "删除服务商") };
                const label = c.alloc().print("{s}: {s}", .{ t(l, "Provider menu", "服务商菜单"), p.name }) catch @panic("provider menu label");
                const count: usize = if (p.can_delete) actions.len else 1;
                if (ui.select(c, label, actions[0..count], null, .{ .key = "provider-actions", .width = 144, .icon_only = .ellipsis, .disabled = self.blocked() }).picked) |choice| {
                    self.select(p.id);
                    if (choice == 0) self.openForm(.rename, p.name) else self.openForm(.delete, "");
                }
            }
            if (!shown) note(c, t(l, "No matching providers.", "没有匹配的服务商。"));
            if (iconAction(c, "new-provider", t(l, "New provider", "新建服务商"), .plus, self.blocked(), true)) self.openForm(.create, "");
        }
        const detail_area = ui.div(c).gap(8).shrink(0);
        if (wide) _ = detail_area.w(0).grow(1).hFull().scrollY() else _ = detail_area.wFull();
        if (self.busy) note(c, t(l, "Working…", "正在处理…"));
        if (!self.route_settings.is_open and !self.model_settings.is_open and self.status != .detected and self.status != .synced) if (message(self.status, l)) |text| note(c, text);
        var selected_provider: ?catalog.Provider = null;
        for (self.providers) |p| {
            if (p.id != self.selected) continue;
            selected_provider = p;
            c.keyInt(p.id);
            const detail = ui.div(c).wFull().shrink(0).gap(16);
            self.drawProvider(c, l, p, detail_width);
            detail.end();
            break;
        }
        if (selected_provider == null) {
            self.maskKey();
            if (self.selected != null) {
                self.selected = null;
                self.line_index = 0;
                c.changed = true;
            }
            note(c, t(l, "Select a provider to configure its key, endpoints and models.", "选择服务商以配置密钥、线路和模型。"));
        }
        detail_area.end();
        columns.end();
        self.drawForm(c, l, self.selected orelse 0);
        if (selected_provider) |p| {
            models.drawDialogs(c, l, p, self.frame(), &self.discovery, &self.model_settings);
            self.routeView().drawDialog(c, l, p, self.frame());
        }
        if (self.modalOpen() and self.key_ui.mask()) c.changed = true;
        return first;
    }

    fn drawProvider(self: *Page, c: *ui.Context, l: Locale, p: catalog.Provider, width: f32) void {
        {
            const bar = ui.div(c).row().wFull().h(28).itemsCenter().gap(6);
            defer bar.end();
            const name = ui.div(c).maxW(208).clip();
            ui.text(c, p.name, .{ .size = 16, .weight = .semibold, .truncate = true });
            name.end();
            if (ui.iconButton(c, "provider-settings", t(l, "Provider settings", "服务商设置"), .filter, .{ .size = 24, .disabled = self.blocked() }).clicked) self.openForm(.rename, p.name);
            ui.spacer(c);
            var enabled = p.enabled;
            const label = t(l, "Enabled", "启用");
            if (self.blocked()) {
                note(c, if (enabled) label else t(l, "Disabled", "已禁用"));
            } else if (ui.toggleStyled(c, label, &enabled, .{ .key = "provider-enabled", .show_label = false, .track_width = 32, .inactive_thumb = c.theme.muted }).clicked) {
                self.action = .{ .enable = .{ .id = p.id, .enabled = enabled } };
            }
        }
        self.key_ui.draw(c, l, p, self.frame(), .{
            .secret = &self.secret,
            .icons = self.icons,
            .checks = self.key_checks[0..self.key_check_len],
            .line_index = self.line_index,
            .form = &self.form,
            .form_open = &self.form_open,
        });
        self.drawRoutes(c, l, p);
        self.model_ui.draw(c, l, p, self.frame(), .{
            .width = width,
            .editor = &self.model_settings,
            .filter = &self.capability_filter,
            .line_index = self.line_index,
            .has_key_draft = self.secret.value().len != 0,
        });
    }

    fn routeView(self: *Page) routes.View {
        return .{
            .state = &self.route_ui,
            .settings = &self.route_settings,
            .endpoint = &self.inline_endpoint,
            .target = &self.inline_target,
            .failed = &self.inline_failed,
        };
    }

    fn openEndpoint(self: *Page, l: Locale, p: catalog.Provider, mode: routes.Dialog) void {
        self.routeView().open(l, p, mode, &self.status);
    }

    fn drawRoutes(self: *Page, c: *ui.Context, l: Locale, p: catalog.Provider) void {
        const box = widgets.section(c);
        defer box.end();
        const index = @min(self.line_index, p.lines.len -| 1);
        if (routes.drawAdd(c, l, p, self.frame())) {
            if (self.commitInline()) self.pending_endpoint_form = .{ .mode = .add, .locale = l } else self.openEndpoint(l, p, .add);
        }
        var active = index;
        if (routes.drawSelector(c, l, p, self.frame(), index)) |picked| {
            if (self.commitInline()) {
                self.pending_line = picked;
            } else {
                self.changeLine(picked);
                active = picked;
            }
        }
        const edit = self.routeView().drawInline(c, l, p, self.frame(), active, self.modalOpen(), self.form_open);
        switch (edit) {
            .none => {},
            .failed => return,
            .settings => {
                const mode: routes.Dialog = .{ .edit = active };
                const saving_inline = self.action != null and self.action.? == .edit_line and !self.form_open;
                if (saving_inline or self.commitInline()) {
                    self.pending_endpoint_form = .{ .mode = mode, .locale = l };
                } else {
                    self.openEndpoint(l, p, mode);
                }
            },
        }
        self.routeView().drawPreview(c, l, p, &self.options, self.line_index);
    }

    fn drawForm(self: *Page, c: *ui.Context, l: Locale, id: u32) void {
        const mode = self.form;
        const popup = forms.begin(c, l, mode, &self.form_open, self.status) orelse {
            if (mode == .keys) self.key_ui.clearDraft(&self.secret);
            self.form = .none;
            if (mode != .none) c.changed = true;
            return;
        };
        defer popup.end();
        switch (mode) {
            .none => {},
            .keys => {
                const provider = for (self.providers) |p| {
                    if (p.id == id) break p;
                } else null;
                self.key_ui.drawManager(c, l, provider, &self.secret, self.frame(), popup);
            },
            else => self.provider_form.draw(c, l, mode, id, self.frame(), popup),
        }
    }
};

test "queued provider switch waits for a saved inline endpoint" {
    var page = Page.init(std.testing.allocator);
    defer page.deinit();
    page.providers = &.{
        .{ .id = 1, .name = "First", .lines = &.{"https://first.test/v1"} },
        .{ .id = 2, .name = "Second" },
    };
    page.selected = 1;
    page.inline_target = .{ .id = 1, .index = 0 };
    try page.inline_endpoint.setText("  https://edited.test/v1  ");

    try std.testing.expect(page.commitInline());
    page.pending_provider = 2;
    const url = page.action.?.edit_line.url;
    try std.testing.expectEqualStrings("https://edited.test/v1", url);
    try std.testing.expect(url.ptr == page.inline_endpoint.text()[2..].ptr);
    page.status = .invalid_url;
    page.clearAction();
    try std.testing.expectEqual(@as(?u32, 1), page.selected);
    try std.testing.expect(page.inline_failed);
    try std.testing.expect(page.pending_provider == null);

    page.inline_failed = false; // The host can reset the authoritative flag directly.
    try std.testing.expect(page.commitInline());
    page.pending_provider = 2;
    page.status = .saved;
    page.clearAction();
    try std.testing.expectEqual(@as(?u32, 2), page.selected);
    try std.testing.expect(page.inline_target == null and !page.inline_failed);
}

test "successful test key wipes the draft after the host consumes it" {
    var page = Page.init(std.testing.allocator);
    defer page.deinit();
    const key = "synthetic-test-key";
    @memcpy(page.secret.bytes[0..key.len], key);
    page.secret.len = key.len;
    page.action = .{ .test_key = .{ .id = 1, .index = 0, .key = page.secret.value() } };
    try std.testing.expectEqualStrings(key, page.action.?.test_key.key);
    page.busy = true;
    page.clearAction();
    try std.testing.expect(page.action == null);
    try std.testing.expectEqual(@as(usize, 0), page.secret.value().len);
    const zeroes: [key.len]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &zeroes, page.secret.bytes[0..key.len]);
}
