//! Builds a page-owned inventory from verified installations and available catalog entries.
const std = @import("std");
const extensions = @import("autocode_extensions");
const page_mod = @import("autocode_shell").extensions_page;
const registry = extensions.registry;
const Allocator = std.mem.Allocator;
const bundled = @import("extension_catalog.zig").bundled;

/// Copies installed metadata into the frame arena. Bundled rows have static storage.
pub fn build(
    arena: Allocator,
    items: []const registry.Installed,
    paths: *const [bundled.len]?[]const u8,
) Allocator.Error![]page_mod.Row {
    var rows: std.ArrayList(page_mod.Row) = .empty;
    try rows.ensureTotalCapacity(arena, items.len + bundled.len);
    for (items) |item| rows.appendAssumeCapacity(try rowFor(arena, item));
    for (bundled, paths) |item, path| {
        if (path == null) continue;
        for (items) |installed| {
            if (std.mem.eql(u8, installed.entry.id, item.row.id)) break;
        } else rows.appendAssumeCapacity(item.row);
    }
    std.mem.sort(page_mod.Row, rows.items, {}, byName);
    return rows.items;
}

fn rowFor(arena: Allocator, item: registry.Installed) Allocator.Error!page_mod.Row {
    const entry = item.entry;
    var row: page_mod.Row = .{
        .id = try arena.dupe(u8, entry.id),
        .name = try arena.dupe(u8, entry.name),
        .version = try arena.dupe(u8, entry.version),
        .enabled = entry.enabled,
        .dev = entry.dev,
        .failure = if (item.failure) |failure| try arena.dupe(u8, failure) else null,
        .themes = false,
    };
    if (item.pack) |pack| {
        row.themes = pack.theme_count != 0;
        row.icon_themes = pack.icon_theme_count != 0;
        row.languages = pack.languages.len != 0;
        row.language_servers = pack.manifest.language_servers.len != 0;
        row.embedded_tasks = pack.manifest.keil_tasks;
        if (pack.manifest.description) |description| row.description = try arena.dupe(u8, description);
        row.authors = try authorNames(arena, pack.manifest.authors);
    } else {
        for (entry.provides) |kind| {
            row.themes = row.themes or std.mem.eql(u8, kind, "themes");
            row.icon_themes = row.icon_themes or std.mem.eql(u8, kind, "icon_themes");
            row.languages = row.languages or std.mem.eql(u8, kind, "languages");
            row.language_servers = row.language_servers or std.mem.eql(u8, kind, "language_servers");
            row.embedded_tasks = row.embedded_tasks or std.mem.eql(u8, kind, "embedded_tasks");
        }
    }
    return row;
}

fn authorNames(arena: Allocator, authors: []const []const u8) Allocator.Error![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (authors) |author| {
        const name = std.mem.trim(u8, author[0 .. std.mem.indexOfScalar(u8, author, '<') orelse author.len], " \t");
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '@') != null) continue;
        if (names.items.len != 0) try names.appendSlice(arena, ", ");
        try names.appendSlice(arena, name);
    }
    return names.items;
}

fn byName(_: void, a: page_mod.Row, b: page_mod.Row) bool {
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}
