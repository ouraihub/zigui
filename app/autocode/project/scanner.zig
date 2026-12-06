//! Bounded snapshot construction and Git ignore classification.
const std = @import("std");
const project = @import("root.zig");
const patterns = @import("autocode_project_patterns");
const links = @import("links.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Directory = links.Directory;
const Ancestor = project.Ancestor;
const Entry = project.Entry;
const Kind = project.Kind;
const Error = project.Error;
const ScanOptions = project.ScanOptions;
const Snapshot = project.Snapshot;
const Model = project.Model;

pub const run = Scanner.scan;

const Scanner = struct {
    fn scan(self: *Model, options: ScanOptions) Error!Snapshot {
        var builder: Builder = .{
            .allocator = self.allocator,
            .max_entries = options.max_entries,
            .visits_left = options.max_visited_entries,
            .path_bytes_left = options.max_path_bytes,
            .ignored_left = @min(if (options.complete) @as(usize, 4096) else 2048, options.max_entries / 4),
            .ignore_bytes_left = 2 * 1024 * 1024,
        };
        errdefer builder.deinit();
        const path = try self.allocator.dupe(u8, "");
        _ = try builder.addOwned(path, .directory, 0);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        if (isCanceled(options)) return error.Canceled;
        if (options.between_batches) |batch| batch.run(batch.context, self);
        const enclosing = try containingRepo(self, &builder, arena.allocator(), options);
        builder.entries.items[0].ignored = enclosing.ignored;
        builder.entries.items[0].lazy = options.max_depth == 0;
        const root_ancestor: Ancestor = .{ .inode = self.resolver.root_inode };
        try scanDir(self, &builder, .{
            .dir = self.root,
            .in_repo = enclosing.in_repo,
            .ignored = enclosing.ignored,
            .gitignore = enclosing.gitignore,
            .repo_exclude = enclosing.repo_exclude,
            .git_prefix = enclosing.prefix,
            .ancestors = &root_ancestor,
        }, options);
        // Sort by path components, so every directory's subtree stays contiguous.
        std.mem.sortUnstable(Entry, builder.entries.items, {}, lessEntry);
        var ancestors: [257]u32 = undefined;
        for (builder.entries.items, 0..) |*entry, i| {
            const depth = entry.depth;
            entry.parent = if (depth == 0) null else ancestors[depth - 1];
            ancestors[depth] = @intCast(i);
        }
        return .{
            .allocator = self.allocator,
            .entries = try builder.entries.toOwnedSlice(self.allocator),
            .limited = builder.limited,
        };
    }
    const Frame = struct {
        dir: Dir,
        relative: []const u8 = "",
        physical: []const u8 = "",
        depth: u16 = 0,
        in_repo: bool,
        ignored: bool = false,
        gitignore: ?*const patterns.Ignore = null,
        repo_exclude: ?*const patterns.Ignore = null,
        git_prefix: []const u8 = "",
        ancestors: *const Ancestor,
        linked: bool = false,
    };
    fn scanDir(self: *Model, builder: *Builder, frame: Frame, options: ScanOptions) Error!void {
        if (isCanceled(options)) return error.Canceled;
        if (frame.depth >= @min(options.max_depth, links.max_depth)) return;
        const repo_kind = repoKind(self, frame.dir);
        const in_repo = frame.in_repo or repo_kind != null;
        const ignore_bytes = try readIgnore(self, builder, frame.dir, ".gitignore");
        defer self.allocator.free(ignore_bytes);
        const exclude_bytes = if (repo_kind == .directory) try readRepoExclude(self, builder, frame.dir) else "";
        defer self.allocator.free(exclude_bytes);
        const base_len = frame.git_prefix.len + frame.relative.len + @as(usize, @intFromBool(frame.git_prefix.len != 0 and frame.relative.len != 0));
        const exclude: patterns.Ignore = .{ .base_len = base_len, .bytes = exclude_bytes, .parent = frame.repo_exclude };
        const repo_exclude = if (exclude.bytes.len != 0) &exclude else frame.repo_exclude;
        const ignore: patterns.Ignore = .{ .base_len = base_len, .bytes = ignore_bytes, .parent = frame.gitignore };
        const gitignore = if (ignore.bytes.len != 0) &ignore else frame.gitignore;
        const policy = self.scanPolicy();
        var iterator = frame.dir.iterate();
        while (true) {
            if (isCanceled(options)) return error.Canceled;
            const entry = (iterator.next(self.io) catch return error.ScanFailed) orelse break;
            if (builder.visits_left == 0) return error.EntryLimitExceeded;
            builder.visits_left -= 1;
            if (options.between_batches) |batch| builder.visit(self, batch);
            if (!links.validComponent(entry.name) or Model.isHardExcluded(self.ignore_names, entry.name)) continue;
            if (entry.kind != .directory and entry.kind != .file and entry.kind != .sym_link and entry.kind != .unknown) continue;
            const kind = if (entry.kind == .unknown)
                (frame.dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch continue).kind
            else
                entry.kind;
            const path = try links.append(self.allocator, frame.relative, entry.name);
            var owns_path = true;
            defer if (owns_path) self.allocator.free(path);
            if (kind == .sym_link and self.policy == null) continue;
            if (patterns.any(policy.exclusions, path)) continue;
            const is_dir = kind == .directory or kind == .sym_link;
            const git_ignored = frame.ignored or gitIsIgnored(self.allocator, frame.git_prefix, path, entry.name, is_dir, gitignore, repo_exclude) catch return error.OutOfMemory;
            const included = if (is_dir) patterns.includesDirectory(policy.inclusions, path) else patterns.any(policy.inclusions, path);
            const ignored = git_ignored and !included;
            if (ignored and builder.ignored_left == 0 and !requestedExpansion(self, path)) {
                builder.limited = true;
                continue;
            }
            if (kind == .file) {
                if (frame.linked) {
                    const physical = try links.append(self.allocator, frame.physical, entry.name);
                    defer self.allocator.free(physical);
                    if (self.excluded(physical)) continue;
                }
                owns_path = false;
                const index = try builder.addOwned(path, .file, frame.depth + 1);
                builder.entries.items[index].ignored = ignored;
                builder.entries.items[index].linked = frame.linked;
                if (ignored) builder.ignored_left -|= 1;
                continue;
            }
            if (!is_dir) continue;
            const branch: links.Resolver.Resolved = if (kind == .sym_link)
                self.resolver.link(frame.dir, frame.physical, entry.name, true) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                }
            else branch: {
                const child = Directory.open(self.io, frame.dir, entry.name, true) catch continue;
                errdefer child.dir.close(self.io);
                break :branch .{
                    .directory = child,
                    .physical = if (!frame.linked) path else try links.append(self.allocator, frame.physical, entry.name),
                };
            };
            defer branch.directory.dir.close(self.io);
            defer if (branch.physical.ptr != path.ptr) self.allocator.free(branch.physical);
            const linked = frame.linked or kind == .sym_link;
            if (frame.ancestors.contains(branch.directory.inode) or (linked and self.excluded(branch.physical))) continue;
            const depth = frame.depth + 1;
            const expanded = requestedExpansion(self, path);
            const repo = in_repo or repoKind(self, branch.directory.dir) != null;
            const lazy = depth >= @min(options.max_depth, links.max_depth) or
                (!expanded and kind == .sym_link and policy.symlinks == .expanded) or
                (!options.complete and !expanded and !included and
                    (ignored or (!repo and policy.depth != 0 and depth >= policy.depth)));
            owns_path = false;
            const index = try builder.addOwned(path, .directory, depth);
            builder.entries.items[index].ignored = ignored;
            builder.entries.items[index].lazy = lazy;
            builder.entries.items[index].linked = linked;
            if (ignored) builder.ignored_left -|= 1;
            if (!lazy) try scanDir(self, builder, .{
                .dir = branch.directory.dir,
                .relative = path,
                .physical = branch.physical,
                .depth = depth,
                .in_repo = repo,
                .ignored = git_ignored,
                .gitignore = gitignore,
                .repo_exclude = repo_exclude,
                .git_prefix = frame.git_prefix,
                .linked = linked,
                .ancestors = &.{ .inode = branch.directory.inode, .parent = frame.ancestors },
            }, options);
        }
    }
    fn requestedExpansion(self: *const Model, path: []const u8) bool {
        if (self.expanded.contains(path)) return true;
        var keys = self.expanded.keyIterator();
        while (keys.next()) |key| if (key.len > path.len and key.*[path.len] == '/' and
            std.mem.startsWith(u8, key.*, path)) return true;
        return false;
    }
    fn repoKind(self: *Model, dir: Dir) ?File.Kind {
        const stat = dir.statFile(self.io, ".git", .{ .follow_symlinks = false }) catch return null;
        return switch (stat.kind) {
            .directory, .file => stat.kind, // A gitfile identifies a linked worktree or submodule.
            else => null,
        };
    }
    const Enclosing = struct {
        prefix: []const u8 = "",
        in_repo: bool = false,
        ignored: bool = false,
        gitignore: ?*const patterns.Ignore = null,
        repo_exclude: ?*const patterns.Ignore = null,
    };
    fn containingRepo(self: *Model, builder: *Builder, arena: Allocator, options: ScanOptions) Error!Enclosing {
        if (repoKind(self, self.root) != null) return .{ .in_repo = true };
        // Workspace previews never walk outside root. Only the fixed Git ignore
        // files of the enclosing repository are read here, via checked directories.
        var parents: [links.max_depth]Dir = undefined;
        var names: [links.max_depth][]const u8 = undefined;
        var count: usize = 0;
        defer for (parents[0..count]) |dir| dir.close(self.io);
        var current = self.root;
        var absolute: []const u8 = self.root_path;
        var inode = self.resolver.root_inode;
        while (count < parents.len) {
            if (isCanceled(options)) return error.Canceled;
            const dirname = Dir.path.dirname(absolute) orelse break;
            const name = Dir.path.basename(absolute);
            if (!links.validComponent(name)) break;
            const parent = Directory.open(self.io, current, "..", false) catch break;
            if (parent.inode == inode) {
                parent.dir.close(self.io);
                break;
            }
            parents[count] = parent.dir;
            names[count] = name;
            count += 1;
            current = parent.dir;
            absolute = dirname;
            inode = parent.inode;
            if (repoKind(self, current)) |repo| {
                var enclosing: Enclosing = .{ .in_repo = true };
                if (repo == .directory) enclosing.repo_exclude = try storeRule(self, arena, try readRepoExclude(self, builder, current), 0, null);
                var i = count;
                while (i > 0) {
                    i -= 1;
                    enclosing.gitignore = try storeRule(self, arena, try readIgnore(self, builder, parents[i], ".gitignore"), enclosing.prefix.len, enclosing.gitignore);
                    enclosing.prefix = try links.append(arena, enclosing.prefix, names[i]);
                    if (ignoredBy(enclosing.gitignore, enclosing.repo_exclude, enclosing.prefix, names[i], true)) {
                        enclosing.ignored = true;
                        break;
                    }
                }
                return enclosing;
            }
        }
        return .{};
    }
    fn storeRule(self: *Model, arena: Allocator, bytes: []const u8, base_len: usize, parent: ?*const patterns.Ignore) Allocator.Error!?*const patterns.Ignore {
        defer self.allocator.free(bytes);
        if (bytes.len == 0) return parent;
        const rule = try arena.create(patterns.Ignore);
        rule.* = .{ .parent = parent, .base_len = base_len, .bytes = try arena.dupe(u8, bytes) };
        return rule;
    }
    fn gitIsIgnored(allocator: Allocator, prefix: []const u8, path: []const u8, name: []const u8, is_dir: bool, gitignore: ?*const patterns.Ignore, repo_exclude: ?*const patterns.Ignore) Allocator.Error!bool {
        if (prefix.len == 0 or (gitignore == null and repo_exclude == null)) return ignoredBy(gitignore, repo_exclude, path, name, is_dir);
        const full = try links.append(allocator, prefix, path);
        defer allocator.free(full);
        return ignoredBy(gitignore, repo_exclude, full, name, is_dir);
    }
    fn ignoredBy(gitignore: ?*const patterns.Ignore, repo_exclude: ?*const patterns.Ignore, path: []const u8, name: []const u8, is_dir: bool) bool {
        if (gitignore) |rules| if (rules.decision(path, name, is_dir)) |ignored| return ignored;
        return if (repo_exclude) |rules| rules.decision(path, name, is_dir) orelse false else false;
    }
    fn readIgnore(self: *Model, builder: *Builder, dir: Dir, name: []const u8) Error![]const u8 {
        const limit = @min(builder.ignore_bytes_left, 64 * 1024);
        if (limit == 0) {
            builder.limited = true;
            return "";
        }
        const bytes = self.readRegular(dir, name, limit, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => {
                builder.limited = true;
                return "";
            },
            else => return "",
        };
        builder.ignore_bytes_left -= bytes.len;
        return bytes;
    }
    fn readRepoExclude(self: *Model, builder: *Builder, dir: Dir) Error![]const u8 {
        const dotgit = Directory.open(self.io, dir, ".git", false) catch return "";
        defer dotgit.dir.close(self.io);
        const info = Directory.open(self.io, dotgit.dir, "info", false) catch return "";
        defer info.dir.close(self.io);
        return readIgnore(self, builder, info.dir, "exclude");
    }
    fn isCanceled(options: ScanOptions) bool {
        return options.cancel != null and options.cancel.?.load(.acquire);
    }
};

