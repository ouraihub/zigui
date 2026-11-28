//! Supported Autocode theme selections, theme-family merges and UI style tokens.
const std = @import("std");
const ui = @import("zigui_ui");
const json = @import("settings_json.zig");
const syntax = @import("syntax_palette.zig");
pub const SyntaxPalette = syntax.Palette;
const Allocator = std.mem.Allocator;
const Color = ui.Color;
const Value = std.json.Value;

/// The system or resolved theme appearance, supplied by the host rather than discovered here.
pub const Appearance = enum { light, dark };

/// A borrowed name from the theme catalog, or restoration of the startup selection.
pub const ThemeChoice = union(enum) { configured, named: []const u8 };

/// Display metadata. Names identify themes within one immutable configuration snapshot.
pub const ThemeInfo = struct {
    name: []const u8,
    appearance: Appearance,
    package_id: ?[]const u8 = null,
    overrides_package: bool = false,
};

/// Workbench appearance; syntax colors borrow the immutable configuration snapshot.
pub const UiSettings = struct {
    theme: ui.Theme,
    syntax: SyntaxPalette,
    buffer_font_size: f32,
    appearance: Appearance,
};

/// Known settings or theme fields have invalid values, or allocation failed.
pub const Error = Allocator.Error || error{ InvalidSettings, InvalidTheme, ThemeConflict };

/// Default theme names also used for the workbench's light/dark shortcuts.
pub const light_name = "autocode Light";
pub const dark_name = "autocode Dark";
const translucent_name = "autocode Dark Translucent";
const builtin_names = [_][]const u8{ dark_name, translucent_name, light_name };
const Mode = enum { system, light, dark };
const Selection = union(enum) {
    fixed: []const u8,
    dynamic: Dynamic,
};
const Dynamic = struct {
    mode: Mode = .system,
    light: []const u8 = light_name,
    dark: []const u8 = dark_name,
};

const tokens = .{
    .{ "background", "background" },
    .{ "surface", "surface.background" },
    .{ "surface_hover", "element.hover" },
    .{ "surface_pressed", "element.active" },
    .{ "border", "border" },
    .{ "text", "text" },
    .{ "muted", "text.muted" },
    .{ "accent", "text.accent" },
    .{ "focus", "border.focused" },
    .{ "title_background", "title_bar.background" },
    .{ "panel_background", "panel.background" },
    .{ "content_background", "editor.background" },
    .{ "tab_selected_background", "tab.active_background" },
};

const Patch = struct {
    colors: [tokens.len]?Color = @splat(null),
    syntax_colors: syntax.Colors = .empty,

    fn merge(self: *Patch, arena: Allocator, source: Value) Error!void {
        if (source != .object) return error.InvalidTheme;
        inline for (tokens, 0..) |pair, index| {
            if (json.field(source, pair[1])) |value| {
                if (value != .null) self.colors[index] = try parseColor(value);
            }
        }
        if (json.field(source, "syntax")) |palette| {
            if (palette == .null) return;
            if (palette != .object) return error.InvalidTheme;
            var entries = palette.object.iterator();
            while (entries.next()) |entry| {
                const value = entry.value_ptr.*;
                if (value == .null) continue;
                if (value != .object) return error.InvalidTheme;
                const ink = json.field(value, "color") orelse continue;
                if (ink == .null) continue;
                const color = try parseColor(ink);
                const slot = try self.syntax_colors.getOrPut(arena, entry.key_ptr.*);
                // Extension JSON is parsed in a scratch arena, not the Config arena.
                if (!slot.found_existing) slot.key_ptr.* = try arena.dupe(u8, entry.key_ptr.*);
                slot.value_ptr.* = color;
            }
        }
    }

    fn apply(self: Patch, base: ui.Theme) ui.Theme {
        var result = base;
        inline for (tokens, 0..) |pair, index| {
            if (self.colors[index]) |color| {
                @field(result, pair[0]) = color;
                if (comptime std.mem.eql(u8, pair[0], "accent")) {
                    result.accent_hover = color;
                    result.accent_pressed = color;
                }
            }
        }
        return result;
    }
};

const Definition = struct {
    appearance: Appearance,
    patch: Patch = .{},
    package_id: ?[]const u8 = null,
    overrides_package: bool = false,
};

