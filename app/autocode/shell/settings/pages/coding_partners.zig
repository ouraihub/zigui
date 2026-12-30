//! Renders executable and provider snapshots supplied by the host. All changes
//! are requests; the host publishes confirmed preferences and performs launch.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
pub const Backend = @import("autocode_agent_events").Backend;
const install = @import("autocode_agent_events").install_state;
const confirm_view = @import("zigui_package_install_view");
pub const Provider = struct { id: u32, name: []const u8, enabled: bool, available: bool };

pub const Action = union(enum) {
    set_default: Backend,
    set_source: struct { backend: Backend, provider_id: ?u32 },
    model_services,
    install_engine: Backend,
    prepare_removal: Backend,
    remove_engine: Backend,
    cancel_removal,
};

pub const Page = struct {
    /// Engine paths borrow the host's inventory until refresh.
    engines: [install.external_backends.len]install.Inventory = @splat(.{}),
    engine_management: bool = false,
    operation: ?struct { backend: Backend, kind: install.Operation } = null,
    notice: ?struct { backend: Backend, kind: install.Notice } = null,
    confirmation: ?struct { backend: Backend, plan: install.Confirmation } = null,
    confirmation_open: bool = false,
    /// Borrowed provider catalog. The page never reads credentials.
    providers: []const Provider = &.{},
    default_backend: Backend = .pi,
    /// Confirmed provider IDs for external engines only; null means Official.
    sources: [install.external_backends.len]?u32 = @splat(null),
    save_failed: bool = false,
    /// Host consumes and clears this after draw.
    action: ?Action = null,
    query: ?ui.EditBuffer = null,
    selected_backend: Backend = .pi,
    icons: ?*ui.SvgCache = null,

    pub fn deinit(self: *Page) void {
        if (self.query) |*query| query.deinit();
        self.query = null;
    }

    pub fn draw(self: *Page, c: *ui.Context, locale: Locale) ?ui.Id {
        const th = c.theme;
        const m = th.controls;
        if (self.query == null) self.query = .init(c.gpa);
        c.key("coding-partners-page");
        const page = ui.div(c).wFull().h(0).grow(1).p(2 * m.gap).gap(2 * m.gap).scrollY();
        defer page.end();
        {
            const rail = ui.div(c).row().wFull().gap(m.gap).shrink(0);
            defer rail.end();
            for (install.external_backends) |backend| self.engineCard(c, locale, backend);
        }
        const backend = self.selected_backend;
        if (backend == .embedded) return null;
        self.detail(c, locale, backend, self.engines[@backingInt(backend)]);
        const first = self.sourcePicker(c, locale, backend);
        self.drawConfirmation(c, locale);
        return first;
    }

    fn engineCard(self: *Page, c: *ui.Context, locale: Locale, backend: Backend) void {
        const th = c.theme;
        const m = th.controls;
        c.key(@tagName(backend));
        const card = ui.div(c).row().w(0).grow(1).h(68).px(1.5 * m.gap).gap(m.gap)
            .itemsCenter().rounded(th.radius).clip();
        defer card.end();
        const it = card.interact(.{ .name = name(backend), .cursor = .hand });
        if (it.clicked) self.selected_backend = backend;
        const selected = self.selected_backend == backend;
        c.node(card.index).semantic = .{ .button = .{ .disabled = false, .selected = selected } };
        _ = card.bg(if (selected) th.accent.withAlpha(0.14) else if (it.pressed) th.surface_pressed else if (it.hovered) th.surface_hover else th.surface);
        _ = card.border(if (it.focused or selected) th.focus else th.border, if (it.focused) m.focus_width else m.stroke);
        @import("../../chat/presentation/agent_icons.zig").draw(c, self.icons, backend);
        const labels = ui.div(c).column().grow(1).shrink(1).gap(m.inset).clip();
        defer labels.end();
        ui.text(c, name(backend), .{ .truncate = true });
        ui.text(c, installStatus(locale, self.engines[@backingInt(backend)]), .{ .color = th.muted, .truncate = true });
    }

    fn detail(self: *Page, c: *ui.Context, locale: Locale, backend: Backend, engine: install.Inventory) void {
        const th = c.theme;
        const m = th.controls;
        c.key("engine-detail");
        const box = ui.div(c).wFull().shrink(0).p(2 * m.gap).gap(m.gap)
            .rounded(th.radius).border(th.border, m.stroke);
        defer box.end();
        {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            @import("../../chat/presentation/agent_icons.zig").draw(c, self.icons, backend);
            ui.text(c, name(backend), .{ .truncate = true });
            ui.text(c, installStatus(locale, engine), .{ .color = th.muted });
            if (backend == self.default_backend)
                ui.text(c, tr(locale, "Default", "默认"), .{ .color = th.accent });
            ui.spacer(c);
            const busy = self.operation != null or self.confirmation_open;
            if (engine.path != null and backend != self.default_backend and
                ui.button(c, tr(locale, "Set as default", "设为默认"), .{ .key = "default", .disabled = busy }).clicked)
                self.action = .{ .set_default = backend };
            if (self.engine_management) {
                const installed = engine.path != null;
                const label = if (installed) tr(locale, "Uninstall", "卸载") else tr(locale, "Install", "安装");
                if (ui.button(c, label, .{ .key = "engine-action", .disabled = busy }).clicked)
                    self.action = if (installed) .{ .prepare_removal = backend } else .{ .install_engine = backend };
            }
        }
        if (engine.path) |exe| ui.text(c, exe, .{ .color = th.muted, .wrap = true });
        if (self.operation) |operation| if (operation.backend == backend) {
            ui.text(c, switch (operation.kind) {
                .install => tr(locale, "Installing…", "正在安装…"),
                .prepare => tr(locale, "Checking installation ownership…", "正在核对安装归属…"),
                .remove => tr(locale, "Uninstalling…", "正在卸载…"),
            }, .{ .color = th.muted, .wrap = true });
        };
        if (self.notice) |notice| if (notice.backend == backend)
            ui.text(c, noticeText(locale, notice.kind), .{ .color = th.muted, .wrap = true });
        if (self.save_failed)
            ui.text(c, tr(locale, "Could not save coding partner preferences.", "无法保存编码搭档设置。"), .{ .color = th.muted, .wrap = true });
    }

    fn drawConfirmation(self: *Page, c: *ui.Context, locale: Locale) void {
        const confirmation = self.confirmation;
        const title = tr(locale, "Uninstall coding partner?", "卸载编码搭档？");
        const warning = if (confirmation != null and confirmation.?.plan.system)
            tr(locale, "Removes a system package. Other applications may be affected. Conversations, model services, credentials and runtimes are kept.", "将卸载系统包，可能影响其他应用。保留会话、模型服务、密钥和运行时。")
        else
            tr(locale, "Removes only the Autocode-managed engine. Conversations, model services, credentials and runtimes are kept.", "仅卸载 Autocode 托管的引擎。保留会话、模型服务、密钥和运行时。");
        const details = if (confirmation) |item| c.alloc().dupe(u8, item.plan.details) catch @panic("engine removal details") else "";
        if (confirm_view.draw(c, "engine-removal", &self.confirmation_open, details, .{
            .title = title,
            .warning = warning,
            .cancel = tr(locale, "Cancel", "取消"),
            .confirm = tr(locale, "Confirm uninstall", "确认卸载"),
        })) |decision| {
            self.action = switch (decision) {
                .cancel => .cancel_removal,
                .confirm => .{ .remove_engine = confirmation.?.backend },
            };
        }
    }

    fn sourcePicker(self: *Page, c: *ui.Context, locale: Locale, backend: Backend) ?ui.Id {
        const source = self.sources[@backingInt(backend)];
        const th = c.theme;
        const m = th.controls;
        c.key("model-providers");
        const group = ui.div(c).wFull().shrink(0).gap(m.gap);
        defer group.end();
        const first = blk: {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            ui.text(c, tr(locale, "Model providers", "模型服务商"), .{});
            ui.spacer(c);
            const field = ui.div(c).w(220).shrink(1);
            defer field.end();
            const search = tr(locale, "Search model services…", "搜索模型服务…");
            _ = ui.textField(c, search, &self.query.?, .{ .key = "search", .placeholder = search });
            break :blk c.preferredFocusWithin(field.id());
        };
        {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            const caption = if (source == null)
                tr(locale, "Using the engine's official configuration.", "当前使用引擎的官方配置。")
            else
                tr(locale, "Changes apply to new chats.", "更改将在新对话中生效。");
            {
                const text = ui.div(c).grow(1).shrink(1);
                defer text.end();
                ui.text(c, caption, .{ .color = th.muted, .wrap = true });
            }
            if (source != null and ui.button(c, tr(locale, "Reset", "重置"), .{ .key = "reset" }).clicked)
                self.action = .{ .set_source = .{ .backend = backend, .provider_id = null } };
        }
        const official = switch (backend) {
            .pi => tr(locale, "Pi official", "Pi 官方"),
            .omp => tr(locale, "Oh My Pi official", "Oh My Pi 官方"),
            .dsh => tr(locale, "DeepSeek Harness official", "DeepSeek Harness 官方"),
            .embedded => unreachable,
        };
        const needle = std.mem.trim(u8, self.query.?.text(), " \t\r\n");
        var shown = false;
        if (matches(official, needle)) {
            shown = true;
            c.key("official");
            self.providerRow(c, locale, backend, official, tr(locale, "Use models and login from the engine's own configuration directory.", "使用引擎自己配置目录里的模型与登录。"), null, source == null, true);
        }
        var found = source == null;
        for (self.providers) |provider| {
            const selected = source == provider.id;
            found = found or selected;
            if (!matches(provider.name, needle)) continue;
            if (!provider.enabled and !selected) continue;
            shown = true;
            c.keyInt(provider.id);
            self.providerRow(c, locale, backend, provider.name, null, provider.id, selected, provider.available);
        }
        if (!found) ui.text(c, tr(locale, "The selected provider no longer exists.", "所选服务商已不存在。"), .{ .color = th.muted, .wrap = true });
        if (!shown) ui.text(c, tr(locale, "No matching providers", "没有匹配的服务商"), .{ .color = th.muted });
        if (ui.button(c, tr(locale, "Add providers in Settings → Model Services", "在 设置 → 模型服务 添加服务商"), .{ .key = "model-services", .truncate = true }).clicked)
            self.action = .model_services;
        return first;
    }

    fn providerRow(self: *Page, c: *ui.Context, locale: Locale, backend: Backend, title: []const u8, description: ?[]const u8, id: ?u32, selected: bool, available: bool) void {
        const th = c.theme;
        const m = th.controls;
        const row = ui.div(c).row().wFull().minH(52).px(1.5 * m.gap).py(m.gap).gap(m.gap).itemsCenter()
            .rounded(th.radius).border(if (selected) th.focus else th.border, m.stroke);
        defer row.end();
        {
            const label = ui.div(c).column().grow(1).shrink(1).gap(m.inset).clip();
            defer label.end();
            ui.text(c, title, .{ .truncate = true });
            if (description) |text| ui.text(c, text, .{ .color = th.muted, .wrap = true });
        }
        const label = if (!available)
            tr(locale, "Unavailable", "不可用")
        else if (selected)
            tr(locale, "Enabled", "已启用")
        else
            tr(locale, "Enable", "启用");
        if (ui.button(c, label, .{ .key = "enable", .selected = selected, .disabled = selected or !available }).clicked)
            self.action = .{ .set_source = .{ .backend = backend, .provider_id = id } };
    }
};

