//! Settings window lifecycle, placement policy, and workbench settings synchronization.
const base = @import("zigui_base");
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings");
const file_icons = @import("../extensions/icon_provider.zig");
const partners = @import("../agents/coding_partners_host.zig");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");
const projection = @import("settings_projection.zig");
const changes = @import("settings_changes.zig");
const logs = @import("settings_log_viewer.zig");

const wakeSettings = changes.wakeSettings;

/// Creates or activates the settings window; only newly visible windows are positioned.
pub fn open(self: *Workbench, visible: bool, size: ?ui.Size) !void {
    const page = &self.shell.preferences;
    if (self.settings_window) |window| {
        if (!window.closed) {
            if (page.focus_content) window.activate();
            window.waker().wake();
            return;
        }
        close(self);
        page.open = true;
    }
    const window = try self.allocator.create(ui.platform.Window);
    errdefer self.allocator.destroy(window);
    page.detached = true;
    page.native_caption = !self.window.frameless;
    errdefer page.detached = false;
    try window.init(self.allocator, self.window.ctx.text, ui.View.init(self, drawSettingsWindow), .{
        .title = "Autocode — Settings",
        .size = size orelse .{ .w = 900, .h = 743 },
        .visible = visible,
        .frameless = !page.native_caption,
        .owner = self.window,
        .center_on_owner = visible, // Offscreen captures keep their requested dimensions.
        .gpu = if (visible) .auto else null,
        .theme = projection.settingsWindowTheme(self.window.ctx.theme, self.applied_theme_name orelse ""),
        .io = self.io,
        .log = self.log,
    });
    self.settings_window = window;
    window.frame_hooks = .{
        .ptr = self,
        .before = settingsBeforeFrame,
        .after = settingsAfterFrame,
        .before_destroy = settingsDestroyed,
    };
    window.frame();
    self.window.waker().wake();
}

/// Destroys and releases the settings window, if present.
pub fn close(self: *Workbench) void {
    const window = self.settings_window orelse return;
    window.deinit();
    self.allocator.destroy(window);
    self.settings_window = null;
}

fn settingsDestroyed(ptr: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(ptr));
    if (self.model_services) |host| host.stop();
    const page = &self.shell.preferences;
    partners.dismissRemoval(self);
    page.open = false;
    self.log_refresh_at = null;
    page.logs.requested = null;
    page.logs.refresh_requested = false;
    page.logs.open_requested = false;
    page.terminal_font_picker.open = false;
    page.appearance_font_picker.open = false;
    page.appearance_font_picker.deinit();
    page.cancelTerminalNumber();
    page.pending_section = null;
    page.detached = false;
    if (self.shell.security.prompt.kind == .blanket) self.shell.security.prompt.cancel();
    if (page.services) |*service| service.hide();
    if (page.services) |*service| service.busy = false;
    if (!self.window.closed) self.window.waker().wake();
}

fn drawSettingsWindow(self: *Workbench, c: *ui.Context) void {
    self.shell.preferences.drawWindow(
        c,
        self.shell.locale,
        self.shell.theme_picker.choice,
        self.shell.theme_picker.confirmedName(),
    );
    if (self.shell.security.prompt.kind == .blanket) self.shell.security.prompt.draw(c, self.shell.locale);
}

fn settingsBeforeFrame(ptr: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(ptr));
    loadTerminalFamilies(self);
    if (self.model_services) |host| host.beforeFrame(&self.shell.preferences);
}

fn settingsAfterFrame(ptr: *anyopaque) void {
    const self: *Workbench = @ptrCast(@alignCast(ptr));
    const window = self.settings_window.?;
    const waker = window.waker();
    if (self.model_services) |host| host.afterWindowFrame(&self.shell.preferences, window, self.shell.locale);
    partners.update(self, waker);
    logs.updateLogViewer(self, window);
    if (self.shell.preferences.requested != null or self.shell.security.prompt.result != null) self.window.waker().wake();
}

