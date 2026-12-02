//! Data shared by the Git dock and the host for Fetch / Pull / Push. No I/O here.
const std = @import("std");

/// Values copied into the shell's frame or a host request; every slice is owned by `arena`.
pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    remotes: []const Remote = &.{},
    /// Null when HEAD does not name a supported local branch.
    branch: ?[]const u8 = null,
    /// From `branch.<name>.remote` / `.merge`, when both are set and name a configured remote.
    upstream: ?Upstream = null,
    /// `branch.<name>.pushRemote`, then `remote.pushDefault`, when they name a configured remote.
    push_remote: ?[]const u8 = null,
    tracking: Tracking = .unknown,
    /// Only refspecs from the bounded local configuration; includes are not expanded.
    fetch_refs: []const FetchRef = &.{},
    /// Includes and multiple merge targets can change what Git considers the upstream.
    tracking_uncertain: bool = false,

    pub const Remote = struct { name: []const u8, url: []const u8 };
    pub const FetchRef = struct { remote: []const u8, spec: []const u8 };

    /// Compare the reviewed targets, not the changing ahead/behind snapshot.
    pub fn sameTargets(self: *const Plan, other: *const Plan) bool {
        const eql = std.mem.eql;
        if (!eql(u8, self.branch orelse "", other.branch orelse "") or
            !eql(u8, self.push_remote orelse "", other.push_remote orelse "") or
            (self.upstream == null) != (other.upstream == null) or self.remotes.len != other.remotes.len or
            self.fetch_refs.len != other.fetch_refs.len or self.tracking_uncertain != other.tracking_uncertain) return false;
        if (self.upstream) |u| {
            const v = other.upstream.?;
            if (!eql(u8, u.remote, v.remote) or !eql(u8, u.branch, v.branch)) return false;
        }
        for (self.remotes, other.remotes) |x, y| if (!eql(u8, x.name, y.name) or !eql(u8, x.url, y.url)) return false;
        for (self.fetch_refs, other.fetch_refs) |x, y| if (!eql(u8, x.remote, y.remote) or !eql(u8, x.spec, y.spec)) return false;
        return true;
    }
    /// `branch` is the remote's branch name without `refs/heads/`.
    pub const Upstream = struct { remote: []const u8, branch: []const u8 };

    /// Maps one ref through a positive fetch refspec, in either direction.
    pub fn mapFetchRef(spec: []const u8, ref: []const u8, reverse: bool, buf: []u8) ?[]const u8 {
        const raw = if (std.mem.startsWith(u8, spec, "+")) spec[1..] else spec;
        const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return null;
        const from = if (reverse) raw[colon + 1 ..] else raw[0..colon];
        const to = if (reverse) raw[0..colon] else raw[colon + 1 ..];
        if (!std.mem.startsWith(u8, from, "refs/") or !std.mem.startsWith(u8, to, "refs/")) return null;
        const star = std.mem.indexOfScalar(u8, from, '*') orelse
            return if (std.mem.eql(u8, from, ref) and std.mem.indexOfScalar(u8, to, '*') == null) to else null;
        const dest = std.mem.indexOfScalar(u8, to, '*') orelse return null;
        if (std.mem.indexOfScalar(u8, from[star + 1 ..], '*') != null or std.mem.indexOfScalar(u8, to[dest + 1 ..], '*') != null) return null;
        const suffix = from[star + 1 ..];
        if (ref.len < star + suffix.len or !std.mem.startsWith(u8, ref, from[0..star]) or !std.mem.endsWith(u8, ref, suffix)) return null;
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ to[0..dest], ref[star .. ref.len - suffix.len], to[dest + 1 ..] }) catch null;
    }

    pub fn deinit(self: *Plan) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: *const Plan, name: []const u8) ?Remote {
        for (self.remotes) |remote| if (std.mem.eql(u8, remote.name, name)) return remote;
        return null;
    }
};

pub const Tracking = union(enum) { unknown, unpublished, gone, tracked: Divergence };

pub const Divergence = struct {
    /// Exact commits reachable from HEAD but not from its local upstream tip.
    ahead: []const [20]u8 = &.{},
    behind: usize = 0,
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
    plan_changed,
};

/// Rust remote_output.rs: what pull did, from git's stdout. `files` is the count on the last
/// "N files changed" line when git printed one.
pub const Pulled = struct {
    remote: []const u8,
    kind: enum { fast_forward, merged, rebased, other },
    files: ?u32 = null,
};
