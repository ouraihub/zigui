//! Read-only discovery of conventional local Git worktrees; no refs, objects or config are read.
const std = @import("std");
const builtin = @import("builtin");
const git = @import("git.zig");
const editor_file = @import("editor_file.zig");
const links = @import("links.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const eql = std.mem.eql;

const max_path = 4096;
const max_visits = 64;
const max_entries = 64;

pub const Entry = @import("autocode_project_contract").GitWorktree;

/// All entry strings are owned by the snapshot. Main is first; `current` is always valid.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,
    current: usize,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const LinkedHead = struct { name: [256]u8, name_len: usize, branch: git.Branch };

pub const LinkedRepo = struct {
    /// Owned handle to the verified main `.git` directory. Caller closes it.
    common: Dir,
    linked_head: Head,

    pub fn head(self: *const LinkedRepo) []const u8 {
        return self.linked_head.raw[0..self.linked_head.len];
    }
};

/// Verify the selected linked worktree without enumerating other registrations.
pub fn openLinked(io: Io, root_path: []const u8, root: Dir) !LinkedRepo {
    var selected_buf: PathBuffer = undefined;
    var metadata_buf: PathBuffer = undefined;
    const repo = try linkedForHandle(io, root_path, root, &selected_buf, &metadata_buf);
    repo.worktrees.?.close(io);
    return .{ .common = repo.common, .linked_head = repo.linked.?.head };
}

/// Lightweight title-bar lookup. The supplied handle belongs to the selected root.
pub fn linkedHead(gpa: Allocator, io: Io, root_path: []const u8, root: Dir) ?LinkedHead {
    _ = gpa;
    var selected_buf: PathBuffer = undefined;
    var metadata_buf: PathBuffer = undefined;
    const repo = linkedForHandle(io, root_path, root, &selected_buf, &metadata_buf) catch return null;
    defer repo.close(io);
    const linked = repo.linked.?;
    var result: LinkedHead = .{ .name = undefined, .name_len = linked.name.len, .branch = linked.head.display };
    @memcpy(result.name[0..linked.name.len], linked.name);
    return result;
}

fn linkedForHandle(io: Io, root_path: []const u8, root: Dir, selected_buf: *PathBuffer, metadata_buf: *PathBuffer) !Repo {
    const selected = try localPath(null, root_path, selected_buf);
    const checked = try openLocal(io, selected);
    defer checked.close(io);
    if ((try checked.stat(io)).inode != (try root.stat(io)).inode) return error.InvalidPath;
    if ((try checked.statFile(io, ".git", .{ .follow_symlinks = false })).kind != .file) return error.NotLinkedWorktree;
    return fromLinked(io, checked, selected, metadata_buf, false);
}

/// The selected root must be an absolute local path. Invalid selected metadata fails;
/// stale, unsafe or malformed registrations other than the selected root are omitted.
pub fn read(gpa: Allocator, io: Io, root_path: []const u8) !Snapshot {
    var selected_buf: PathBuffer = undefined;
    const selected = try localPath(null, root_path, &selected_buf);
    const root = try openLocal(io, selected);
    defer root.close(io);
    const marker = root.statFile(io, ".git", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.NotRepository,
        else => return err,
    };
    var metadata_buf: PathBuffer = undefined;
    const repo = switch (marker.kind) {
        .directory => try fromMain(io, root, selected),
        .file => try fromLinked(io, root, selected, &metadata_buf, true),
        else => return error.InvalidMetadata,
    };
    defer repo.close(io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(Entry) = .empty;
    try append(a, &rows, "main", repo.main_path, &repo.main_head);
    if (repo.linked) |*linked| try append(a, &rows, linked.name, selected, &linked.head);
    if (repo.worktrees) |worktrees| {
        var iter = worktrees.iterateAssumeFirstIteration();
        var visits: usize = 0;
        // ponytail: cap visited rows, including invalid ones; no exhaustive search of huge registries.
        while (visits < max_visits and rows.items.len < max_entries) : (visits += 1) {
            const item = (try iter.next(io)) orelse break;
            if ((item.kind != .directory and item.kind != .unknown) or !validId(item.name)) continue;
            if (repo.linked) |linked| if (eql(u8, item.name, linked.name)) continue;
            var candidate_buf: PathBuffer = undefined;
            const row = registration(io, repo.main_path, worktrees, item.name, &candidate_buf) catch |err| switch (err) {
                error.Canceled => return err,
                else => continue,
            };
            try append(a, &rows, item.name, row.path, &row.head);
        }
    }
    std.mem.sortUnstable(Entry, rows.items[1..], {}, struct {
        fn less(_: void, left: Entry, right: Entry) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.less);
    const current = if (repo.linked) |linked| for (rows.items[1..], 1..) |entry, index| {
        if (eql(u8, entry.name, linked.name)) break index;
    } else unreachable else 0;
    return .{ .arena = arena, .entries = rows.items, .current = current };
}

const Head = struct {
    display: git.Branch,
    on_branch: bool,
    raw: [259]u8 = undefined,
    len: usize = 0,
};

fn append(a: Allocator, rows: *std.ArrayList(Entry), name: []const u8, path: []const u8, head: *const Head) !void {
    try rows.append(a, .{
        .name = try a.dupe(u8, name),
        .path = try a.dupe(u8, path),
        .branch = if (head.on_branch) try a.dupe(u8, head.display.name().?) else null,
    });
}

const Repo = struct {
    common: Dir,
    main_path: []const u8,
    main_head: Head,
    worktrees: ?Dir,
    linked: ?struct { name: []const u8, head: Head } = null,

    fn close(self: Repo, io: Io) void {
        self.common.close(io);
        if (self.worktrees) |dir| dir.close(io);
    }
};

fn fromMain(io: Io, root: Dir, main: []const u8) !Repo {
    const git_dir = try openDir(io, root, ".git", false);
    errdefer git_dir.close(io);
    const head = try mainHead(io, git_dir);
    const worktrees: ?Dir = openDir(io, git_dir, "worktrees", true) catch |err| switch (err) {
        error.Canceled => return err,
        else => null,
    };
    return .{ .common = git_dir, .main_path = main, .main_head = head, .worktrees = worktrees };
}

fn fromLinked(io: Io, root: Dir, selected: []const u8, metadata_buf: *PathBuffer, iterate: bool) !Repo {
    const metadata = try gitFileTarget(io, root, selected, metadata_buf);
    const name = basename(metadata);
    const worktrees_path = parent(metadata);
    const git_path = parent(worktrees_path);
    if (!validId(name) or !eql(u8, basename(worktrees_path), "worktrees") or !eql(u8, basename(git_path), ".git"))
        return error.InvalidMetadata;
    const main = parent(git_path);
    const main_dir = try openLocal(io, main);
    defer main_dir.close(io);
    const git_dir = try openDir(io, main_dir, ".git", false);
    errdefer git_dir.close(io);
    const worktrees = try openDir(io, git_dir, "worktrees", iterate);
    errdefer worktrees.close(io);
    const meta = try openDir(io, worktrees, name, false);
    defer meta.close(io);

    var back_buf: PathBuffer = undefined;
    const back = try registeredMarker(io, meta, metadata, git_path, &back_buf);
    if (!eql(u8, parent(back), selected)) return error.InvalidMetadata;
    return .{
        .common = git_dir,
        .main_path = main,
        .main_head = try mainHead(io, git_dir),
        .worktrees = worktrees,
        .linked = .{ .name = name, .head = try readHead(io, meta) },
    };
}

fn registration(io: Io, main: []const u8, worktrees: Dir, name: []const u8, marker_buf: *PathBuffer) !struct { path: []const u8, head: Head } {
    var meta_buf: PathBuffer = undefined;
    const metadata = std.fmt.bufPrint(&meta_buf, "{s}{s}.git/worktrees/{s}", .{
        main, if (main[main.len - 1] == '/') "" else "/", name,
    }) catch return error.InvalidMetadata;
    if (!editor_file.validRoot(metadata)) return error.InvalidMetadata;
    const meta = try openDir(io, worktrees, name, false);
    defer meta.close(io);
    const marker = try registeredMarker(io, meta, metadata, parent(parent(metadata)), marker_buf);
    const path = parent(marker);
    if (eql(u8, path, main)) return error.InvalidMetadata;
    const target = try openLocal(io, path);
    defer target.close(io);
    var forward_buf: PathBuffer = undefined;
    const forward = try gitFileTarget(io, target, path, &forward_buf);
    if (!eql(u8, forward, metadata)) return error.InvalidMetadata;
    return .{ .path = path, .head = try readHead(io, meta) };
}

/// Check common metadata lexically, without opening whatever `commondir` describes.
fn registeredMarker(io: Io, meta: Dir, metadata: []const u8, git_path: []const u8, marker_buf: *PathBuffer) ![]const u8 {
    var line_buf: [max_path + 1]u8 = undefined;
    var common_buf: PathBuffer = undefined;
    const common = try localPath(metadata, try readLine(io, meta, "commondir", &line_buf), &common_buf);
    if (!eql(u8, common, git_path)) return error.InvalidMetadata;
    const marker = try localPath(metadata, try readLine(io, meta, "gitdir", &line_buf), marker_buf);
    if (!eql(u8, basename(marker), ".git")) return error.InvalidMetadata;
    return marker;
}

fn gitFileTarget(io: Io, root: Dir, selected: []const u8, buffer: *PathBuffer) ![]const u8 {
    var line_buf: [max_path + 1]u8 = undefined;
    const line = try readLine(io, root, ".git", &line_buf);
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, line, prefix)) return error.InvalidMetadata;
    return localPath(selected, line[prefix.len..], buffer);
}

fn mainHead(io: Io, dir: Dir) !Head {
    if (dir.statFile(io, "commondir", .{ .follow_symlinks = false })) |_| {
        return error.InvalidMetadata;
    } else |err| if (err != error.FileNotFound) return err;
    return readHead(io, dir);
}

fn readHead(io: Io, dir: Dir) !Head {
    var head: Head = .{ .display = .{}, .on_branch = false };
    const line = try readLine(io, dir, "HEAD", &head.raw);
    head.len = line.len;
    const prefix = "ref: ";
    const heads = "refs/heads/";
    const label = if (std.mem.startsWith(u8, line, prefix)) blk: {
        const ref = line[prefix.len..];
        if (!git.validRef(ref) or eql(u8, ref, "refs/heads")) return error.InvalidMetadata;
        if (!std.mem.startsWith(u8, ref, heads)) return head;
        head.on_branch = true;
        break :blk ref[heads.len..];
    } else blk: {
        if (git.validHeadOid(line) == null) {
            if (line.len != 64 or std.mem.allEqual(u8, line, '0')) return error.InvalidMetadata;
            for (line) |c| if (!std.ascii.isHex(c)) return error.InvalidMetadata;
        }
        break :blk line[0..7];
    };
    head.display.len = label.len;
    @memcpy(head.display.data[0..label.len], label);
    return head;
}

fn readLine(io: Io, dir: Dir, name: []const u8, buffer: []u8) ![]const u8 {
    // Stat before opening to avoid special files; no-follow open and check the handle too.
    if ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind != .file) return error.InvalidMetadata;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size >= buffer.len) return error.InvalidMetadata;
    const n = try file.readPositionalAll(io, buffer, 0);
    if (n != stat.size) return error.InvalidMetadata;
    var line = buffer[0..n];
    if (std.mem.endsWith(u8, line, "\n")) {
        line = line[0 .. line.len - 1];
        if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
    }
    if (line.len == 0 or !std.unicode.utf8ValidateSlice(line)) return error.InvalidMetadata;
    for (line) |c| if (c < ' ' or c == 0x7f) return error.InvalidMetadata;
    return line;
}

