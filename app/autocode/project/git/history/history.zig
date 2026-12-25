//! Bounded SHA-1 history and branch refs; never run Git or follow external object stores.
const std = @import("std");
const remote_config = @import("../remote_config.zig");
const worktrees = @import("../worktrees.zig");
const contract = @import("autocode_project_contract");
const git = @import("../repository.zig");
const objects = @import("objects.zig");
const merge_base = @import("merge_base.zig");
const blame_reader = @import("blame.zig");
const Model = @import("../../root.zig").Model;
const Directory = @import("../../links.zig").Directory;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Oid = objects.Oid;
const Error = objects.Error;
const Cancel = objects.Cancel;
const History = contract.GitHistory;
const max_refs = 512;
const max_commits = 512;
const local_prefix = "refs/heads/";
const remote_prefix = "refs/remotes/";

pub const readCommitFile = objects.readCommitFile;
pub const blame = blame_reader.blame;

pub fn openRepo(io: Io, root: Dir) (git.Error || error{NotRepository})!Dir {
    const info = root.statFile(io, ".git", .{ .follow_symlinks = false }) catch |err|
        return if (err == error.FileNotFound) error.NotRepository else error.ReadFailed;
    if (info.kind != .directory) return error.Unsupported;
    const dir = (Directory.open(io, root, ".git", false) catch return error.ReadFailed).dir;
    errdefer dir.close(io);
    try checkLayout(io, dir);
    return dir;
}

fn checkLayout(io: Io, dir: Dir) git.Error!void {
    for ([_][]const u8{ "commondir", "reftable" }) |name| {
        if (dir.statFile(io, name, .{ .follow_symlinks = false })) |_| return error.Unsupported else |err| {
            if (err != error.FileNotFound) return error.ReadFailed;
        }
    }
}

pub fn statusFor(err: (Error || error{NotRepository})) contract.GitReadStatus {
    return switch (err) {
        error.Canceled => unreachable,
        error.NotRepository => .not_repository,
        error.Unsupported, error.Invalid, error.TooLarge => .unsupported,
        error.ReadFailed, error.OutOfMemory => .unavailable,
    };
}

/// An explicit request scans local and remote-tracking branch refs and their ancestry.
pub fn scan(model: *Model, cancel: *const std.atomic.Value(bool)) error{Canceled}!History {
    try objects.check(cancel);
    var result: History = .{ .arena = .init(model.allocator) };
    errdefer result.deinit();
    var linked: ?worktrees.LinkedRepo = null;
    const dir = openRepo(model.io, model.root) catch |err| fallback: {
        if (err == error.Unsupported) {
            linked = worktrees.openLinked(model.io, model.root_path, model.root) catch null;
            if (linked) |repo| break :fallback repo.common;
        }
        result.status = statusFor(err);
        return result;
    };
    defer dir.close(model.io);
    if (linked != null) checkLayout(model.io, dir) catch |err| {
        result.status = statusFor(err);
        return result;
    };
    const linked_head = if (linked) |*repo| repo.head() else null;
    fill(model.allocator, model.io, dir, cancel, &result, linked_head) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        if (result.commits.len != 0 or result.branches.len != 0) {
            result.status = .partial;
        } else result.status = statusFor(err);
    };
    return result;
}

