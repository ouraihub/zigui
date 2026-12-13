//! Coordinate extension requests, native directory selection and catalog activation.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const Shell = @import("autocode_shell").Shell;
const settings = @import("autocode_settings");
const settings_projection = @import("../settings/settings_projection.zig");
const ExtensionHost = @import("extension_host.zig").Host;
const file_icons = @import("icon_provider.zig");
const Workbench = @import("../../workbench.zig").Workbench;

/// Runs between frames, so the modal folder chooser never re-enters a frame build.
pub fn handle(self: *Workbench) void {
    const page = &self.shell.extensions;
    if (self.extensions == null) return;
    const request = page.requested orelse return;
    page.requested = null;
    const locale = self.shell.locale;
    var picked: ?[]u8 = null;
    defer if (picked) |path| self.allocator.free(path);
    if (request == .import) {
        const logging = @import("../logging/operation_log.zig");
        var span = logging.start(self.log, &self.io, "app.extensions.change_started");
        const guard = span.context().trace.associatePanic();
        defer guard.restore();
        picked = self.window.pickPath(self.allocator, locale.text(.ext_import_title), .folder) catch |err| {
            span.finish("app.extensions.change_finished", logging.failure(err, .unavailable), .{ .operation = std.meta.activeTag(request) });
            page.notice = locale.text(.ext_action_failed);
            self.window.waker().wake();
            return;
        };
        const outcome: base.log.Outcome = if (picked == null or self.window.closed) .{ .failure = .canceled } else changeExtensionImpl(self, request, picked);
        span.finish("app.extensions.change_finished", outcome, .{ .operation = std.meta.activeTag(request) });
        return;
    }
    changeExtension(self, request, picked);
}

/// Applies the same import path after the folder dialog or in a hidden-window check.
pub fn changeExtension(
    self: *Workbench,
    request: @import("autocode_shell").extensions_page.Request,
    picked: ?[]const u8,
) void {
    const logging = @import("../logging/operation_log.zig");
    var span = logging.start(self.log, &self.io, "app.extensions.change_started");
    const guard = span.context().trace.associatePanic();
    defer guard.restore();
    const outcome = changeExtensionImpl(self, request, picked);
    span.finish("app.extensions.change_finished", outcome, .{ .operation = std.meta.activeTag(request) });
}

fn changeExtensionImpl(self: *Workbench, request: @import("autocode_shell").extensions_page.Request, picked: ?[]const u8) base.log.Outcome {
    if (request == .import and picked == null) return .{ .failure = .canceled };
    const host = self.extensions orelse return .{ .failure = .unavailable };
    const page = &self.shell.extensions;
    const locale = self.shell.locale;
    defer self.window.waker().wake();
    if (request == .revoke_lsp) {
        self.language.revoke(&self.shell.workspace.lsp, self.allocator, self.io, request.revoke_lsp) catch |err| {
            page.notice = locale.text(.lsp_failed);
            return @import("../logging/operation_log.zig").failure(err, .unavailable);
        };
        page.notice = locale.text(.lsp_revoked);
        return .success;
    }
    const result = host.handle(page, locale, request, picked) orelse return .{ .failure = .unavailable };
    const next = result.config;
    const picker = &self.shell.theme_picker;
    const confirmed = picker.confirmedName();
    const icon_picker = &self.shell.icon_picker;
    const confirmed_icons = icon_picker.confirmedName();
    self.replaceConfig(next);
    // Discovering a previously unavailable configured theme is not confirmation.
    if (request == .import or request == .install) {
        if (!std.mem.eql(u8, confirmed, picker.confirmedName())) {
            picker.choice = .{ .named = confirmed };
            picker.rebindChoice();
            settings_projection.settingsChanged(self);
        }
        if (!std.mem.eql(u8, confirmed_icons, icon_picker.confirmedName())) {
            icon_picker.choice = .{ .named = confirmed_icons };
            icon_picker.rebindChoice();
            _ = file_icons.sync(self);
        }
    }
    if (page.notice == null) page.notice = locale.text(.ext_applied);
    if (result.theme) |theme| {
        const select = if (theme.has_colors) &self.shell.theme_picker else &self.shell.icon_picker;
        if (!theme.has_colors) self.shell.showProjectSidebar();
        if (!select.openPackage(theme.id())) page.notice = locale.text(.ext_themes_unavailable);
    }
    return .success;
}

test "operation log records extension success, failure and cancellation without package names" {
    const t = std.testing;
    const io = t.io;
    var target = t.tmpDir(.{});
    defer target.cleanup();
    var config = try settings.Config.load(t.allocator, io, target.dir);
    defer config.deinit();
    var host = ExtensionHost.init(t.allocator, io, target.dir);
    defer host.deinit();
    var sink = base.MemorySink.init(t.allocator, io);
    defer sink.deinit();
    var text = try ui.FakeText.init(t.allocator);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{ .allocator = t.allocator, .config = &config, .config_dir = target.dir, .window = &window, .io = io, .log = .init(sink.sink(), base.log.ioClock(&io), .info), .extensions = &host };
    try window.init(t.allocator, text.system(), ui.View.init(&app.shell, Shell.view), .{ .visible = false, .gpu = null });
    defer window.deinit();
    defer app.deinit();

    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPathFile(t.io, "examples/extensions/zig", &path);
    changeExtension(&app, .import, path[0..len]);
    try t.expect(app.config.matchLanguage("sample.zig") != null);
    changeExtension(&app, .{ .install = "unlisted-private-package" }, null);
    changeExtension(&app, .import, null);
    try @import("../logging/operation_log.zig").expectTerminals(&sink, "app.extensions.change_finished", &.{ "ok", "failed", "canceled" }, "unlisted-private-package");
}
