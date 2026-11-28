//! The active preview languages and their compiled highlight queries, in inventory order.
const std = @import("std");
const extensions = @import("autocode_extensions");
const language = extensions.language;
const syntax = language.syntax;
const Allocator = std.mem.Allocator;

pub const Error = language.Error || syntax.Error;

pub const Entry = struct {
    definition: language.Definition,
    query: ?syntax.Query = null,
};

/// Borrows metadata from the config arena and owns the native queries.
pub const Registry = struct {
    entries: []const Entry = &.{},

    /// Package definitions must live as long as the returned registry.
    pub fn collect(arena: Allocator, gpa: Allocator, packs: []const extensions.Package) Error!Registry {
        var count: usize = 0;
        for (packs) |pack| count += pack.languages.len;
        if (count == 0) return .{};

        const entries = try arena.alloc(Entry, count);
        var used: usize = 0;
        errdefer (Registry{ .entries = entries[0..used] }).deinit(gpa);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(gpa);
        for (packs) |pack| for (pack.languages) |definition| {
            if ((try names.getOrPut(gpa, definition.name)).found_existing)
                return error.LanguageConflict;
            entries[used] = .{
                .definition = definition,
                .query = if (definition.highlights) |source| try syntax.Query.compile(gpa, definition.grammar, source) else null,
            };
            used += 1;
        };
        return .{ .entries = entries };
    }

    /// Closes queries before the owning config releases its arena.
    pub fn deinit(self: Registry, gpa: Allocator) void {
        for (self.entries) |entry| if (entry.query) |query| {
            query.deinit(gpa);
        };
    }

    /// Matches the longest ASCII-case-insensitive basename suffix at a dot boundary.
    /// Equal-length matches retain inventory order; a legacy entry can have no query.
    pub fn match(self: Registry, path: []const u8) ?*const Entry {
        const basename = std.Io.Dir.path.basename(path);
        var best: ?*const Entry = null;
        var longest: usize = 0;
        for (self.entries) |*entry| for (entry.definition.suffixes) |suffix| {
            if (suffix.len <= longest or suffix.len > basename.len) continue;
            const start = basename.len - suffix.len;
            if (start != 0 and basename[start - 1] != '.') continue;
            if (!std.ascii.eqlIgnoreCase(basename[start..], suffix)) continue;
            best = entry;
            longest = suffix.len;
        };
        return best;
    }
};
