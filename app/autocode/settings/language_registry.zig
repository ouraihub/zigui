//! The active preview languages and their compiled highlight queries, in inventory order.
const std = @import("std");
const extensions = @import("autocode_extensions");
const language = extensions.language;
const syntax = language.syntax;
const Association = @import("autocode_settings_contract").editor.Association;
const Allocator = std.mem.Allocator;

pub const Error = language.Error || syntax.Error;

pub const Entry = struct {
    definition: language.Definition,
    query: ?syntax.Query = null,
};

// File recognition for debugger profiles that do not yet ship a syntax query.
const debugger_languages: []const Entry = &.{
    .{ .definition = .{ .name = "Go", .grammar = .go, .suffixes = &.{"go"} } },
    .{ .definition = .{
        .name = "JavaScript",
        .grammar = .javascript,
        .suffixes = &.{ "js", "mjs", "cjs" },
    } },
    .{ .definition = .{ .name = "TypeScript", .grammar = .typescript, .suffixes = &.{ "ts", "cts", "mts" } } },
    .{ .definition = .{ .name = "TSX", .grammar = .tsx, .suffixes = &.{"tsx"} } },
};

/// Borrows metadata from the config arena and owns the native queries.
pub const Registry = struct {
    entries: []const Entry = &.{},

    /// Package definitions must live as long as the returned registry.
    pub fn collect(arena: Allocator, gpa: Allocator, packs: []const extensions.Package) Error!Registry {
        var count = debugger_languages.len;
        for (packs) |pack| count += pack.languages.len;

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
        for (debugger_languages) |entry| {
            if (names.contains(entry.definition.name)) continue;
            entries[used] = entry;
            used += 1;
        }
        return .{ .entries = entries[0..used] };
    }

    /// Closes queries before the owning config releases its arena.
    pub fn deinit(self: Registry, gpa: Allocator) void {
        for (self.entries) |entry| if (entry.query) |query| {
            query.deinit(gpa);
        };
    }

    /// User associations win over built-in suffixes. Longest suffix wins among
    /// associations; the order in settings.json breaks ties.
    pub fn associate(self: Registry, path: []const u8, associations: []const Association) ?*const Entry {
        const basename = std.Io.Dir.path.basename(path);
        var best: ?*const Entry = null;
        var longest: usize = 0;
        for (associations) |item| {
            const entry = for (self.entries) |*candidate| {
                if (std.mem.eql(u8, item.language, candidate.definition.name)) break candidate;
            } else continue;
            for (item.patterns) |pattern| {
                // ponytail: basename/suffix rules only; no path, brace or class globs.
                if (pattern.len == 0) continue;
                const suffix = if (std.mem.startsWith(u8, pattern, "*.")) pattern[2..] else if (pattern[0] == '.') pattern[1..] else pattern;
                if (suffix.len <= longest or !matchesSuffix(basename, suffix)) continue;
                best = entry;
                longest = suffix.len;
            }
        }
        return best;
    }

    /// Matches the longest ASCII-case-insensitive basename suffix at a dot boundary.
    /// Equal-length matches retain inventory order; a legacy entry can have no query.
    pub fn match(self: Registry, path: []const u8) ?*const Entry {
        const basename = std.Io.Dir.path.basename(path);
        var best: ?*const Entry = null;
        var longest: usize = 0;
        for (self.entries) |*entry| for (entry.definition.suffixes) |suffix| {
            if (suffix.len <= longest or !matchesSuffix(basename, suffix)) continue;
            best = entry;
            longest = suffix.len;
        };
        return best;
    }
};

fn matchesSuffix(basename: []const u8, suffix: []const u8) bool {
    if (suffix.len > basename.len) return false;
    const start = basename.len - suffix.len;
    return (start == 0 or basename[start - 1] == '.') and std.ascii.eqlIgnoreCase(basename[start..], suffix);
}