fn fill(a: Allocator, io: Io, dir: Dir, cancel: Cancel, result: *History, linked_head: ?[]const u8) Error!void {
    const arena = result.arena.allocator();
    var refs: RefScan = .{ .a = a, .arena = arena, .io = io, .cancel = cancel };
    defer refs.rows.deinit(a);
    const loose_complete = blk: {
        refs.collectLoose(dir) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            refs.partial = true;
            // An unvisited loose ref could shadow a packed tip.
            break :blk false;
        };
        break :blk true;
    };
    if (loose_complete) refs.collectPacked(dir) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        refs.partial = true;
    };
    const direct_head = if (linked_head == null) try git.readBounded(a, io, dir, "HEAD", 256) else null;
    defer if (direct_head) |bytes| a.free(bytes);
    const head_raw = direct_head orelse linked_head.?;
    const head_line = std.mem.trim(u8, head_raw, " \t\r\n");
    var current: []const u8 = "";
    if (std.mem.startsWith(u8, head_line, "ref: ")) {
        current = head_line[5..];
        if (!std.mem.startsWith(u8, current, local_prefix) or !git.validRef(current)) return error.Unsupported;
        if (refs.rows.get(current)) |tip| {
            result.head = tip.oid;
        } else if (refs.partial) {
            result.head = git.resolveHead(a, io, dir, head_raw, cancel) catch |err| blk: {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                break :blk null;
            };
        }
    } else {
        result.head = git.validHeadOid(head_line) orelse return error.Unsupported;
    }
    var branches: std.ArrayList(History.Branch) = .empty;
    for (refs.rows.keys(), refs.rows.values()) |ref, tip| {
        const oid = tip.oid orelse continue;
        const prefix = if (std.mem.startsWith(u8, ref, local_prefix)) local_prefix else remote_prefix;
        try branches.append(arena, .{ .ref = ref, .name = ref[prefix.len..], .oid = oid, .current = std.mem.eql(u8, current, ref) });
    }
    std.mem.sortUnstable(History.Branch, branches.items, {}, struct {
        fn less(_: void, l: History.Branch, r: History.Branch) bool {
            return std.mem.lessThan(u8, l.ref, r.ref);
        }
    }.less);
    result.branches = branches.items;
    if (refs.partial) result.status = .partial;
    var store: objects.Store = .{ .a = a, .io = io, .dir = dir, .cancel = cancel };
    defer store.deinit();
    // Read shared refs and objects for linked history, not repository write or remote plans.
    if (linked_head == null) if (remote_config.read(a, io, dir, head_raw)) |plan| {
        result.remote_plan = plan;
        if (result.remote_plan) |*owned| fillTracking(&store, owned, result.head, &refs) catch |err| {
            if (err == error.Canceled) return err;
        };
        // Share the pack cache, not the independent budgets for ancestry and display.
        store.reads_left = 1024;
        store.bytes_left = 32 * 1024 * 1024;
    } else |_| {};
    try collectCommits(&store, result);
    try objects.check(cancel);
}

fn fillTracking(
    store: *objects.Store,
    plan: *remote_config.Plan,
    head: ?Oid,
    refs: *const RefScan,
) Error!void {
    const upstream = plan.upstream orelse return;
    const local = head orelse return;
    if (plan.tracking_uncertain) return;
    var source_buf: [256]u8 = undefined;
    const source = std.fmt.bufPrint(&source_buf, "refs/heads/{s}", .{upstream.branch}) catch return;
    var ref_buf: [256]u8 = undefined;
    var target: ?[]const u8 = null;
    for (plan.fetch_refs) |entry| {
        if (!std.mem.eql(u8, entry.remote, upstream.remote)) continue;
        // Exclusions or multiple destinations make this local projection ambiguous.
        if (std.mem.startsWith(u8, entry.spec, "^")) return;
        var buf: [256]u8 = undefined;
        const mapped = @TypeOf(plan.*).mapFetchRef(entry.spec, source, false, &buf) orelse continue;
        if (!git.validRef(mapped)) return;
        if (target) |old| {
            if (!std.mem.eql(u8, old, mapped)) return;
        } else {
            @memcpy(ref_buf[0..mapped.len], mapped);
            target = ref_buf[0..mapped.len];
        }
    }
    const ref = target orelse return;
    const tip = if (!refs.partial and (std.mem.startsWith(u8, ref, local_prefix) or std.mem.startsWith(u8, ref, remote_prefix)) and !remoteHeadAlias(ref)) blk: {
        if (refs.rows.get(ref)) |record| break :blk record.oid orelse return;
        break :blk null;
    } else try git.resolveRef(store.a, store.io, store.dir, ref, store.cancel);
    if (tip) |oid| {
        const counts = try merge_base.divergence(store, plan.arena.allocator(), local, oid);
        plan.tracking = .{ .tracked = counts };
    } else plan.tracking = .gone;
}

const Tip = struct { oid: ?Oid, loose: bool };

