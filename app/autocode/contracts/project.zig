//! Project tree and search data shared by the backend and the shell.
const std = @import("std");

pub const git_remote = @import("git_remote.zig");

pub const Kind = enum { directory, file };

/// A line changed relative to the Git baseline.
pub const GitMark = struct {
    line: usize,
    kind: GitMark.Kind,
    staged: bool = false,

    pub const Kind = enum { added, modified, deleted };
};

pub const GitWorktree = struct {
    name: []const u8,
    path: []const u8,
    branch: ?[]const u8 = null,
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

pub const GitHunk = struct {
    pub const Kind = enum { stage, unstage, restore };
    pub const Range = struct { start: usize, end: usize };
    old_range: Range,
    new_range: Range,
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
        comparison: enum { head, default_branch, default_unavailable } = .head,
    };

    pub fn deinit(self: *GitPanelResult) void {
        if (self.* == .ready) self.ready.arena.deinit();
        self.* = undefined;
    }
};

/// Review token for a bounded, explicit list of changes in one index transaction.
pub const GitBatch = struct {
    paths: []const []const u8,
    index_digest: ?GitOid,
    head_oid: ?GitOid,
    head_digest: GitOid,
};

pub const GitOid = [20]u8;
pub const GitReadStatus = enum { ready, partial, not_repository, unsupported, unavailable };

/// Owned local SHA-1 refs and commit metadata. Move the snapshot and deinit once.
pub const GitHistory = struct {
    arena: std.heap.ArenaAllocator,
    status: GitReadStatus = .ready,
    head: ?GitOid = null,
    /// Within this snapshot, every descendant precedes its parents.
    commits: []const Commit = &.{},
    branches: []const Branch = &.{},
    /// Read from the same HEAD as this snapshot. The plan owns its strings and counts.
    remote_plan: ?git_remote.Plan = null,

    pub const Commit = struct {
        oid: GitOid,
        parents: []const GitOid,
        author: []const u8,
        /// Author time in seconds since the Unix epoch.
        timestamp: i64,
        summary: []const u8,
    };

    pub const Branch = struct {
        name: []const u8,
        ref: []const u8,
        oid: GitOid,
        current: bool,
    };

    pub fn deinit(self: *GitHistory) void {
        if (self.remote_plan) |*plan| plan.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Files one commit changed against its first parent. Move the result and deinit once.
pub const GitCommitFiles = struct {
    arena: std.heap.ArenaAllocator,
    commit: GitOid,
    status: GitReadStatus = .ready,
    /// Sorted by path. Excluded and private paths are omitted.
    files: []const File = &.{},
    /// The commit changed more files than this snapshot lists.
    limited: bool = false,

    pub const File = struct {
        path: []const u8,
        status: GitChange.Status,
        /// Bounded text of both sides; null for binary, large, or non-regular entries.
        diff: ?GitChange.Diff = null,
    };

    pub fn deinit(self: *GitCommitFiles) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Owned attribution for an exact captured buffer that matches the HEAD blob.
pub const GitBlame = struct {
    arena: std.heap.ArenaAllocator,
    status: GitReadStatus = .ready,
    path: []const u8 = "",
    digest: [32]u8 = @splat(0),
    head: ?GitOid = null,
    /// Zero-based buffer line -> commit index; null means unresolved.
    lines: []const ?usize = &.{},
    commits: []const GitHistory.Commit = &.{},

    pub fn deinit(self: *GitBlame) void {
        self.arena.deinit();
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
