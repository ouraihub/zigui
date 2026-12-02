//! Data shared by the Git dock and the host for Fetch / Pull / Push. No I/O here.
const std = @import("std");

/// Values copied into the shell's frame or a host request; every slice is owned by `arena`.
pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    remotes: []const Remote = &.{},
    /// Null on a detached HEAD or an unborn branch.
    branch: ?[]const u8 = null,
    /// From `branch.<name>.remote` / `.merge`, when both are set and name a configured remote.
    upstream: ?Upstream = null,
    /// `branch.<name>.pushRemote`, then `remote.pushDefault`, when they name a configured remote.
    push_remote: ?[]const u8 = null,

    pub const Remote = struct { name: []const u8, url: []const u8 };
    /// `branch` is the remote's branch name without `refs/heads/`.
    pub const Upstream = struct { remote: []const u8, branch: []const u8 };

    pub fn deinit(self: *Plan) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: *const Plan, name: []const u8) ?Remote {
        for (self.remotes) |remote| if (std.mem.eql(u8, remote.name, name)) return remote;
        return null;
    }
};

/// One explicit, reviewed operation. Strings borrow from the Plan the user reviewed.
pub const Request = union(enum) {
    /// Null fetches every remote (`--all`).
    fetch: ?[]const u8,
    push: Push,
    pull: Pull,

    pub const Push = struct {
        remote: []const u8,
        local: []const u8,
        remote_branch: []const u8,
        set_upstream: bool,
        force_with_lease: bool,
    };

    /// `git pull [--rebase] -- <remote> refs/heads/<branch>`; without `rebase`, git's own
    /// `pull.rebase` configuration decides, as in Rust.
    pub const Pull = struct {
        remote: []const u8,
        /// The remote branch to integrate, without `refs/heads/`.
        branch: []const u8,
        rebase: bool,
    };
};

pub const Outcome = union(enum) {
    /// Fetch printed nothing; pull said "Already up to date."; push said "Everything up-to-date".
    up_to_date,
    fetched: ?[]const u8,
    pushed: struct { branch: []const u8, remote: []const u8 },
    pulled: Pulled,
    /// The user dismissed a credential prompt.
    canceled,
    /// Git exited non-zero; `message` is the last meaningful stderr line, bounded.
    failed: []const u8,
    /// No usable git executable on PATH.
    git_missing,
};

/// Rust remote_output.rs: what pull did, from git's stdout. `files` is the count on the last
/// "N files changed" line when git printed one.
pub const Pulled = struct {
    remote: []const u8,
    kind: enum { fast_forward, merged, rebased, other },
    files: ?u32 = null,
};