const Builder = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    max_entries: usize,
    visits_left: usize,
    path_bytes_left: usize,
    ignored_left: usize,
    ignore_bytes_left: usize,
    limited: bool = false,
    batch_remaining: u8 = batch_entries,

    const batch_entries = 64;

    fn visit(self: *Builder, model: *Model, batch: ScanOptions.BatchCallback) void {
        self.batch_remaining -= 1;
        if (self.batch_remaining == 0) {
            self.batch_remaining = batch_entries;
            batch.run(batch.context, model);
        }
    }

    fn addOwned(
        self: *Builder,
        path: []u8,
        kind: Kind,
        depth: u16,
    ) Error!u32 {
        errdefer self.allocator.free(path);
        const index = self.entries.items.len;
        if (index >= self.max_entries or index >= std.math.maxInt(u32))
            return error.EntryLimitExceeded;
        if (path.len > self.path_bytes_left) return error.EntryLimitExceeded;
        self.path_bytes_left -= path.len;
        try self.entries.append(self.allocator, .{
            .id = path,
            .name = basename(path),
            .relative_path = path,
            .kind = kind,
            .parent = null,
            .depth = depth,
        });
        return @intCast(index);
    }

    fn deinit(self: *Builder) void {
        for (self.entries.items) |entry| self.allocator.free(entry.relative_path);
        self.entries.deinit(self.allocator);
    }
};
fn lessEntry(_: void, left: Entry, right: Entry) bool {
    var a = std.mem.splitScalar(u8, left.relative_path, '/');
    var b = std.mem.splitScalar(u8, right.relative_path, '/');
    while (a.next()) |x| {
        const y = b.next() orelse return false;
        switch (std.mem.order(u8, x, y)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
    return b.next() != null;
}
fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
}
