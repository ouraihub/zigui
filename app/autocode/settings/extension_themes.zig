//! Theme contributions from installed extensions, merged in inventory order.
const std = @import("std");
const extensions = @import("autocode_extensions");
const themes = @import("settings_theme.zig");
const json = @import("settings_json.zig");
const Allocator = std.mem.Allocator;

pub const Error = themes.Error || json.Error;

/// Adds every theme file of `packs` to `model`. The caller discards the model on failure.
pub fn apply(
    model: *themes.Merge,
    arena: Allocator,
    scratch: Allocator,
    packs: []const extensions.Package,
) Error!void {
    for (packs) |pack| {
        const id = try arena.dupe(u8, pack.manifest.id);
        for (pack.themes()) |file| {
            var parsed: std.heap.ArenaAllocator = .init(scratch);
            defer parsed.deinit();
            try model.applyPackage(arena, try json.parse(parsed.allocator(), scratch, file.bytes), id);
        }
    }
}

/// Contribution-only validation for the low-level registry API.
pub fn check(gpa: Allocator, packs: []const extensions.Package) extensions.registry.CheckError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var model: themes.Merge = .{};
    try apply(&model, arena.allocator(), gpa, packs);
    const icons = @import("extension_icons.zig");
    try icons.validateEntries(gpa, try icons.collect(arena.allocator(), packs));
    const languages = try @import("language_registry.zig").Registry.collect(arena.allocator(), gpa, packs);
    languages.deinit(gpa);
}