/// Mutable during loading only. Persistent consumers use `UiSettings` snapshots.
pub const Merge = struct {
    ui_font_size: f32 = 16,
    buffer_font_size: f32 = 15,
    selection: Selection = .{ .dynamic = .{} },
    global_override: Patch = .{},
    named_overrides: std.StringHashMapUnmanaged(Patch) = .empty,
    definitions: std.StringHashMapUnmanaged(Definition) = .empty,

    /// Applies partial settings, including global and per-name style overrides.
    pub fn applySettings(self: *Merge, arena: Allocator, root: Value) Error!void {
        if (root != .object) return error.InvalidSettings;
        if (json.field(root, "ui_font_size")) |v| self.ui_font_size = try fontSize(v);
        if (json.field(root, "buffer_font_size")) |v| self.buffer_font_size = try fontSize(v);
        if (json.field(root, "theme")) |v| switch (v) {
            .string => self.selection = .{ .fixed = name(v) orelse return error.InvalidSettings },
            .object => {
                var dynamic: Dynamic = switch (self.selection) {
                    .fixed => .{},
                    .dynamic => |previous| previous,
                };
                if (json.field(v, "mode")) |mode| {
                    dynamic.mode = std.meta.stringToEnum(Mode, name(mode) orelse
                        return error.InvalidSettings) orelse return error.InvalidSettings;
                }
                if (json.field(v, "light")) |light| {
                    dynamic.light = name(light) orelse return error.InvalidSettings;
                }
                if (json.field(v, "dark")) |dark| {
                    dynamic.dark = name(dark) orelse return error.InvalidSettings;
                }
                self.selection = .{ .dynamic = dynamic };
            },
            else => return error.InvalidSettings,
        };
        if (json.field(root, "experimental.theme_overrides")) |v| {
            try self.global_override.merge(arena, v);
        }
        if (json.field(root, "theme_overrides")) |v| {
            if (v != .object) return error.InvalidSettings;
            var it = v.object.iterator();
            while (it.next()) |entry| {
                const item = try self.named_overrides.getOrPut(arena, entry.key_ptr.*);
                if (!item.found_existing) item.value_ptr.* = .{};
                try item.value_ptr.merge(arena, entry.value_ptr.*);
            }
        }
    }

    /// Merges an Autocode theme family by variant name and then by projected style token.
    pub fn applyFamily(self: *Merge, arena: Allocator, root: Value) Error!void {
        return self.mergeFamily(arena, root, null);
    }

    /// Adds a package family; duplicate names in enabled packages are rejected.
    pub fn applyPackage(self: *Merge, arena: Allocator, root: Value, id: []const u8) Error!void {
        return self.mergeFamily(arena, root, id);
    }

    fn mergeFamily(self: *Merge, arena: Allocator, root: Value, package_id: ?[]const u8) Error!void {
        const variants = json.field(root, "themes") orelse return error.InvalidTheme;
        if (variants != .array) return error.InvalidTheme;
        if (package_id != null and (variants.array.items.len == 0 or variants.array.items.len > 64))
            return error.InvalidTheme;
        for (variants.array.items) |variant| {
            const variant_name = name(json.field(variant, "name") orelse
                return error.InvalidTheme) orelse return error.InvalidTheme;
            if (package_id != null) {
                if (variant_name.len > 128) return error.InvalidTheme;
                for (variant_name) |ch| if (ch < 32 or ch == 127) return error.InvalidTheme;
                if (self.definitions.contains(variant_name)) return error.ThemeConflict;
            }
            const item = try self.definitions.getOrPut(arena, variant_name);
            if (!item.found_existing and package_id != null) {
                item.key_ptr.* = try arena.dupe(u8, variant_name);
            }
            // An explicit theme must still load after its contributing package is removed.
            if (package_id == null and item.found_existing and
                item.value_ptr.package_id != null and builtinAppearance(variant_name) == null and
                json.field(variant, "appearance") == null) return error.InvalidTheme;
            const appearance = if (json.field(variant, "appearance")) |value| blk: {
                const tag_name = name(value) orelse return error.InvalidTheme;
                break :blk std.meta.stringToEnum(Appearance, tag_name) orelse
                    return error.InvalidTheme;
            } else if (item.found_existing)
                item.value_ptr.appearance
            else
                builtinAppearance(variant_name) orelse return error.InvalidTheme;
            if (!item.found_existing) item.value_ptr.* = .{ .appearance = appearance };
            if (package_id == null and item.value_ptr.package_id != null) {
                item.value_ptr.overrides_package = true;
            }
            item.value_ptr.package_id = package_id;
            item.value_ptr.appearance = appearance;
            if (json.field(variant, "style")) |style| {
                try item.value_ptr.patch.merge(arena, style);
            } else if (package_id != null) return error.InvalidTheme;
        }
    }

    /// Resolves the startup selection, including fallback. The name borrows the config.
    pub fn configuredName(self: *const Merge, system: Appearance) []const u8 {
        const requested: Appearance = switch (self.selection) {
            .fixed => system,
            .dynamic => |dynamic| switch (dynamic.mode) {
                .system => system,
                .light => .light,
                .dark => .dark,
            },
        };
        const selected = switch (self.selection) {
            .fixed => |fixed| fixed,
            .dynamic => |dynamic| if (requested == .dark) dynamic.dark else dynamic.light,
        };
        return if (self.appearanceOf(selected) != null) selected else defaultName(requested);
    }

    /// Lists available themes once per snapshot, without duplicating overridden built-ins.
    pub fn catalog(self: *const Merge, arena: Allocator) Allocator.Error![]const ThemeInfo {
        var result: std.ArrayList(ThemeInfo) = .empty;
        for (builtin_names) |theme_name| {
            try result.append(arena, .{
                .name = theme_name,
                .appearance = self.appearanceOf(theme_name).?,
                .package_id = if (self.definitions.get(theme_name)) |def| def.package_id else null,
                .overrides_package = if (self.definitions.get(theme_name)) |def|
                    def.overrides_package
                else
                    false,
            });
        }
        var it = self.definitions.iterator();
        while (it.next()) |entry| {
            const theme_name = entry.key_ptr.*;
            if (builtinAppearance(theme_name) != null) continue;
            try result.append(arena, .{
                .name = theme_name,
                .appearance = entry.value_ptr.appearance,
                .package_id = entry.value_ptr.package_id,
                .overrides_package = entry.value_ptr.overrides_package,
            });
        }
        std.mem.sort(ThemeInfo, result.items, {}, lessThan);
        return result.items;
    }

    fn appearanceOf(self: *const Merge, theme_name: []const u8) ?Appearance {
        if (self.definitions.get(theme_name)) |def| return def.appearance;
        return builtinAppearance(theme_name);
    }

    /// Projects an exact name; unknown names are not silently treated as valid selections.
    pub fn projectNamed(self: *const Merge, theme_name: []const u8) ?UiSettings {
        const definition = self.definitions.get(theme_name);
        const appearance = self.appearanceOf(theme_name) orelse return null;
        const named = self.named_overrides.getPtr(theme_name);
        var theme = builtinTheme(theme_name, appearance);
        if (definition) |def| theme = def.patch.apply(theme);
        theme = self.global_override.apply(theme);
        if (named) |patch| theme = patch.apply(theme);
        theme.font_size = self.ui_font_size;
        theme.controls.button_pad_y = 3;
        theme.controls.button_pad_x = 9;
        theme.controls.icon_size = 19;
        return .{
            .theme = theme,
            .syntax = .{
                .dark = appearance == .dark,
                .layers = .{
                    if (named) |patch| patch.syntax_colors else .empty,
                    self.global_override.syntax_colors,
                    if (definition) |def| def.patch.syntax_colors else .empty,
                },
            },
            .appearance = appearance,
            .buffer_font_size = self.buffer_font_size,
        };
    }
};