/// Applies pending settings changes after the main window frame.
pub fn afterFrame(self: *Workbench) void {
    const picker = &self.shell.theme_picker;
    const page = &self.shell.preferences;
    loadTerminalFamilies(self);
    var update_appearance = false;
    if (picker.requested) |choice| {
        picker.requested = null;
        if (!picker.persist) {
            picker.choice = choice;
        } else if (picker.open) {
            changes.saveTheme(self, choice.named);
        }
    }
    const icon_picker = &self.shell.icon_picker;
    if (icon_picker.requested) |choice| {
        icon_picker.requested = null;
        if (!icon_picker.persist) {
            icon_picker.choice = choice;
        } else if (icon_picker.open) {
            file_icons.save(self, choice.named);
        }
    }
    if (page.requested) |change| {
        page.requested = null;
        switch (change) {
            .zoom => |step| {
                projection.applyZoom(self, step);
                update_appearance = true;
            },
            .terminal => |edit| applyTerminalSettings(self, .{ .terminal = edit }),
            .edit_terminal_json => applyTerminalSettings(self, .edit_terminal_json),
            .reload_terminal_json => applyTerminalSettings(self, .reload_terminal_json),
            .general => |edit| if (edit == .trust_all_worktrees and edit.trust_all_worktrees)
                trust.requestBlanket(self)
            else
                changes.saveGeneral(self, edit),
            .settings_profile => |name| changes.applyProfile(self, name),
            .appearance => |edit| changes.saveAppearance(self, edit),
            .edit_appearance_json => applyAppearanceJson(self, false),
            .reload_appearance_json => applyAppearanceJson(self, true),
            .editor => |edit| changes.saveEditor(self, edit),
            .open_keymap => {
                page.open = false;
                close(self);
                self.shell.dispatchCommand(&self.window.ctx, .view_keymap);
                if (!self.terminal_fixture) self.window.activate();
                wakeSettings(self);
            },
            .base_keymap => |preset| applyKeymap(self, .{ .preset = preset }),
            .edit_keymap_settings => applyKeymap(self, .edit_settings),
            .reload_keymap_settings => applyKeymap(self, .reload),
        }
    }
    const keymap = &self.shell.keymap;
    if (keymap.requested) |request| {
        keymap.requested = null;
        applyKeymap(self, .{ .shortcut = request });
    } else if (keymap.file_requested or keymap.reload_requested) {
        const action: KeymapAction = if (keymap.file_requested) .edit_keys else .reload;
        keymap.file_requested = false;
        keymap.reload_requested = false;
        applyKeymap(self, action);
    }
    if (self.applied_theme_name) |name| {
        update_appearance = update_appearance or !std.mem.eql(u8, name, picker.effectiveName());
    }
    if (update_appearance) projection.settingsChanged(self);
    if (file_icons.sync(self)) self.window.waker().wake();
    if (update_appearance) wakeSettings(self);
    if (self.native_settings and page.open and (page.focus_content or self.settings_window == null)) {
        open(self, true, null) catch {
            self.log.warn("app.settings.window_failed", .{});
            self.native_settings = false;
            page.native = false;
            self.window.waker().wake();
        };
    }
    if (self.settings_window == null) {
        if (self.model_services) |host| host.afterWindowFrame(page, self.window, self.shell.locale);
        partners.update(self, self.window.waker());
        logs.updateLogViewer(self, self.window);
    }
}

fn applyAppearanceJson(self: *Workbench, reload: bool) void {
    defer wakeSettings(self);
    const page = &self.shell.preferences;
    const failed = if (applyTerminalSettingsChecked(self, if (reload) .reload_terminal_json else .edit_settings_json)) false else |_| true;
    switch (page.section) {
        .editor, .languages_tools, .search_files, .window_layout, .panels, .debugger, .agent_chat => page.editor_save_failed = failed,
        else => page.appearance_save_failed = failed,
    }
}