fn name(backend: Backend) []const u8 {
    return switch (backend) {
        .pi => "Pi",
        .omp => "Oh My Pi",
        .dsh => "DeepSeek Harness",
        .embedded => unreachable,
    };
}

fn installStatus(locale: Locale, engine: install.Inventory) []const u8 {
    if (engine.path == null) return tr(locale, "Not installed", "未安装");
    return if (engine.managed) tr(locale, "Managed", "托管") else tr(locale, "System", "系统");
}

fn noticeText(locale: Locale, notice: install.Notice) []const u8 {
    return switch (notice) {
        .installed => tr(locale, "Coding partner installed.", "编码搭档已安装。"),
        .removed => tr(locale, "Engine removed. Another installation may still be available.", "引擎已卸载；如有其他安装，仍可使用。"),
        .runtime_missing => tr(locale, "Install Node.js with npm (Pi or DSH), or Bun (Oh My Pi), and restart Autocode.", "请安装含 npm 的 Node.js（Pi、DSH）或 Bun（Oh My Pi），再重启 Autocode。"),
        .ownership_unknown => tr(locale, "Cannot verify the original package manager. Nothing was removed.", "无法确认原包管理器，未卸载任何内容。"),
        .changed => tr(locale, "Installation changed. Refresh and try again.", "安装状态已变化，请刷新后重试。"),
        .agent_running => tr(locale, "Stop running chats before changing the engine installation.", "请先停止正在运行的对话，再更改引擎安装。"),
        .timed_out => tr(locale, "Package manager timed out. Installation status was refreshed.", "包管理器超时，已刷新安装状态。"),
        .failed => tr(locale, "The package operation failed. Check the runtime and package manager.", "包操作失败，请检查运行时和包管理器。"),
    };
}

