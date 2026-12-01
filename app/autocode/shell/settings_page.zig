//! Workbench preferences. The host applies changes after the frame, without writing files.
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const settings = @import("autocode_settings_contract");
const nav = @import("settings_nav.zig");
const content_view = @import("settings_content.zig");
const terminal_view = @import("settings_terminal.zig");
const general_view = @import("settings_general.zig");
const keymap_view = @import("settings_keymap.zig");
const appearance_view = @import("settings_appearance.zig");
const editor_view = @import("settings_editor.zig");
const languages_tools_view = @import("settings_language_tools.zig");
const search_files_view = @import("settings_search_files.zig");
const version_control_view = @import("settings_version_control.zig");
const ThemeChoice = settings.ThemeChoice;
pub const ModelServices = @import("zigui_model_services_view").Page;
pub const CodingPartners = @import("coding_partners.zig").Page;
pub const Section = nav.Section;

/// Session-only spacing preference; it does not change editor text size.
pub const Density = enum { standard, compact };

/// One preference change for the host to apply after building the view.
pub const Change = union(enum) {
    density: Density,
    terminal: settings.Terminal.Change,
    edit_terminal_json: void,
    reload_terminal_json: void,
    general: settings.General.Change,
    settings_profile: ?[]const u8,
    appearance: settings.AppearanceSettings.Change,
    edit_appearance_json,
    reload_appearance_json,
    open_keymap,
    edit_keymap_settings,
    reload_keymap_settings,
    base_keymap: settings.BaseKeymap,
    editor: settings.editor.Change,
};

