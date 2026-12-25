//! Collects extension contributions in snapshot storage before applying user preferences.
const std = @import("std");
const contract = @import("autocode_settings_contract");
const extensions = @import("autocode_extensions");
const extension_themes = @import("../registry/extension_themes.zig");
const extension_icons = @import("../registry/extension_icons.zig");
const language_registry = @import("../registry/languages.zig");
const server_registry = @import("../registry/servers.zig");
const Allocator = std.mem.Allocator;
const ThemeInfo = contract.ThemeInfo;

/// A pending inventory change must pass strict validation; startup tolerates bad icons.
pub fn applyPackages(
    self: anytype,
    gpa: Allocator,
    packs: []const extensions.Package,
    comptime strict: bool,
) !void {
    const arena = self.arena.allocator();
    try extension_themes.apply(&self.theme_model, arena, gpa, packs);
    self.languages = try language_registry.Registry.collect(arena, gpa, packs);
    self.language_servers = try server_registry.Registry.collect(arena, gpa, packs, strict);
    for (packs) |pack| self.keil_tasks = self.keil_tasks or pack.manifest.keil_tasks;
    if (strict) {
        self.icon_themes = try extension_icons.collect(arena, packs);
        try extension_icons.validateEntries(gpa, self.icon_themes);
    } else {
        // Preserve startup behavior for existing inventory with invalid icon themes.
        self.icon_themes = extension_icons.collect(arena, packs) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => &.{},
        };
    }
    const catalog = try arena.alloc(ThemeInfo, self.icon_themes.len);
    for (self.icon_themes, catalog) |entry, *item| item.* = .{
        .name = entry.theme.name,
        .appearance = if (entry.theme.appearance == .dark) .dark else .light,
        .package_id = entry.theme.package_id,
    };
    self.icon_catalog = catalog;
}