const RefScan = struct {
    a: Allocator,
    arena: Allocator,
    io: Io,
    cancel: Cancel,
    rows: std.StringArrayHashMapUnmanaged(Tip) = .empty,
    visits: usize = 4096,
    partial: bool = false,

    fn open(self: *RefScan, dir: Dir, name: []const u8) Error!?Dir {
        const info = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err|
            return if (err == error.FileNotFound) null else error.ReadFailed;
        if (info.kind != .directory) return error.Unsupported;
        return (Directory.open(self.io, dir, name, true) catch return error.ReadFailed).dir;
    }

    fn add(self: *RefScan, ref: []const u8, tip: Tip) Error!void {
        if (self.rows.getPtr(ref)) |existing| {
            if (existing.loose and !tip.loose) return;
            existing.oid = null;
            self.partial = true;
            return;
        }
        if (self.rows.count() == max_refs) return error.TooLarge;
        try self.rows.put(self.a, try self.arena.dupe(u8, ref), tip);
    }

    fn collectLoose(self: *RefScan, gitdir: Dir) Error!void {
        const refs = (try self.open(gitdir, "refs")) orelse return;
        defer refs.close(self.io);
        for ([_][]const u8{ "heads", "remotes" }, [_][]const u8{ "refs/heads", "refs/remotes" }) |name, prefix| {
            const dir = (try self.open(refs, name)) orelse continue;
            defer dir.close(self.io);
            try self.walk(dir, prefix, 0);
        }
    }

    fn walk(self: *RefScan, dir: Dir, prefix: []const u8, depth: usize) Error!void {
        if (depth == 32) return error.TooLarge;
        var iterator = dir.iterate();
        while (true) {
            try objects.check(self.cancel);
            const entry = (iterator.next(self.io) catch return error.ReadFailed) orelse break;
            if (self.visits == 0) return error.TooLarge;
            self.visits -= 1;
            if (std.mem.endsWith(u8, entry.name, ".lock")) continue;
            var buffer: [256]u8 = undefined;
            const ref = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ prefix, entry.name }) catch {
                self.partial = true;
                continue;
            };
            if (!git.validRef(ref)) {
                self.partial = true;
                continue;
            }
            if (entry.kind == .directory) {
                const child = (try self.open(dir, entry.name)) orelse return error.ReadFailed;
                defer child.close(self.io);
                try self.walk(child, ref, depth + 1);
                continue;
            }
            const text = git.readOptional(self.a, self.io, dir, entry.name, 264) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                break :blk null;
            };
            defer if (text) |bytes| self.a.free(bytes);
            if (text) |bytes| {
                if (remoteHeadAlias(ref)) {
                    const line = std.mem.trim(u8, bytes, " \t\r\n");
                    const prefix_len = ref.len - "HEAD".len;
                    if (std.mem.startsWith(u8, line, "ref: ") and std.mem.startsWith(u8, line[5..], ref[0..prefix_len]) and
                        git.validRef(line[5..]) and !std.mem.eql(u8, line[5..], ref))
                    {
                        // A loose alias also shadows a packed ref of this name.
                        try self.add(ref, .{ .oid = null, .loose = true });
                        continue;
                    }
                }
            }
            const oid = if (text) |bytes| git.validHeadOid(std.mem.trim(u8, bytes, " \t\r\n")) else null;
            if (oid == null) self.partial = true;
            try self.add(ref, .{ .oid = oid, .loose = true });
        }
    }

    fn collectPacked(self: *RefScan, gitdir: Dir) Error!void {
        const packed_refs = try git.readOptional(self.a, self.io, gitdir, "packed-refs", 2 * 1024 * 1024) orelse return;
        defer self.a.free(packed_refs);
        var lines = std.mem.splitScalar(u8, packed_refs, '\n');
        while (lines.next()) |line| {
            try objects.check(self.cancel);
            const text = std.mem.trimEnd(u8, line, "\r");
            if (text.len == 0 or text[0] == '#' or text[0] == '^') continue;
            const space = std.mem.indexOfScalar(u8, text, ' ') orelse {
                self.partial = true;
                continue;
            };
            const ref = text[space + 1 ..];
            if (!std.mem.startsWith(u8, ref, local_prefix) and !std.mem.startsWith(u8, ref, remote_prefix)) continue;
            if (!git.validRef(ref)) {
                self.partial = true;
                continue;
            }
            const oid = git.validHeadOid(text[0..space]);
            if (oid == null) self.partial = true;
            self.add(ref, .{ .oid = oid, .loose = false }) catch |err| {
                if (err != error.TooLarge) return err;
                self.partial = true;
            };
        }
    }
};

fn remoteHeadAlias(ref: []const u8) bool {
    if (!std.mem.startsWith(u8, ref, remote_prefix)) return false;
    const tail = ref[remote_prefix.len..];
    const slash = std.mem.indexOfScalar(u8, tail, '/') orelse return false;
    return std.mem.eql(u8, tail[slash + 1 ..], "HEAD");
}

