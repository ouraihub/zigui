//! Merges JSONC layers and profile overrides into a fresh snapshot using its arena.
const std = @import("std");
const contract = @import("autocode_settings_contract");
const json = @import("json.zig");
const themes = @import("../preferences/theme.zig");
const keys = @import("../preferences/keymap.zig");
const terminal_settings = @import("../preferences/terminal.zig");
const general_settings = @import("../preferences/general.zig");
const appearance_settings = @import("../preferences/appearance.zig");
const editor_settings = @import("../preferences/editor.zig");
const server_settings = @import("../registry/server_settings.zig");
const Allocator = std.mem.Allocator;
const BaseKeymap = contract.BaseKeymap;
const General = contract.General;
const Terminal = contract.Terminal;

/// One optional source per config kind. Sources need only live until `fromLayers` returns.
pub const Layer = struct {
    settings: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    keymap: ?[]const u8 = null,
};

/// A syntax error, invalid supported field/shape, or allocation failure.
pub const ParseError = json.Error || themes.Error || keys.Error || server_settings.Error ||
    terminal_settings.Error || editor_settings.Error;

/// Applies user layers over the snapshot’s existing built-ins and extension contributions.
pub fn merge(
    self: anytype,
    gpa: Allocator,
    layers: []const Layer,
    name: ?[]const u8,
) ParseError!void {
    const arena = self.arena.allocator();
    var bindings: keys.Merge = .{};
    var profile: ?general_settings.Profile = null;
    var editor_merge: editor_settings.Merge = .{};
    var settings_roots: std.ArrayList(std.json.Value) = .empty;
    var keymap_roots: std.ArrayList(std.json.Value) = .empty;
    for (layers) |layer| {
        if (layer.settings) |source| {
            const root = try json.parse(arena, gpa, source);
            if (root != .object) return error.InvalidSettings;
            try general_settings.profileList(arena, &self.profiles, root);
            if (name) |key| if (try general_settings.activeProfile(root, key)) |found| {
                profile = found;
            };
            // The scheme selects the built-ins the user layers then override.
            if (json.field(root, "base_keymap")) |value| {
                if (value != .string) return error.InvalidSettings;
                self.base_keymap = BaseKeymap.parse(value.string) orelse return error.InvalidSettings;
            }
            try settings_roots.append(arena, root);
        }
        if (layer.theme) |source| {
            try self.theme_model.applyFamily(arena, try json.parse(arena, gpa, source));
        }
        if (layer.keymap) |source| try keymap_roots.append(arena, try json.parse(arena, gpa, source));
    }
    try keys.applyPreset(arena, &bindings, self.base_keymap);
    bindings.source = .user;
    for (keymap_roots.items) |root| try bindings.apply(arena, root);
    if (name != null and profile == null) return error.InvalidSettings;
    for (settings_roots.items) |root| {
        if (profile != null and profile.?.factory) {
            try editor_merge.applyFormatterAuthorization(arena, root);
        } else try applyRoot(self, arena, root, &editor_merge, false);
    }
    if (profile) |active| {
        // Authorization, logging and launch preferences are user-scoped, never profile-scoped.
        var baseline: General = .{};
        var base_terminal: Terminal = .{};
        var base_lsp: server_settings.Settings = .{};
        for (settings_roots.items) |root| {
            try general_settings.apply(&baseline, arena, root);
            try terminal_settings.apply(&base_terminal, arena, root);
            try base_lsp.apply(arena, root);
        }
        try applyRoot(self, arena, active.settings, &editor_merge, true);
        self.general.trust_all_worktrees = baseline.trust_all_worktrees;
        self.general.private_files = baseline.private_files;
        self.general.redact_private_values = baseline.redact_private_values;
        self.general.log_level = baseline.log_level;
        self.general.log_visible = baseline.log_visible;
        self.lsp_settings = base_lsp;
        self.terminal.shell = base_terminal.shell;
        self.terminal.env = base_terminal.env;
        self.terminal.working_directory = base_terminal.working_directory;
        self.terminal.detect_venv = base_terminal.detect_venv;
        self.profiles.active = try arena.dupe(u8, name.?);
    }
    self.bindings = bindings.finish();
    self.editor = editor_merge.finish();
    const registered = try arena.alloc([]const u8, self.languages.entries.len);
    for (registered, self.languages.entries) |*item, entry| item.* = entry.definition.name;
    self.editor_languages = try editor_settings.languageNames(arena, registered, self.editor);
    const selected = try arena.alloc(?[]const u8, self.editor_languages.len);
    for (selected, self.editor_languages) |*item, language_name| {
        item.* = if (self.languageServer(language_name)) |server| server.definition.id else null;
    }
    self.editor_language_servers = selected;
    self.catalog = try self.theme_model.catalog(arena);
}

fn applyRoot(
    self: anytype,
    arena: Allocator,
    root: std.json.Value,
    editor_merge: *editor_settings.Merge,
    comptime is_profile: bool,
) ParseError!void {
    try general_settings.apply(&self.general, arena, root);
    try appearance_settings.apply(&self.appearance, arena, root);
    if (is_profile) try editor_merge.applyProfile(arena, root) else try editor_merge.apply(arena, root);
    try self.theme_model.applySettings(arena, root);
    try self.icon_theme_setting.apply(root);
    try self.lsp_settings.apply(arena, root);
    try terminal_settings.apply(&self.terminal, arena, root);
    self.buffer_font_family = self.appearance.buffer.font.family;
    self.buffer_font_fallbacks = self.appearance.buffer.font.fallbacks;
    if (json.field(root, "base_keymap")) |value| {
        if (value != .string) return error.InvalidSettings;
        self.base_keymap = BaseKeymap.parse(value.string) orelse return error.InvalidSettings;
    }
}
