//! A02 config model. Builds an immutable snapshot from defaults and explicit Autocode JSONC.
const std = @import("std");
const contract = @import("autocode_settings_contract");
const json = @import("config/json.zig");
const themes = @import("preferences/theme.zig");
const layer_merge = @import("config/layers.zig");
const json_patch = @import("persistence/json_patch.zig");
const contributions = @import("config/extensions.zig");
const general_settings = @import("preferences/general.zig");
const editor_settings = @import("preferences/editor.zig");
/// Validates enabled theme contributions for `autocode_extensions` changes.
pub const extension_themes = @import("registry/extension_themes.zig");
const extensions = @import("autocode_extensions");
/// Icon theme contributions and their package resources.
pub const extension_icons = @import("registry/extension_icons.zig");
pub const icons = @import("autocode_icons");
pub const language_registry = @import("registry/languages.zig");
pub const server_registry = @import("registry/servers.zig");
pub const server_settings = @import("registry/server_settings.zig");
pub const catalog_json = json;
pub const HighlightSpan = contract.HighlightSpan;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = @import("config/files.zig");
const readOptional = files.readOptional;
const settings_file = files.settings_file;

/// Host-provided light or dark appearance.
pub const Appearance = contract.Appearance;
/// Runtime theme choice; a named choice borrows the config that owns the name.
pub const ThemeChoice = contract.ThemeChoice;
/// Borrowed display metadata for a named theme.
pub const ThemeInfo = contract.ThemeInfo;
/// Built-in defaults for appearance shortcuts.
pub const light_theme_name = contract.light_theme_name;
pub const dark_theme_name = contract.dark_theme_name;
/// Workbench and editor appearance. The syntax palette borrows the Config.
pub const UiSettings = themes.UiSettings;
pub const SyntaxPalette = contract.SyntaxPalette;
/// A surviving binding with borrowed strings and action input.
pub const Binding = contract.Binding;
pub const BaseKeymap = contract.BaseKeymap;
/// An action name and optional JSON input, borrowed from Config.
pub const Action = contract.Action;
pub const Terminal = contract.Terminal;
pub const IconThemeSetting = @import("preferences/icon_theme.zig").IconThemeSetting;
pub const General = contract.General;
pub const Profiles = general_settings.Profiles;
pub const AppearanceSettings = contract.AppearanceSettings;
pub const editor = contract.editor;
pub const Typeface = contract.Typeface;

/// One optional source per config kind. Sources need only live until `fromLayers` returns.
pub const Layer = layer_merge.Layer;

/// A syntax error, invalid supported field/shape, or allocation failure.
pub const ParseError = layer_merge.ParseError;
/// Parse errors plus inventory, language compilation, and I/O errors.
pub const LoadError = ParseError || Io.Dir.ReadFileAllocError || extensions.registry.ReadError || language_registry.Error;
pub const ChangeError = LoadError || extensions.registry.Error;
pub const SaveError = LoadError || Io.Dir.CreateFileAtomicError || Io.File.SyncError ||
    Io.File.Writer.Error || Io.File.Atomic.ReplaceError || error{ ThemeUnavailable, SettingsChanged };