const Node = struct { oid: Oid, row: ?History.Commit = null, children: usize = 0 };
const NodeIndex = std.AutoHashMapUnmanaged(Oid, usize);

fn enqueue(a: Allocator, map: *NodeIndex, nodes: *std.ArrayList(Node), oid: Oid) Error!bool {
    if (map.contains(oid)) return true;
    if (nodes.items.len == max_commits) return false;
    try map.put(a, oid, nodes.items.len);
    try nodes.append(a, .{ .oid = oid });
    return true;
}

fn collectCommits(store: *objects.Store, result: *History) Error!void {
    const a = store.a;
    const arena = result.arena.allocator();
    var map: NodeIndex = .empty;
    defer map.deinit(a);
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(a);
    if (result.head) |oid| _ = try enqueue(a, &map, &nodes, oid);
    for (result.branches) |branch| {
        if (!try enqueue(a, &map, &nodes, branch.oid)) result.status = .partial;
    }
    var count: usize = 0;
    var i: usize = 0;
    while (i < nodes.items.len) : (i += 1) {
        try objects.check(store.cancel);
        const revision = store.commit(arena, nodes.items[i].oid) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            result.status = .partial;
            continue;
        };
        nodes.items[i].row = revision.row;
        count += 1;
        for (revision.row.parents) |parent| {
            if (!try enqueue(a, &map, &nodes, parent)) result.status = .partial;
        }
    }
    // Stable Kahn traversal: every included child is emitted before a parent, even
    // if a branch tip is another branch's ancestor or commit timestamps are skewed.
    for (nodes.items) |node| if (node.row) |commit| {
        for (commit.parents) |parent| if (map.get(parent)) |index| {
            nodes.items[index].children += 1;
        };
    };
    var queue: std.ArrayList(usize) = .empty;
    defer queue.deinit(a);
    for (nodes.items, 0..) |node, index| {
        if (node.row != null and node.children == 0) try queue.append(a, index);
    }
    const order = try arena.alloc(History.Commit, count);
    i = 0;
    while (i < queue.items.len) : (i += 1) {
        try objects.check(store.cancel);
        const row = nodes.items[queue.items[i]].row.?;
        order[i] = row;
        for (row.parents) |parent| if (map.get(parent)) |index| {
            const node = &nodes.items[index];
            node.children -= 1;
            if (node.children == 0 and node.row != null) try queue.append(a, index);
        };
    }
    if (i != count) result.status = .partial;
    result.commits = order[0..i];
}

/// Local remote default HEADs, then local main/master. Never guesses a remote tip.
pub fn resolveDefaultBranch(a: Allocator, io: Io, gitdir: Dir, cancel: Cancel) Error!?Oid {
    try objects.check(cancel);
    try checkLayout(io, gitdir);
    for ([_][]const u8{ "refs/remotes/upstream/", "refs/remotes/origin/" }) |prefix| {
        try objects.check(cancel);
        var buffer: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "{s}HEAD", .{prefix}) catch unreachable;
        const text = (try git.readRefText(a, io, gitdir, name)) orelse continue;
        defer a.free(text);
        const line = std.mem.trim(u8, text, " \t\r\n");
        if (!std.mem.startsWith(u8, line, "ref: ")) return error.Unsupported;
        const target = line[5..];
        if (!std.mem.startsWith(u8, target, prefix) or std.mem.eql(u8, target, name)) return error.Unsupported;
        if (try git.resolveRef(a, io, gitdir, target, cancel)) |oid| return oid;
    }
    for ([_][]const u8{ "refs/heads/main", "refs/heads/master" }) |name| {
        if (try git.resolveRef(a, io, gitdir, name, cancel)) |oid| return oid;
    }
    return null;
}

/// Resolve the unique best local common ancestor of captured HEAD and the default
/// branch. Null means no default ref or unrelated histories; incomplete, ambiguous,
/// unsupported or canceled ancestry is an error. Never fall back to the branch tip.
pub fn resolveDefaultMergeBase(a: Allocator, io: Io, gitdir: Dir, head: Oid, cancel: Cancel) Error!?Oid {
    const tip = try resolveDefaultBranch(a, io, gitdir, cancel);
    try objects.check(cancel);
    var store: objects.Store = .{ .a = a, .io = io, .dir = gitdir, .cancel = cancel };
    defer store.deinit();
    return merge_base.find(&store, head, tip orelse return null);
}

test {
    _ = @import("history_test.zig");
    _ = @import("commit_files.zig");
    _ = remote_config;
}