fn matches(label: []const u8, needle: []const u8) bool {
    return needle.len == 0 or std.ascii.findIgnoreCase(label, needle) != null;
}

fn tr(locale: Locale, english: []const u8, chinese: []const u8) []const u8 {
    return if (locale == .zh_cn) chinese else english;
}

test "engine actions require confirmation before queuing removal" {
    const t = std.testing;
    var page: Page = .{ .engine_management = true };
    defer page.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 700, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&page, struct {
        fn render(p: *Page, c: *ui.Context) void {
            _ = p.draw(c, .en);
        }
    }.render);
    tester.frame(view);
    try tester.click("Install");
    try t.expectEqual(Backend.pi, page.action.?.install_engine);
    page.action = null;
    page.engines[0] = .{ .path = "fixture/pi.exe" };
    tester.frame(view);
    try tester.click("Uninstall");
    try t.expectEqual(Backend.pi, page.action.?.prepare_removal);
    page.action = null;
    page.confirmation = .{ .backend = .pi, .plan = .{ .details = "fixture/package", .system = true } };
    page.confirmation_open = true;
    tester.frame(view);
    tester.key(.escape, .{});
    try t.expect(page.action.? == .cancel_removal);
    page.action = null;
    page.confirmation_open = true;
    tester.frame(view);
    try tester.click("Confirm uninstall");
    try t.expectEqual(Backend.pi, page.action.?.remove_engine);
}