const KeymapAction = union(enum) {
    preset: @import("autocode_settings_contract").BaseKeymap,
    shortcut: @import("autocode_settings_contract").KeymapEdit,
    edit_settings,
    edit_keys,
    reload,
};

fn applyKeymap(self: *Workbench, action: KeymapAction) void {
    defer wakeSettings(self);
    const page = &self.shell.preferences;
    const editor = &self.shell.keymap;
    if (applyKeymapChecked(self, action)) {
        page.keymap_save_failed = false;
        if (editor.open) editor.status = if (action == .edit_keys) .idle else .saved;
    } else |_| {
        page.keymap_save_failed = true;
        if (editor.open) editor.status = .failed;
        self.log.warn("app.keymap.settings_failed", .{ .code = base.Code.storage });
    }
}

fn applyKeymapChecked(self: *Workbench, action: KeymapAction) !void {
    const dir = self.config_dir orelse return error.ConfigUnavailable;
    const profile = self.config.profiles.active;
    switch (action) {
        .preset => |preset| self.replaceConfig(try settings.Config.saveBaseKeymap(
            self.allocator,
            self.io,
            dir,
            preset,
            profile,
        )),
        .shortcut => |edit| self.replaceConfig(try settings.Config.saveKeymap(
            self.allocator,
            self.io,
            dir,
            edit,
            profile,
        )),
        .edit_settings => try editPreferenceFile(self, .settings, "{}\n"),
        .edit_keys => try editPreferenceFile(self, .keymap, "[]\n"),
        .reload => try applyTerminalSettingsChecked(self, .reload_terminal_json),
    }
}

fn loadTerminalFamilies(self: *Workbench) void {
    const page = &self.shell.preferences;
    if (!page.open or (page.section != .terminal and page.section != .appearance)) return;
    const source = self.terminal_font_source orelse return;
    self.terminal_font_source = null;
    page.terminal_families = source.text.fontFamilies(source.arena) catch {
        self.log.warn("app.terminal.font_catalog_failed", .{ .code = base.Code.unavailable });
        return;
    };
    wakeSettings(self);
}

const TerminalAction = union(enum) {
    terminal: settings.Terminal.Change,
    edit_terminal_json,
    reload_terminal_json,
    edit_settings_json,
};

fn applyTerminalSettings(self: *Workbench, action: TerminalAction) void {
    const page = &self.shell.preferences;
    page.terminal_save_failed = if (applyTerminalSettingsChecked(self, action))
        false
    else |_| failed: {
        self.log.warn("app.terminal.settings_failed", .{ .code = base.Code.storage });
        break :failed true;
    };
    wakeSettings(self);
}

fn applyTerminalSettingsChecked(self: *Workbench, action: TerminalAction) !void {
    const dir = self.config_dir orelse return error.ConfigUnavailable;
    switch (action) {
        .terminal => |edit| self.replaceConfig(try settings.Config.saveTerminal(
            self.allocator,
            self.io,
            dir,
            edit,
        )),
        .reload_terminal_json => {
            const next = if (self.config.profiles.active) |name|
                try settings.Config.loadProfile(self.allocator, self.io, dir, name)
            else
                try settings.Config.load(self.allocator, self.io, dir);
            self.replaceConfig(next);
            self.shell.preferences.general_save_failed = false;
        },
        .edit_terminal_json => try editPreferenceFile(self, .settings, "{\n  \"terminal\": {\n    \"env\": {}\n  }\n}\n"),
        .edit_settings_json => try editPreferenceFile(self, .settings, "{}\n"),
    }
}

fn editPreferenceFile(self: *Workbench, kind: @import("autocode_shell").SettingsDocument.Kind, initial: []const u8) !void {
    try @import("settings_document_host.zig").open(self, kind, initial);
    self.shell.preferences.open = false;
    close(self);
    if (!self.terminal_fixture) self.window.activate();
}