const PathBuffer = [max_path]u8;
const anchor_len = if (builtin.os.tag == .windows) 3 else 1;

fn validId(name: []const u8) bool {
    return name.len <= 256 and links.validComponent(name);
}

fn basename(path: []const u8) []const u8 {
    return path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse unreachable) + 1 ..];
}

fn parent(path: []const u8) []const u8 {
    return path[0..@max(anchor_len, std.mem.lastIndexOfScalar(u8, path, '/') orelse unreachable)];
}

// Return one absolute spelling, with forward slashes and a normalized drive letter.
// Conventional relative pointers step up first, then down. Don't collapse a descent
// across `..`: that would silently bypass checking that component for a symlink.
fn localPath(base: ?[]const u8, input: []const u8, buffer: *PathBuffer) ![]const u8 {
    // Accept extended DOS spelling for the selected root, never for metadata pointers.
    const text = if (builtin.os.tag == .windows and base == null and std.mem.startsWith(u8, input, "\\\\?\\")) input[4..] else input;
    if (text.len == 0 or text.len > buffer.len) return error.InvalidPath;
    var rest = text;
    var len: usize = anchor_len;
    var descended = false;
    if (builtin.os.tag == .windows and Dir.path.getWin32PathType(u8, text) == .drive_absolute and std.ascii.isAlphabetic(text[0])) {
        buffer[0..3].* = .{ std.ascii.toUpper(text[0]), ':', '/' };
        rest = text[3..];
        descended = true;
    } else if (builtin.os.tag != .windows and text[0] == '/' and !std.mem.startsWith(u8, text, "//")) {
        buffer[0] = '/';
        rest = text[1..];
        descended = true;
    } else {
        if (std.mem.indexOfScalar(u8, links.separators, text[0]) != null) return error.InvalidPath;
        const relative_to = base orelse return error.InvalidPath;
        @memcpy(buffer[0..relative_to.len], relative_to);
        len = relative_to.len;
    }
    var parts = std.mem.tokenizeAny(u8, rest, links.separators);
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > links.max_depth) return error.InvalidPath;
        if (eql(u8, part, ".")) continue;
        if (eql(u8, part, "..")) {
            if (descended or len == anchor_len) return error.InvalidPath;
            len = parent(buffer[0..len]).len;
            continue;
        }
        if (len + @intFromBool(len != anchor_len) + part.len > buffer.len) return error.InvalidPath;
        if (len != anchor_len) {
            buffer[len] = '/';
            len += 1;
        }
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
        descended = true;
    }
    const path = buffer[0..len];
    if (!editor_file.validRoot(path) or std.mem.count(u8, path, "/") > links.max_depth) return error.InvalidPath;
    if (builtin.os.tag == .windows) {
        const drive: [3:0]u16 = .{ path[0], ':', '\\' };
        switch (GetDriveTypeW(&drive)) {
            2, 3, 5, 6 => {}, // Removable, fixed, optical, and RAM disks (not mapped drives).
            else => return error.InvalidPath,
        }
    }
    return path;
}

extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;

fn openLocal(io: Io, path: []const u8) !Dir {
    const anchor = if (builtin.os.tag == .windows) [3]u8{ path[0], ':', '\\' } else undefined;
    var dir = try openDir(io, .cwd(), if (builtin.os.tag == .windows) &anchor else "/", false);
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, path[anchor_len..], '/');
    while (parts.next()) |part| {
        if (part.len == 0) break; // The volume root itself.
        const next = try openDir(io, dir, part, false);
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn openDir(io: Io, dir: Dir, name: []const u8, iterate: bool) !Dir {
    return (try links.Directory.open(io, dir, name, iterate)).dir;
}

const t = std.testing;

fn fixturePath(dir: Dir, name: []const u8, buffer: *PathBuffer) ![]const u8 {
    var absolute: [Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(t.io, &absolute);
    const joined = try std.fmt.bufPrint(buffer, "{s}/{s}", .{ absolute[0..len], name });
    var normalized: PathBuffer = undefined;
    const path = try localPath(null, joined, &normalized);
    @memcpy(buffer[0..path.len], path);
    return buffer[0..path.len];
}

fn put(dir: Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(t.io, .{ .sub_path = path, .data = data });
}

test "Git worktrees find main and linked roots through reciprocal pointers" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var main_buf: PathBuffer = undefined;
    var topic_buf: PathBuffer = undefined;
    const main = try fixturePath(dir, "repo dir", &main_buf);
    const topic = try fixturePath(dir, "checkout", &topic_buf);
    try dir.createDirPath(t.io, "repo dir/.git/worktrees/topic-id");
    try dir.createDir(t.io, "checkout", .default_dir);
    try put(dir, "repo dir/.git/HEAD", "ref: refs/heads/trunk\n");
    try put(dir, "checkout/.git", "gitdir: ../repo dir/.git/worktrees/topic-id\r\n");
    var marker_buf: PathBuffer = undefined;
    const marker = try std.fmt.bufPrint(&marker_buf, "{s}/.git\n", .{topic});
    try put(dir, "repo dir/.git/worktrees/topic-id/gitdir", marker);
    try put(dir, "repo dir/.git/worktrees/topic-id/commondir", "../..\n");
    try put(dir, "repo dir/.git/worktrees/topic-id/HEAD", "ref: refs/heads/feature/example\n");

    var from_main = try read(t.allocator, t.io, main);
    defer from_main.deinit();
    try t.expectEqual(@as(usize, 0), from_main.current);
    try t.expectEqual(@as(usize, 2), from_main.entries.len);
    try t.expectEqualStrings("main", from_main.entries[0].name);
    try t.expectEqualStrings("trunk", from_main.entries[0].branch.?);
    try t.expectEqualStrings(topic, from_main.entries[1].path);
    try t.expectEqualStrings("topic-id", from_main.entries[1].name);
    try t.expectEqualStrings("feature/example", from_main.entries[1].branch.?);

    const absolute_forward = try std.fmt.bufPrint(&marker_buf, "gitdir: {s}/.git/worktrees/topic-id\n", .{main});
    try put(dir, "checkout/.git", absolute_forward);
    var from_topic = try read(t.allocator, t.io, topic);
    defer from_topic.deinit();
    try t.expectEqual(@as(usize, 1), from_topic.current);
    try t.expectEqualStrings(main, from_topic.entries[0].path);
    const checked = try openLocal(t.io, topic);
    defer checked.close(t.io);
    const detached = "af123451234567890abcdef0123456789abcdef0";
    try put(dir, "repo dir/.git/worktrees/topic-id/HEAD", detached ++ "\n");
    const opened = try openLinked(t.io, topic, checked);
    defer opened.common.close(t.io);
    try t.expectEqualStrings(detached, opened.head());
    const linked = linkedHead(t.allocator, t.io, topic, checked).?;
    try t.expectEqualStrings("topic-id", linked.name[0..linked.name_len]);
    try t.expectEqualStrings(detached[0..7], linked.branch.name().?);
    var detached_snapshot = try read(t.allocator, t.io, topic);
    defer detached_snapshot.deinit();
    try t.expectEqual(@as(?[]const u8, null), detached_snapshot.entries[detached_snapshot.current].branch);
}

test "Git worktrees ignore forged pointers and unsafe metadata" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var main_buf: PathBuffer = undefined;
    var other_buf: PathBuffer = undefined;
    const main = try fixturePath(dir, "main", &main_buf);
    const other = try fixturePath(dir, "other", &other_buf);
    try dir.createDirPath(t.io, "main/.git/worktrees/imposter");
    try dir.createDir(t.io, "other", .default_dir);
    try t.expectError(error.NotRepository, read(t.allocator, t.io, other));
    try put(dir, "main/.git/HEAD", "ref: refs/heads/main\n");
    try put(dir, "main/.git/worktrees/imposter/gitdir", "../../../../other/.git\n");
    try put(dir, "main/.git/worktrees/imposter/commondir", "../..\n");
    try put(dir, "main/.git/worktrees/imposter/HEAD", "ref: refs/heads/not-mine\n");
    try put(dir, "other/.git", "gitdir: ../main/.git/worktrees/someone-else\n");
    {
        var snapshot = try read(t.allocator, t.io, main);
        defer snapshot.deinit();
        try t.expectEqual(@as(usize, 1), snapshot.entries.len);
    }

    try put(dir, "other/.git", "gitdir: ../main/.git/worktrees/imposter\n");
    try put(dir, "main/.git/worktrees/imposter/commondir", "//server/share/.git\n");
    try t.expectError(error.InvalidPath, read(t.allocator, t.io, other));
    try put(dir, "main/.git/worktrees/imposter/commondir", "../..\n");
    try put(dir, "main/.git/worktrees/imposter/HEAD", "ref: refs/heads/bad..ref\n");
    try t.expectError(error.InvalidMetadata, read(t.allocator, t.io, other));

    try put(dir, "main/.git/worktrees/imposter/HEAD", "ref: refs/heads/topic\n");
    try put(dir, "main/.git/worktrees/imposter/gitdir", "../../../../another/.git\n");
    try t.expectError(error.InvalidMetadata, read(t.allocator, t.io, other));
}