/// Retains page visibility and the workbench's current density; no config or I/O ownership.
pub const Page = struct {
    open: bool = false,
    section: Section = .appearance,
    topic_index: ?usize = null,
    pending_section: ?Section = null,
    pending_topic: ?usize = null,
    pending_focus_content: bool = false,
    services: ?ModelServices = null,
    partners: CodingPartners = .{},
    focus_content: bool = false,
    nav_query: ?ui.EditBuffer = null,
    navigation: nav.State = .{},
    all_categories: bool = false,
    detached: bool = false,
    /// The native host renders this page in its own window, never in the workbench frame.
    native: bool = false,
    native_caption: bool = false,
    density: Density = .standard,
    requested: ?Change = null,
    /// Installed icon theme metadata and the confirmed choice, borrowed from config.
    icon_themes: []const settings.ThemeInfo = &.{},
    icon_theme: ?[]const u8 = null,
    icon_save_failed: bool = false,
    base_keymap: settings.BaseKeymap = .autocode,
    keymap_save_failed: bool = false,
    general_settings: settings.General = .{},
    general_save_failed: bool = false,
    general_profiles: []const []const u8 = &.{},
    general_profile: ?[]const u8 = null,
    update_status: ?[]const u8 = null,
    appearance_settings: settings.AppearanceSettings = .{},
    appearance_theme: settings.AppearanceSettings.ThemeSelection = .{},
    appearance_icons: settings.AppearanceSettings.ThemeSelection = .{},
    appearance_themes: []const settings.ThemeInfo = &.{},
    appearance_save_failed: bool = false,
    appearance_font_target: ?appearance_view.FontTarget = null,
    appearance_font_picker: @import("terminal_font_picker.zig").Picker = .{ .terminal = false },
    /// Confirmed editor values; language names borrow the config snapshot.
    editor_settings: settings.editor.Settings = .{},
    /// Languages offered for overrides; null selects the global defaults.
    editor_languages: []const []const u8 = &.{},
    editor_language_servers: []const ?[]const u8 = &.{},
    editor_language: ?[]const u8 = null,
    editor_save_failed: bool = false,
    /// Confirmed user preferences and the size inherited when no override is set.
    terminal_settings: settings.Terminal = .{},
    terminal_buffer_font_size: f32 = 15,
    terminal_save_failed: bool = false,
    terminal_font: ui.text_system.Font = .{},
    terminal_families: []const []const u8 = &.{},
    terminal_font_picker: @import("terminal_font_picker.zig").Picker = .{},
    terminal_number: ?struct { key: []const u8, buffer: ui.EditBuffer } = null,

    pub fn deinit(self: *Page) void {
        if (self.services) |*services| services.deinit();
        self.partners.deinit();
        if (self.nav_query) |*query| query.deinit();
        self.terminal_font_picker.deinit();
        self.appearance_font_picker.deinit();
        self.cancelTerminalNumber();
    }

    pub fn cancelTerminalNumber(self: *Page) void {
        if (self.terminal_number) |*draft| draft.buffer.deinit();
        self.terminal_number = null;
    }

    pub fn show(self: *Page, section: Section) void {
        self.navigate(.{ .section = section }, true);
    }

    pub fn configureLanguage(self: *Page, name: []const u8) void {
        self.editor_language = name;
        self.navigate(.{ .section = .languages_tools, .topic_index = @backingInt(settings.editor.language_tools.Group.lsp) }, true);
    }

    /// A section switch must not discard a pending inline endpoint write. The host calls this
    /// after handling the write; on failure, the service page stays up with the editable draft.
    pub fn finishServiceCommit(self: *Page, success: bool) void {
        const section = self.pending_section orelse return;
        self.pending_section = null;
        if (success) {
            self.applySelection(.{ .section = section, .topic_index = self.pending_topic }, self.pending_focus_content);
        } else {
            self.focus_content = true;
            self.navigation.reveal = true;
        }
        self.pending_topic = null;
        self.pending_focus_content = false;
    }

    fn navigate(self: *Page, entry: nav.Entry, focus_content: bool) void {
        if (self.pending_section != null) return;
        if (self.section == .services and entry.section != .services and self.open) {
            if (self.services) |*services| {
                if ((services.action != null and services.action.? == .edit_line) or services.commitInline()) {
                    self.pending_section = entry.section;
                    self.pending_topic = entry.topic_index;
                    self.pending_focus_content = focus_content;
                    return;
                }
            }
        }
        self.applySelection(entry, focus_content);
    }

    fn applySelection(self: *Page, entry: nav.Entry, focus_content: bool) void {
        self.terminal_font_picker.open = false;
        self.appearance_font_picker.open = false;
        self.appearance_font_picker.deinit();
        self.cancelTerminalNumber();
        if (self.section == .services and entry.section != .services) {
            if (self.services) |*services| services.hide();
        }
        self.open = true;
        self.section = entry.section;
        self.topic_index = entry.topic_index;
        self.focus_content = focus_content;
        self.navigation.reveal = focus_content;
        if (entry.topic_index != null) self.navigation.expanded.insert(entry.section);
    }

    /// Renders the current session values and queues at most one change per input event.
    pub fn draw(
        self: *Page,
        c: *ui.Context,
        locale: i18n.Locale,
        _: ThemeChoice,
        theme_name: []const u8,
    ) void {
        if (self.detached or self.native) return;
        const m = c.theme.controls;
        const line = c.text.lineHeight(.{ .size = c.theme.font_size });
        const row_h = line + 2 * m.button_pad_y;
        const compact = self.section == .appearance and !self.all_categories and c.size.w < 700;
        const size: ui.Size = if (compact)
            .{ .w = 520, .h = 6 * row_h + 4 * line + 10 * m.gap }
        else
            .{ .w = @max(0, c.size.w - 24), .h = @max(0, c.size.h - 60) };
        const dialog = ui.dialog(c, "workbench-settings", &self.open, size) orelse {
            self.terminal_font_picker.open = false;
            self.appearance_font_picker.open = false;
            self.appearance_font_picker.deinit();
            if (self.services) |*services| services.hide();
            self.pending_section = null;
            self.all_categories = false;
            return;
        };
        defer dialog.end();
        dialog.setName(locale.text(.settings_title));
        {
            const bar = ui.div(c).row().wFull().gap(m.gap).itemsCenter().shrink(0);
            defer bar.end();
            content_view.heading(c, locale.text(.settings_title));
            ui.spacer(c);
            if (ui.button(c, locale.text(.settings_close), .{
                .key = "close",
                .variant = .ghost,
                .truncate = true,
            }).clicked) {
                self.terminal_font_picker.open = false;
                self.appearance_font_picker.open = false;
                self.appearance_font_picker.deinit();
                dialog.dismiss();
                return;
            }
        }
        const panel_h = @min(size.h, c.size.h);
        const tree_h = @max(0, panel_h - 3 * m.gap - row_h);
        const tree_w = @max(0, @min(size.w, c.size.w) - 2 * m.gap);
        self.drawContent(c, locale, theme_name, dialog.panel.id(), if (compact) null else .{ .w = tree_w, .h = tree_h });
    }

    pub fn drawWindow(self: *Page, c: *ui.Context, locale: i18n.Locale, _: ThemeChoice, theme_name: []const u8) void {
        const title_h: f32 = 26;
        var content_height = c.size.h;
        if (!self.native_caption) {
            ui.titleBarSized(c, "", title_h);
            ui.divider(c);
            content_height -= title_h + c.theme.controls.stroke;
        }
        self.drawContent(c, locale, theme_name, null, .{ .w = c.size.w, .h = @max(0, content_height) });
    }

    fn drawContent(self: *Page, c: *ui.Context, locale: i18n.Locale, theme_name: []const u8, fallback: ?ui.Id, tree_size: ?ui.Size) void {
        const m = c.theme.controls;
        c.key(if (tree_size != null) "settings-with-tree" else "settings-compact");
        const content = ui.div(c).wFull().h(0).grow(1);
        defer content.end();
        var sidebar: nav.Result = .{};
        const nav_width = if (tree_size) |size| @min(226, size.w * 0.44) else 0;
        if (tree_size) |size| {
            _ = content.row();
            if (self.nav_query == null) self.nav_query = .init(c.gpa);
            sidebar = self.navigation.draw(c, locale, .{ .section = self.section, .topic_index = self.topic_index }, &self.nav_query.?, nav_width, size.h);
            if (sidebar.selection) |selection| {
                self.all_categories = true;
                self.navigate(selection.entry, selection.focus_content);
            }
            ui.div(c).w(m.stroke).hFull().shrink(0).bg(c.theme.border).end();
        } else {
            _ = content.gap(m.gap);
            self.drawCompactNav(c, locale);
        }

        const entry: nav.Entry = .{ .section = self.section, .topic_index = self.topic_index };
        c.keyInt(entry.identity());
        const page = ui.div(c).gap(m.gap).grow(1).clip();
        defer page.end();
        if (tree_size != null) {
            _ = page.w(0).hFull().bg(c.theme.content_background orelse c.theme.background);
        } else _ = page.wFull().h(0);
        const pane_width = if (tree_size) |size| size.w - nav_width - m.stroke else @min(520, c.size.w);
        const controls_width = pane_width - (if (tree_size != null) 4 * m.gap else 2 * m.gap);
        const focus: ?ui.Id = switch (entry.content()) {
            .general, .general_settings, .general_security, .general_recovery, .general_profiles, .general_update => general_view.draw(self, c, locale, page, entry, pane_width),
            .appearance, .language, .theme, .buffer_font, .ui_font, .markdown_font, .text_rendering, .cursor, .highlighting, .guides => appearance_view.draw(self, c, locale, theme_name, page, entry, pane_width),
            .partners => self.partners.draw(c, locale),
            .services => if (self.services) |*services| services.draw(c, if (locale == .zh_cn) .zh_cn else .en, if (tree_size) |size| @max(0, size.w - nav_width - m.stroke) else @max(0, controls_width)) else drawUnavailable(c, locale, page, entry),
            .keymap, .keybindings, .base_keymap => keymap_view.draw(self, c, locale, page, entry, pane_width),
            .editor => editor_view.draw(self, c, locale, page, entry, pane_width),
            .languages_tools => languages_tools_view.draw(self, c, locale, page, entry, pane_width),
            .search_files => search_files_view.draw(self, c, locale, page, entry, pane_width),
            .version_control => version_control_view.draw(self, c, locale, page, entry, pane_width),
            .window_layout => @import("settings_window_layout.zig").draw(self, c, locale, page, entry, pane_width),
            .panels => @import("settings_panels.zig").draw(self, c, locale, page, entry, pane_width),
            .debugger => @import("settings_debugger.zig").draw(self, c, locale, page, entry, pane_width),
            .terminal, .terminal_environment, .terminal_font, .terminal_display, .terminal_behavior, .terminal_layout, .terminal_advanced, .terminal_toolbar, .terminal_scrollbar => terminal_view.drawTerminal(self, c, locale, page, entry, pane_width),
            .agent_chat => self.drawAgentSettings(c, locale, page, entry),
            .unavailable => drawUnavailable(c, locale, page, entry),
        };
        // A content action can request another page; that page's controls are built next pass.
        if (entry.section != self.section or entry.topic_index != self.topic_index) return;
        if (sidebar.toggle_focus or self.focus_content or (c.focus == 0 and !sidebar.focused) or !c.hasNode(c.focus)) {
            self.focus_content = false;
            c.setFocus(focus orelse (if (fallback) |id| c.preferredFocusWithin(id) else sidebar.focus) orelse 0);
        }
    }

    fn drawCompactNav(self: *Page, c: *ui.Context, locale: i18n.Locale) void {
        const m = c.theme.controls;
        const row_h = c.text.lineHeight(.{ .size = c.theme.font_size }) + 2 * m.button_pad_y;
        const row = ui.div(c).row().wFull().h(row_h).gap(m.inset).shrink(0).scrollX();
        defer row.end();
        if (ui.button(c, content_view.localized(locale, "All settings", "全部设置"), .{ .key = "all-settings", .variant = .ghost }).clicked) {
            self.all_categories = true;
            self.focus_content = true;
        }
        for ([_]Section{ .appearance, .partners, .services }) |section| {
            const entry: nav.Entry = .{ .section = section };
            if (ui.button(c, entry.label(locale), .{ .key = @tagName(section), .variant = .ghost, .selected = self.section == section }).clicked)
                self.show(section);
        }
    }

    fn drawAgentSettings(self: *Page, c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry) ui.Id {
        const model_services = self.services != null;
        const header = content_view.pageHeader(c, locale, page, entry);
        const message = if (model_services) content_view.localized(locale, "Choose the default engine and model source for new chats in Coding Partners. Manage providers, endpoints, and keys in Model Services.", "在编码搭档中选择新对话的默认引擎与模型来源。在模型服务中管理服务商、线路和密钥。") else content_view.localized(locale, "Choose the default engine for new chats in Coding Partners. Model services are unavailable in this session.", "在编码搭档中选择新对话的默认引擎。此会话无法使用模型服务。");
        ui.text(c, message, .{ .wrap = true, .color = c.theme.muted });
        const actions = ui.div(c).wFull().itemsStart().gap(c.theme.controls.gap).shrink(0);
        defer actions.end();
        if (ui.button(c, content_view.localized(locale, "Open Coding Partners", "打开编码搭档"), .{ .key = "open-partners", .truncate = true }).clicked)
            self.show(.partners);
        if (model_services and ui.button(c, content_view.localized(locale, "Open Model Services", "打开模型服务"), .{ .key = "open-services", .truncate = true }).clicked)
            self.show(.services);
        return c.preferredFocusWithin(actions.id()) orelse header;
    }
};

fn drawUnavailable(c: *ui.Context, locale: i18n.Locale, page: ui.Div, entry: nav.Entry) ui.Id {
    const header = content_view.pageHeader(c, locale, page, entry);
    const message = if (entry.section == .services)
        content_view.localized(locale, "Model services are unavailable in this session.", "此会话无法使用模型服务。")
    else
        content_view.localized(locale, "No editable settings are available here in this build.", "此版本没有可在此处编辑的设置。");
    ui.text(c, message, .{ .wrap = true, .color = c.theme.muted });
    return header;
}

test {
    _ = @import("settings_page_test.zig");
    _ = @import("keymap_editor.zig");
    _ = @import("settings_editor_test.zig");
    _ = settings.Shortcut;
}
