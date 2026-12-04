//! Data-only language definitions for the read-only preview.
const std = @import("std");
const toml = @import("zigui_toml");
const Allocator = std.mem.Allocator;

pub const syntax = @import("autocode_syntax");
pub const Grammar = syntax.Grammar;
pub const Definition = struct {
    name: []const u8,
    grammar: Grammar,
    suffixes: []const []const u8,
    highlights: ?[]const u8 = null,
    source_id: []const u8 = "",
};
pub const Error = Allocator.Error || error{ InvalidLanguage, UnsupportedGrammar, LanguageConflict };

/// All returned strings and lists are owned by the supplied arena.
pub fn parse(arena: Allocator, bytes: []const u8) Error!Definition {
    const root = toml.parse(arena, bytes) catch |err| switch (err) {
        error.InvalidToml => return error.InvalidLanguage,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const fields = root.object;
    const name = fields.get("name") orelse return error.InvalidLanguage;
    const grammar = fields.get("grammar") orelse return error.InvalidLanguage;
    const suffixes = fields.get("path_suffixes") orelse return error.InvalidLanguage;
    if (fields.count() != 3 or name != .string or grammar != .string or suffixes != .array or
        !@import("manifest.zig").displayText(name.string, 64)) return error.InvalidLanguage;
    const kind = std.meta.stringToEnum(Grammar, grammar.string) orelse return error.UnsupportedGrammar;
    if (suffixes.array.items.len == 0 or suffixes.array.items.len > 32) return error.InvalidLanguage;
    const result = try arena.alloc([]const u8, suffixes.array.items.len);
    for (suffixes.array.items, result, 0..) |value, *out, i| {
        if (value != .string or value.string.len == 0 or value.string.len > 64 or
            !std.ascii.isAlphanumeric(value.string[0])) return error.InvalidLanguage;
        for (value.string) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-' and ch != '+')
                return error.InvalidLanguage;
        }
        for (result[0..i]) |prior| {
            if (std.ascii.eqlIgnoreCase(prior, value.string)) return error.InvalidLanguage;
        }
        out.* = value.string;
    }
    return .{ .name = name.string, .grammar = kind, .suffixes = result };
}