fn lessThan(_: void, a: ThemeInfo, b: ThemeInfo) bool {
    if (a.appearance != b.appearance) return a.appearance == .dark;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn fontSize(value: Value) Error!f32 {
    const size: f32 = switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => @floatCast(value.float),
        .number_string => std.fmt.parseFloat(f32, value.number_string) catch
            return error.InvalidSettings,
        else => return error.InvalidSettings,
    };
    if (!std.math.isFinite(size) or size <= 0) return error.InvalidSettings;
    return size;
}

fn name(value: Value) ?[]const u8 {
    if (value != .string or std.mem.trim(u8, value.string, " \t\r\n").len == 0) return null;
    return value.string;
}

fn parseColor(value: Value) Error!Color {
    if (value != .string) return error.InvalidTheme;
    const text = value.string;
    if ((text.len != 7 and text.len != 9) or text[0] != '#') return error.InvalidTheme;
    for (text[1..]) |c| if (!std.ascii.isHex(c)) return error.InvalidTheme;
    const rgb = std.fmt.parseInt(u24, text[1..7], 16) catch return error.InvalidTheme;
    if (text.len == 7) return .hex(rgb);
    const alpha = std.fmt.parseInt(u8, text[7..9], 16) catch return error.InvalidTheme;
    return Color.hex(rgb).withAlpha(@as(f32, @floatFromInt(alpha)) / 255);
}