test "[integration] Git worktrees exclude a linked HEAD even with reciprocal metadata" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var main_buf: PathBuffer = undefined;
    const main = try fixturePath(dir, "main", &main_buf);
    try dir.createDirPath(t.io, "main/.git/worktrees/imposter");
    try dir.createDir(t.io, "other", .default_dir);
    try put(dir, "main/.git/HEAD", "ref: refs/heads/main\n");
    try put(dir, "other/.git", "gitdir: ../main/.git/worktrees/imposter\n");
    try put(dir, "main/.git/worktrees/imposter/commondir", "../..\n");
    try put(dir, "main/.git/worktrees/imposter/gitdir", "../../../../other/.git\n");
    const head_path = "main/.git/worktrees/imposter/HEAD";
    try @import("test_policy").link("Git worktree HEAD", dir, "../../HEAD", head_path, .file);
    var snapshot = try read(t.allocator, t.io, main);
    defer snapshot.deinit();
    try t.expectEqual(@as(usize, 1), snapshot.entries.len);
}

test "Git worktree metadata files are bounded" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: PathBuffer = undefined;
    const path = try fixturePath(tmp.dir, "", &root_buf);
    const data: [max_path + 1]u8 = @splat('a');
    try put(tmp.dir, ".git", &data);
    try t.expectError(error.InvalidMetadata, read(t.allocator, t.io, path));
}
