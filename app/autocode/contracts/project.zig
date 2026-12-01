//! Project tree and search data shared by the backend and the shell.
const std = @import("std");

pub const Kind = enum { directory, file };

/// A line changed relative to the Git baseline.
pub const GitMark = struct {
    line: usize,
    kind: GitMark.Kind,

    pub const Kind = enum { added, modified, deleted };
};

pub const GitChange = struct {
    path: []const u8,
    staged: ?Status = null,
    worktree: ?Status = null,
    staged_stats: ?Stats = null,
    worktree_stats: ?Stats = null,
    openable: bool = false,
    staged_diff: ?Diff = null,
    worktree_diff: ?Diff = null,

    /// Bounded raw text from the same worker snapshot as the status row.
    pub const Diff = struct { before: []const u8, after: []const u8 };

    pub const Status = enum { added, modified, deleted, untracked, conflict };
    pub const Stats = struct { added: usize = 0, deleted: usize = 0 };
};

/// A ready snapshot owns its rows and paths; move the result and deinitialize it once.
pub const GitPanelResult = union(enum) {
    not_repository,
    unsupported,
    unavailable,
    ready: Snapshot,

    pub const Snapshot = struct {
        arena: std.heap.ArenaAllocator,
        changes: []const GitChange = &.{},
        limited: bool = false,
        index_digest: ?[20]u8 = null,
        head_oid: ?[20]u8 = null,
        head_digest: ?[20]u8 = null,
    };

    pub fn deinit(self: *GitPanelResult) void {
        if (self.* == .ready) self.ready.arena.deinit();
        self.* = undefined;
    }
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