fn defaultName(appearance: Appearance) []const u8 {
    return if (appearance == .dark) dark_name else light_name;
}

fn builtinAppearance(theme_name: []const u8) ?Appearance {
    if (std.mem.eql(u8, theme_name, light_name)) return .light;
    if (std.mem.eql(u8, theme_name, dark_name) or std.mem.eql(u8, theme_name, translucent_name)) {
        return .dark;
    }
    return null;
}

// Workbench palettes project Autocode theme roles; their dark chrome follows the reference.
fn builtinTheme(theme_name: []const u8, appearance: Appearance) ui.Theme {
    if (std.mem.eql(u8, theme_name, translucent_name)) return .{
        .background = Color.hex(0x0d0d0d).withAlpha(@as(f32, 0xcc) / 255),
        .surface = Color.hex(0x1b1b1d).withAlpha(@as(f32, 0xeb) / 255),
        .surface_hover = Color.white.withAlpha(@as(f32, 0x1c) / 255),
        .surface_pressed = Color.white.withAlpha(@as(f32, 0x29) / 255),
        .border = Color.white.withAlpha(@as(f32, 0x1a) / 255),
        .text = .hex(0xe8e8ea),
        .muted = .hex(0xa9a9ae),
        .accent = .hex(0x8b7cf6),
        .accent_hover = .hex(0x8b7cf6),
        .accent_pressed = .hex(0x8b7cf6),
        .accent_text = ui.Theme.dark.accent_text,
        .focus = Color.hex(0x8b7cf6).withAlpha(@as(f32, 0xb2) / 255),
    };
    return if (appearance == .dark) .{
        .background = .hex(0x14141d),
        .surface = .hex(0x20212d),
        .surface_hover = .hex(0x272838),
        .surface_pressed = .hex(0x303143),
        .border = .hex(0x30313f),
        .title_background = .hex(0x14141d),
        .panel_background = .hex(0x191924),
        .content_background = .hex(0x1e1f2d),
        .tab_selected_background = .hex(0x272838),
        .text = .hex(0xd7ddf3),
        .muted = .hex(0x9da3b9),
        .accent = .hex(0xb3a2ff),
        .accent_hover = .hex(0xc6baff),
        .accent_pressed = .hex(0xa391ed),
        .accent_text = ui.Theme.dark.accent_text,
        .focus = .hex(0xb3a2ff),
    } else .{
        .background = .hex(0xdcdcdd),
        .surface = .hex(0xebebec),
        .surface_hover = .hex(0xdfdfe0),
        .surface_pressed = .hex(0xcacaca),
        .border = .hex(0xc9c9ca),
        .title_background = .hex(0xe2e4ec),
        .panel_background = .hex(0xebedf3),
        .content_background = .hex(0xf7f8fc),
        .tab_selected_background = .hex(0xf7f8fc),
        .text = .hex(0x242529),
        .muted = .hex(0x58585a),
        .accent = .hex(0x5c78e2),
        .accent_hover = .hex(0x5c78e2),
        .accent_pressed = .hex(0x5c78e2),
        .accent_text = ui.Theme.light.accent_text,
        .focus = .hex(0x7d82e8),
    };
}
