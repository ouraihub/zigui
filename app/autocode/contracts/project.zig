//! Project tree and search data shared by the backend and the shell.
const std = @import("std");

pub const Kind = enum { directory, file };

/// A line changed relative to the Git baseline.
pub const GitMark = struct {
    line: usize,
    kind: GitMark.Kind,

    pub const Kind = enum { added, modified, deleted };
};

/// A stable tree row. `id` is the normalized relative path and aliases `relative_path`.
/// `parent` is an index in the same immutable snapshot, or null for the root row.
pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    relative_path: []const u8,
    kind: Kind,
    parent: ?u32,
    depth: u16,
    ignored: bool = false,
    /// The directory is indexed, but its contents have not been scanned yet.
    lazy: bool = false,
    /// This directory or file is reached through a validated directory alias.
    linked: bool = false,
};

/// Maximum query length in bytes.
pub const max_search_query = 256;

pub const SearchSeed = struct {
    bytes: [max_search_query]u8 = undefined,
    len: usize = 0,
    selected: bool = false,

    pub fn text(self: *const SearchSeed) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Owns the hit slice and all paths and excerpts; move it by value and deinit once.
pub const SearchResult = struct {
    pub const Hit = struct {
        path: []const u8,
        line: usize,
        /// Zero-based Unicode scalar column, not a byte offset.
        column: usize = 0,
        /// The matching line, clipped to a small UTF-8-safe excerpt.
        excerpt: []const u8,
        /// Optional bounded context window, including the matching line.
        context: []const u8 = "",
        context_before: usize = 0,
    };
    arena: std.heap.ArenaAllocator,
    hits: []const Hit = &.{},
    /// Some text may not have been searched or some matching lines were omitted.
    limited: bool = false,

    pub fn deinit(self: *SearchResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
