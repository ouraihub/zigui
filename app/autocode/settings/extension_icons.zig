//! Icon theme contributions from installed extensions, resolved against their packages.
const std = @import("std");
const extensions = @import("autocode_extensions");
const icons = @import("autocode_icons");
const svg = @import("zigui_svg");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{ InvalidIconTheme, ThemeConflict };

/// One selectable icon theme and the package whose files back its paths.
pub const Entry = struct { theme: icons.Theme, pack: extensions.Package };

/// Parses every icon theme of `packs`. Names must be unique across packages.
pub fn collect(arena: Allocator, packs: []const extensions.Package) Error![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (packs) |pack| {
        for (pack.iconThemes()) |file| {
            const root = std.json.parseFromSliceLeaky(std.json.Value, arena, file.bytes, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidIconTheme,
            };
            for (try icons.parseFamily(arena, root, pack.manifest.id)) |theme| {
                for (out.items) |other| {
                    if (std.mem.eql(u8, other.theme.name, theme.name)) return error.ThemeConflict;
                }
                try out.append(arena, .{ .theme = theme, .pack = pack });
            }
        }
    }
    return out.items;
}

/// Rejects icon themes whose resources are missing or do not render as icons.
pub fn validateEntries(gpa: Allocator, entries: []const Entry) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (entries) |*entry| {
        var drawable: usize = 0;
        const paths = try icons.resources(arena.allocator(), &entry.theme);
        for (paths) |path| {
            if (extensions.package.isBuiltinIcon(path)) {
                drawable += 1;
                continue;
            }
            const bytes = entry.pack.resource(path) orelse return error.InvalidIconTheme;
            // An icon outside the supported subset (e.g. an embedded PNG) falls back to the
            // theme's generic icon or the built-in glyph when drawn; the package still loads.
            if (svg.check(gpa, bytes)) |_| {
                drawable += 1;
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        // A theme none of whose icons render is not a usable icon theme.
        if (paths.len != 0 and drawable == 0) return error.InvalidIconTheme;
    }
}