/// Owns its immutable config data; do not copy or mutate internal fields.
/// Readers may share the snapshot only while its owner keeps it alive.
pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    theme_model: themes.Merge = .{},
    bindings: []const Binding = &.{},
    base_keymap: BaseKeymap = .autocode,
    catalog: []const ThemeInfo = &.{},
    /// Inventory verified by disk loaders. Rows may borrow it only while this config lives.
    loaded_extensions: []const extensions.registry.Installed = &.{},
    /// Icon themes contributed by enabled extensions, in inventory order.
    icon_themes: []const extension_icons.Entry = &.{},
    icon_catalog: []const ThemeInfo = &.{},
    /// `icon_theme` from settings: a name, or light/dark names; null uses the shipped default.
    icon_theme_setting: IconThemeSetting = .{},
    languages: language_registry.Registry = .{},
    language_servers: server_registry.Registry = .{},
    keil_tasks: bool = false,
    lsp_settings: server_settings.Settings = .{},
    terminal: Terminal = .{},
    general: General = .{},
    profiles: Profiles = .{},
    appearance: AppearanceSettings = .{},
    /// Editor page values; language override names borrow this snapshot.
    editor: contract.editor.Settings = .{},
    /// Languages offered by the editor page: registered ones plus override-only names.
    editor_languages: []const []const u8 = &.{},
    editor_language_servers: []const ?[]const u8 = &.{},
    /// Root font preferences used when the corresponding terminal override is null.
    buffer_font_family: ?[]const u8 = null,
    buffer_font_fallbacks: []const []const u8 = &.{},

    /// Loads `settings.json`, `theme.json` and `keymap.json` from a borrowed isolated directory.
    /// Also reads the published extension inventory. Never writes or discovers user paths.
    pub fn load(gpa: Allocator, io: Io, dir: ?Io.Dir) LoadError!Config {
        const config_dir = dir orelse return fromLayers(gpa, &.{});
        const settings = try readOptional(gpa, io, config_dir, settings_file);
        defer if (settings) |bytes| gpa.free(bytes);
        return loadWithSettings(gpa, io, config_dir, settings, null, null);
    }

    /// Loads a named profile for this window without writing user settings.
    pub fn loadProfile(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) LoadError!Config {
        const source = try readOptional(gpa, io, dir, settings_file);
        defer if (source) |bytes| gpa.free(bytes);
        return loadWithSettings(gpa, io, dir, source, null, name);
    }

    /// Builds the live snapshot against an unsaved preference document, without writing it.
    pub fn loadEditedFile(gpa: Allocator, io: Io, dir: Io.Dir, source: []const u8, is_keymap: bool, profile: ?[]const u8) LoadError!Config {
        if (!is_keymap) return loadWithSettings(gpa, io, dir, source, null, profile);
        const root = try readOptional(gpa, io, dir, settings_file);
        defer if (root) |bytes| gpa.free(bytes);
        return loadWithSettings(gpa, io, dir, root, source, profile);
    }

    /// Validates a replacement snapshot before publishing the selected theme to disk.
    /// Returns the new snapshot to the caller only after the write succeeds.
    pub fn saveTheme(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        name: []const u8,
        target: Appearance,
        system: Appearance,
    ) SaveError!Config {
        return saveSelection(gpa, io, dir, .{ .theme = .{ .name = name, .target = target, .system = system } }, null);
    }

    /// Saves a confirmed icon theme, or null to restore the built-in default.
    pub fn saveIconTheme(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        name: ?[]const u8,
        system: Appearance,
    ) SaveError!Config {
        return saveSelection(gpa, io, dir, .{ .icons = .{ .name = name, .system = system } }, null);
    }

    /// Saves one terminal preference and returns the validated, owned replacement snapshot.
    pub fn saveTerminal(gpa: Allocator, io: Io, dir: Io.Dir, change: Terminal.Change) SaveError!Config {
        return saveSelection(gpa, io, dir, .{ .terminal = change }, null);
    }

    pub fn saveGeneral(gpa: Allocator, io: Io, dir: Io.Dir, change: General.Change) SaveError!Config {
        return saveSelection(gpa, io, dir, .{ .general = change }, null);
    }

    pub const LogEdit = union(enum) { log_level: General.LogLevel, log_visible: bool };

    /// Persist user-scoped logging without rebuilding the active extension/config snapshot.
    pub fn saveLogPreferences(gpa: Allocator, io: Io, dir: Io.Dir, edit: LogEdit) SaveError!struct { level: General.LogLevel, visible: bool } {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const before = try readOptional(arena, io, dir, settings_file);
        const change: General.Change = switch (edit) {
            inline else => |value, tag| @unionInit(General.Change, @tagName(tag), value),
        };
        const patch = try json_patch.patchGeneral(arena, before orelse "{}\n", change);
        const root = try json.parse(arena, gpa, patch);
        var general: General = .{};
        try general_settings.apply(&general, arena, root);
        try writeSettings(arena, io, dir, before, patch);
        return .{ .level = general.log_level, .visible = general.log_visible };
    }

    pub fn saveBaseKeymap(gpa: Allocator, io: Io, dir: Io.Dir, preset: BaseKeymap, profile: ?[]const u8) SaveError!Config {
        return saveSelection(gpa, io, dir, .{ .base_keymap = preset }, profile);
    }

    pub fn saveEditor(gpa: Allocator, io: Io, dir: Io.Dir, change: contract.editor.Change, profile: ?[]const u8) SaveError!Config {
        return saveSelection(gpa, io, dir, .{ .editor = change }, profile);
    }

    pub fn saveKeymap(gpa: Allocator, io: Io, dir: Io.Dir, edit: contract.KeymapEdit, profile: ?[]const u8) SaveError!Config {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const before = try readOptional(arena, io, dir, "keymap.json");
        const patch = try json_patch.patchKeymap(arena, before orelse "[]\n", edit);
        if (patch.len >= files.max_config_bytes) return error.StreamTooLong;
        const settings = try readOptional(arena, io, dir, settings_file);
        var next = try loadWithSettings(gpa, io, dir, settings, patch, profile);
        errdefer next.deinit();
        try files.replace(arena, io, dir, "keymap.json", before, patch);
        return next;
    }
    pub fn saveAppearance(gpa: Allocator, io: Io, dir: Io.Dir, change: AppearanceSettings.Change) SaveError!Config {
        return saveSelection(gpa, io, dir, .{ .appearance = change }, null);
    }

    const SelectionEdit = union(enum) {
        theme: struct { name: []const u8, target: Appearance, system: Appearance },
        icons: struct { name: ?[]const u8, system: Appearance },
        terminal: Terminal.Change,
        general: General.Change,
        appearance: AppearanceSettings.Change,
        base_keymap: BaseKeymap,
        editor: contract.editor.Change,
    };

    fn saveSelection(gpa: Allocator, io: Io, dir: Io.Dir, selection: SelectionEdit, profile: ?[]const u8) SaveError!Config {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const before = try readOptional(arena, io, dir, settings_file);
        const source = before orelse "{}\n";
        const patch = switch (selection) {
            .theme => |theme| try json_patch.patch(arena, source, theme.name, theme.target, theme.system),
            .icons => |icon| try json_patch.patchIcon(arena, source, icon.name, icon.system),
            .terminal => |change| try json_patch.patchTerminal(arena, source, change),
            .general => |change| try json_patch.patchGeneral(arena, source, change),
            .appearance => |change| try json_patch.patchAppearance(arena, source, change),
            .base_keymap => |preset| try json_patch.patchBaseKeymap(arena, source, preset),
            .editor => |change| try json_patch.patchEditor(arena, source, change),
        };
        var next = try loadWithSettings(gpa, io, dir, patch, null, profile);
        errdefer next.deinit();
        switch (selection) {
            .theme => |theme| if (!std.mem.eql(u8, theme.name, next.configuredThemeName(theme.system)))
                return error.ThemeUnavailable,
            .icons => |icon| if (icon.name) |wanted| {
                const actual = next.iconTheme(icon.system) orelse return error.ThemeUnavailable;
                if (!std.mem.eql(u8, wanted, actual.theme.name)) return error.ThemeUnavailable;
            } else if (next.icon_theme_setting.pick(icon.system) != null) return error.ThemeUnavailable,
            .appearance => |edit| try next.validateAppearanceSelection(edit),
            .terminal, .general, .base_keymap, .editor => {},
        }
        try writeSettings(arena, io, dir, before, patch);
        return next;
    }

    fn writeSettings(arena: Allocator, io: Io, dir: Io.Dir, before: ?[]const u8, patch: []const u8) SaveError!void {
        if (before) |bytes| if (std.mem.eql(u8, bytes, patch)) return;
        try files.replace(arena, io, dir, settings_file, before, patch);
    }

    /// Prepares a complete replacement before publishing the inventory. On failure neither
    /// the published inventory nor the caller's active Config changes.
    pub fn changeExtensions(gpa: Allocator, io: Io, dir: Io.Dir, action: extensions.Action) ChangeError!Config {
        var next: Config = .{ .arena = .init(gpa) };
        errdefer next.deinit();
        const Prepare = struct {
            config: *Config,
            gpa: Allocator,
            io: Io,
            dir: Io.Dir,

            fn run(self: @This(), packs: []const extensions.Package) (LoadError || extension_icons.Error)!void {
                try contributions.applyPackages(self.config, self.gpa, packs, true);
                const settings = try readOptional(self.gpa, self.io, self.dir, settings_file);
                defer if (settings) |bytes| self.gpa.free(bytes);
                try self.config.mergeFiles(self.gpa, self.io, self.dir, settings);
            }
        };
        try extensions.registry.changePrepared(gpa, next.arena.allocator(), io, dir, action, Prepare{
            .config = &next,
            .gpa = gpa,
            .io = io,
            .dir = dir,
        }, Prepare.run);
        return next;
    }

    /// `settings` and `keymap`, when given, replace the file bytes, letting a save build its
    /// snapshot before the patch reaches disk.
    fn loadWithSettings(
        gpa: Allocator,
        io: Io,
        config_dir: Io.Dir,
        settings: ?[]const u8,
        keymap_source: ?[]const u8,
        profile: ?[]const u8,
    ) LoadError!Config {
        var self: Config = .{ .arena = .init(gpa) };
        errdefer self.deinit();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        // Icon entries and language metadata borrow package files from the config arena.
        self.loaded_extensions = try extensions.registry.snapshot(self.arena.allocator(), io, config_dir);
        var packs: std.ArrayList(extensions.Package) = .empty;
        for (self.loaded_extensions) |item| if (item.pack) |pack| try packs.append(scratch.allocator(), pack);
        try contributions.applyPackages(&self, gpa, packs.items, false);
        try self.mergeFilesProfile(gpa, io, config_dir, settings, keymap_source, profile);
        return self;
    }

    fn mergeFiles(
        self: *Config,
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        settings: ?[]const u8,
    ) (ParseError || Io.Dir.ReadFileAllocError)!void {
        return self.mergeFilesProfile(gpa, io, dir, settings, null, null);
    }

    fn mergeFilesProfile(
        self: *Config,
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        settings_source: ?[]const u8,
        keymap_source: ?[]const u8,
        profile: ?[]const u8,
    ) (ParseError || Io.Dir.ReadFileAllocError)!void {
        const theme = try readOptional(gpa, io, dir, "theme.json");
        defer if (theme) |bytes| gpa.free(bytes);
        const keymap_bytes = if (keymap_source) |bytes| bytes else try readOptional(gpa, io, dir, "keymap.json");
        defer if (keymap_source == null) if (keymap_bytes) |bytes| gpa.free(bytes);
        try layer_merge.merge(self, gpa, &.{.{
            .settings = settings_source,
            .theme = theme,
            .keymap = keymap_bytes,
        }}, profile);
    }

    /// Merges layers oldest to newest over the built-ins. Invalid input returns no snapshot.
    /// Unknown settings/style tokens are ignored; present, supported fields are validated.
    pub fn fromLayers(gpa: Allocator, layers: []const Layer) ParseError!Config {
        var self: Config = .{ .arena = .init(gpa) };
        errdefer self.deinit();
        try layer_merge.merge(&self, gpa, layers, null);
        return self;
    }

    /// Closes native queries and releases all snapshot metadata and package resources.
    pub fn deinit(self: *Config) void {
        self.languages.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Resolves the configured selection without I/O; `system` is the host's current appearance.
    pub fn projectUi(self: *const Config, system: Appearance) UiSettings {
        return self.projectNamedTheme(self.configuredThemeName(system)).?;
    }

    /// Effective startup theme name, including fallback. Borrows this snapshot.
    pub fn configuredThemeName(self: *const Config, system: Appearance) []const u8 {
        return self.theme_model.configuredName(system);
    }

    /// The installed icon theme for `system`, or null to use the shipped default.
    /// The entry borrows this snapshot.
    pub fn iconTheme(self: *const Config, system: Appearance) ?*const extension_icons.Entry {
        const name = self.icon_theme_setting.pick(system) orelse return null;
        return self.iconThemeNamed(name);
    }

    pub fn iconThemeNamed(self: *const Config, name: []const u8) ?*const extension_icons.Entry {
        for (self.icon_themes) |*entry| if (std.mem.eql(u8, entry.theme.name, name)) return entry;
        return null;
    }

    /// Borrows the sorted catalog until `deinit`.
    pub fn themeCatalog(self: *const Config) []const ThemeInfo {
        return self.catalog;
    }

    /// Projects an exact theme name without I/O; null means it is not in the catalog.
    pub fn projectNamedTheme(self: *const Config, name: []const u8) ?UiSettings {
        var result = self.theme_model.projectNamed(name) orelse return null;
        result.theme.font_size = self.appearance.ui.size;
        result.buffer_font_size = self.appearance.buffer.size;
        result.theme.font = self.appearance.ui.font;
        result.theme.font_weight = self.appearance.ui.weight;
        result.theme.reduce_motion = self.appearance.editor.reduce_motion;
        result.theme.text_rendering = @fromBackingInt(@intCast(@backingInt(self.appearance.rendering)));
        return result;
    }

    fn validateAppearanceSelection(self: *const Config, edit: AppearanceSettings.Change) SaveError!void {
        switch (edit) {
            .theme_name, .theme_light, .theme_dark => |name| {
                if (self.theme_model.projectNamed(name) == null) return error.ThemeUnavailable;
            },
            .icon_name, .icon_light, .icon_dark => |maybe| if (maybe) |name| {
                if (self.iconThemeNamed(name) == null) return error.ThemeUnavailable;
            },
            else => {},
        }
    }

    /// Projects an inert candidate for the exact language name. No executable lookup,
    /// authorization or launch takes place here; the returned fields borrow this snapshot.
    pub fn languageServer(self: *const Config, language_name: []const u8) ?server_registry.Resolved {
        if (!self.editor.flag(.enable_language_server, language_name)) return null;
        return self.language_servers.resolve(self.lsp_settings, language_name, self.editor.get(.language_servers, language_name).?.names);
    }

    pub fn matchLanguage(self: *const Config, path: []const u8) ?*const language_registry.Entry {
        return self.languages.associate(path, self.editor.get(.file_type_associations, null).?.associations) orelse self.languages.match(path);
    }

    /// Borrows effective bindings in last-definition order, until `deinit`.
    /// Identity is the exact trimmed context and whitespace-normalized keystroke sequence.
    /// Null or NoAction removes that identity; a targeted unbind removes only a matching action.
    pub fn keymap(self: *const Config) []const Binding {
        return self.bindings;
    }
};

test {
    _ = @import("settings_tests.zig");
    _ = @import("registry/theme_registry_test.zig");
    _ = @import("preferences/icon_theme_test.zig");
    _ = @import("persistence/json_patch_test.zig");
    _ = @import("registry/servers_test.zig");
    _ = @import("preferences/terminal_test.zig");
    _ = @import("preferences/general_test.zig");
    _ = @import("preferences/appearance_test.zig");
    _ = @import("preferences/editor_test.zig");
    _ = editor_settings;
}
