const std = @import("std");
const git = @import("../repository.zig");
const git_index = @import("../index.zig");
const write = @import("transaction.zig");
const t = std.testing;
const io = t.io;
const a = t.allocator;
const Dir = std.Io.Dir;
const Sha = std.crypto.hash.Sha1;
const Oid = [Sha.digest_length]u8;

const Repo = struct {
    tmp: t.TmpDir,
    path: [Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
    inode: std.Io.File.INode = undefined,

    fn setup(self: *Repo) !void {
        self.len = try self.tmp.dir.realPath(io, &self.path);
        self.inode = (try self.tmp.dir.stat(io)).inode;
    }

    fn run(self: *Repo, action: write.Action) !void {
        return self.runPrivate(&.{}, action);
    }

    fn runPrivate(self: *Repo, patterns: []const []const u8, action: write.Action) !void {
        return write.run(a, io, self.path[0..self.len], self.inode, patterns, action);
    }

    fn file(self: *Repo, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Repo, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, path, a, .limited(1024 * 1024));
    }

    fn expectFile(self: *Repo, path: []const u8, expected: []const u8) !void {
        const data = try self.read(path);
        defer a.free(data);
        try t.expectEqualStrings(expected, data);
    }

    fn review(self: *Repo, files: usize) !write.Action {
        const index = try self.read(".git/index");
        defer a.free(index);
        const head = try self.read(".git/HEAD");
        defer a.free(head);
        const dir = try self.tmp.dir.openDir(io, ".git", .{});
        defer dir.close(io);
        var out: write.Commit = .{ .title = "Save the staged files", .name = "Test Author", .email = "test@example.test", .head_digest = undefined, .reviewed_files = files };
        var index_digest: Oid = undefined;
        Sha.hash(index, &index_digest, .{});
        Sha.hash(head, &out.head_digest, .{});
        out.index_digest = index_digest;
        out.head_oid = try git.readHead(a, io, dir, null);
        return .{ .commit = out };
    }

    fn expectIndex(self: *Repo, paths: []const []const u8, contents: []const []const u8) !void {
        const raw = try self.read(".git/index");
        defer a.free(raw);
        var reader = try git_index.Reader.init(raw, 100);
        try t.expectEqual(paths.len, @as(usize, reader.remaining));
        for (paths, contents) |path, data| {
            const entry = (try reader.next()).?;
            try t.expectEqualStrings(path, entry.path);
            try t.expectEqual(git.blobOid(data), entry.oid);
        }
        try t.expect((try reader.next()) == null);
        try t.expectEqual(reader.body.len, reader.pos);
    }
};

test "Git writes initialize a new repository and refuse reinit or stale roots" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try t.expectError(error.InvalidBranch, repo.run(.{ .init = "refs/../main" }));
    try t.expectError(error.InvalidBranch, repo.run(.{ .init = "foo.lock/main" }));
    try t.expectError(error.WorkspaceChanged, write.run(a, io, repo.path[0..repo.len], repo.inode ^ 1, &.{}, .{ .init = "main" }));
    try repo.run(.{ .init = "work/topic" });
    try repo.expectFile(".git/HEAD", "ref: refs/heads/work/topic\n");
    try t.expectError(error.AlreadyRepository, repo.run(.{ .init = "other" }));
    try repo.expectFile(".git/HEAD", "ref: refs/heads/work/topic\n");
    try repo.file("file", "hello");
    try repo.run(.{ .stage = "file" });
    try repo.run(try repo.review(1));
    _ = try repo.tmp.dir.statFile(io, ".git/refs/heads/work/topic", .{});
}

test "Git writes stage, unstage, and commit against the index, not working files" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.run(.{ .init = "main" });
    try repo.tmp.dir.createDirPath(io, "one");
    try repo.file("one/nested", "nested");
    try repo.file("one.txt", "first");
    try repo.file("one0", "one zero");
    try repo.run(.{ .stage = "one/nested" });
    try repo.run(.{ .stage = "one0" });
    try repo.run(.{ .stage = "one.txt" });
    try repo.run(.{ .unstage = "one0" });
    try repo.expectIndex(&.{ "one.txt", "one/nested" }, &.{ "first", "nested" });
    try repo.file("one.txt", "uncommitted work");
    try repo.run(try repo.review(2));
    const first = try repo.review(2);
    try t.expectError(error.NothingToCommit, repo.run(first));
    const dir = try repo.tmp.dir.openDir(io, ".git", .{});
    defer dir.close(io);
    const first_commit = try git.looseObject(a, io, dir, first.commit.head_oid.?, 1024);
    defer a.free(first_commit);
    const body = git.payload(first_commit);
    try t.expect(std.mem.startsWith(u8, body, "tree "));
    const tree = try git.looseObject(a, io, dir, git.validHeadOid(body[5..45]).?, 1024);
    defer a.free(tree);
    const tree_body = git.payload(tree);
    try t.expect(std.mem.startsWith(u8, tree_body, "100644 one.txt\x00"));
    try t.expectEqual(git.blobOid("first"), tree_body[15..35].*);
    try t.expect(std.mem.startsWith(u8, tree_body[35..], "40000 one\x00"));
    try repo.run(.{ .stage = "one.txt" });
    try repo.run(.{ .unstage = "one.txt" });
    try repo.expectIndex(&.{ "one.txt", "one/nested" }, &.{ "first", "nested" });
    try repo.tmp.dir.deleteFile(io, "one/nested");
    try repo.run(.{ .stage = "one/nested" });
    try repo.expectIndex(&.{"one.txt"}, &.{"first"});
    try repo.run(.{ .unstage = "one/nested" });
    try repo.expectIndex(&.{ "one.txt", "one/nested" }, &.{ "first", "nested" });
    try repo.run(.{ .stage = "one/nested" });
    try repo.run(try repo.review(1));
    try repo.expectFile("one.txt", "uncommitted work");
    const latest = (try git.readHead(a, io, dir, null)).?;
    const raw = try git.looseObject(a, io, dir, latest, 1024);
    defer a.free(raw);
    var buf: [128]u8 = undefined;
    const parent = try std.fmt.bufPrint(&buf, "\nparent {x}\nauthor Test Author <test@example.test> ", .{&first.commit.head_oid.?});
    try t.expect(std.mem.indexOf(u8, git.payload(raw), parent) != null);
}

test "Git writes block private paths, stale reviews, and conventional locks" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.run(.{ .init = "main" });
    try repo.tmp.dir.createDirPath(io, "hidden");
    try repo.file("hidden/file", "hidden");
    try repo.file("public", "public");
    try t.expectError(error.PrivatePath, repo.runPrivate(&.{"hidden"}, .{ .stage = "hidden/file" }));
    try t.expectError(error.PrivatePath, repo.run(.{ .stage = "../external" }));
    try t.expectError(error.PrivatePath, repo.run(.{ .stage = ".zigui-trash/deleted" }));
    try repo.file(".git/index.lock", "owned by another writer");
    try t.expectError(error.Locked, repo.run(.{ .stage = "public" }));
    try repo.expectFile(".git/index.lock", "owned by another writer");
    try repo.tmp.dir.deleteFile(io, ".git/index.lock");
    try repo.file(".git/packed-refs.lock", "packing refs");
    try t.expectError(error.Locked, repo.run(.{ .stage = "public" }));
    try repo.expectFile(".git/packed-refs.lock", "packing refs");
    try repo.tmp.dir.deleteFile(io, ".git/packed-refs.lock");
    try repo.run(.{ .stage = "public" });
    const first = try repo.review(1);
    try repo.run(.{ .stage = "hidden/file" });
    try t.expectError(error.IndexChanged, repo.run(first));
    try t.expectError(error.PrivatePath, repo.runPrivate(&.{"hidden"}, try repo.review(2)));
    try t.expectError(error.UnreviewedChanges, repo.run(try repo.review(1)));
    const reviewed = try repo.review(2);
    try repo.file(".git/HEAD", "ref: refs/heads/other\n");
    try t.expectError(error.HeadChanged, repo.run(reviewed));
    try repo.file(".git/HEAD", "ref: refs/heads/main\n");
    try repo.file(".git/refs/heads/main.lock", "ref writer");
    try t.expectError(error.Locked, repo.run(reviewed));
    try repo.expectFile(".git/refs/heads/main.lock", "ref writer");
    try t.expectError(error.FileNotFound, repo.read(".git/refs/heads/main"));
    try repo.expectIndex(&.{ "hidden/file", "public" }, &.{ "hidden", "public" });
    try repo.tmp.dir.deleteFile(io, ".git/refs/heads/main.lock");
    try repo.run(reviewed);
    try t.expectError(error.HeadChanged, repo.run(reviewed));
    try repo.tmp.dir.deleteFile(io, "hidden/file");
    try repo.run(.{ .stage = "hidden/file" });
    try t.expectError(error.PrivatePath, repo.runPrivate(&.{"hidden"}, try repo.review(1)));
    try repo.tmp.dir.deleteFile(io, ".git/index");
    try t.expectError(error.Unsupported, repo.run(.{ .stage = "public" }));
}

test "Git writes reject redirects, unsafe worktree paths, and unsupported index records" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.file(".git", "gitdir: ../outside\n");
    try t.expectError(error.Unsupported, repo.run(.{ .stage = "file" }));
    try repo.tmp.dir.deleteFile(io, ".git");
    try repo.run(.{ .init = "main" });
    try repo.file("file", "data");
    try repo.file(".git/config", "[includeIf \"gitdir:**\"]\npath = ../external\n");
    try t.expectError(error.Unsupported, repo.run(.{ .stage = "file" }));
    try repo.file(".git/config", "[core]\nbare = false\\\n[remote \"origin\"]\nurl = C:\\\\repo\n");
    try t.expectError(error.Unsupported, repo.run(.{ .stage = "file" }));
    try repo.file(".git/config", "[core]\nrepositoryformatversion = 0\n[remote \"origin\"]\nurl = C:\\\\repo\n");
    try repo.file(".git/objects/info/alternates", "../../outside\n");
    try t.expectError(error.Unsupported, repo.run(.{ .stage = "file" }));
    try repo.tmp.dir.deleteFile(io, ".git/objects/info/alternates");
    try repo.tmp.dir.createDirPath(io, "folder");
    try t.expectError(error.UnsafePath, repo.run(.{ .stage = "folder" }));
    try t.expectError(error.UnsafePath, repo.run(.{ .stage = "file/child" }));
    try repo.run(.{ .stage = "file" });
    const index = try repo.read(".git/index");
    defer a.free(index);
    index[72] |= 0x80; // assume-valid record cannot be rewritten safely
    Sha.hash(index[0 .. index.len - 20], index[index.len - 20 ..][0..20], .{});
    try repo.file(".git/index", index);
    try t.expectError(error.Unsupported, repo.run(.{ .unstage = "file" }));
    try repo.expectFile(".git/index", index);
}

test "[integration] Git writes reject staging through a linked directory" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.run(.{ .init = "main" });
    try repo.tmp.dir.createDirPath(io, "folder");
    try repo.file("folder/child", "data");
    try @import("test_policy").link("Git stage", repo.tmp.dir, "folder", "alias", .directory);
    try t.expectError(error.UnsafePath, repo.run(.{ .stage = "alias/child" }));
}

test "Git batch keeps the index unchanged on a later failure or stale review" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.run(.{ .init = "main" });
    try repo.file("base", "baseline");
    try repo.run(.{ .stage = "base" });
    try repo.run(try repo.review(1));
    try repo.file("a", "first");
    try repo.file("b", "second");
    const review = (try repo.review(0)).commit;
    var batch: @import("autocode_project_contract").GitBatch = .{
        .paths = &.{ "a", "missing" },
        .head_digest = review.head_digest,
        .head_oid = review.head_oid,
        .index_digest = review.index_digest,
    };
    try t.expectError(error.FileNotFound, repo.run(.{ .stage_all = batch }));
    try repo.expectIndex(&.{"base"}, &.{"baseline"});
    batch.paths = &.{ "a", "b" };
    try t.expectError(error.PrivatePath, repo.runPrivate(&.{"b"}, .{ .stage_all = batch }));
    try repo.run(.{ .stage_all = batch });
    try repo.expectIndex(&.{ "a", "b", "base" }, &.{ "first", "second", "baseline" });
    try t.expectError(error.IndexChanged, repo.run(.{ .unstage_all = batch }));
    batch.index_digest = (try repo.review(2)).commit.index_digest;
    try repo.run(.{ .unstage_all = batch });
    try repo.expectIndex(&.{"base"}, &.{"baseline"});
    try repo.expectFile("b", "second");
    batch.index_digest = (try repo.review(0)).commit.index_digest;
    try repo.run(.{ .stage_all = batch });
    var commit = (try repo.review(2)).commit;
    commit.title = "Save two files\n\nKeep the message body.";
    try repo.run(.{ .commit = commit });
    const dir = try repo.tmp.dir.openDir(io, ".git", .{});
    defer dir.close(io);
    const raw = try git.looseObject(a, io, dir, (try git.readHead(a, io, dir, null)).?, 1024);
    defer a.free(raw);
    try t.expect(std.mem.endsWith(u8, git.payload(raw), "\n\nSave two files\n\nKeep the message body.\n"));
}

test "Git hunk writes preserve the other edit and refuse stale sources" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.run(.{ .init = "main" });
    const path = "two.txt";
    const before = "one\nunchanged\nthree\n";
    const after = "first\nunchanged\nlast\n";
    const partial = "first\nunchanged\nthree\n";
    try repo.file(path, before);
    try repo.run(.{ .stage = path });
    try repo.run(try repo.review(1));
    try repo.file(path, after);
    const review = (try repo.review(0)).commit;
    var hunk: write.Hunk = .{
        .path = path,
        .kind = .stage,
        .before = before,
        .after = after,
        .old_range = .{ .start = 0, .end = 4 },
        .new_range = .{ .start = 0, .end = 6 },
        .head_digest = review.head_digest,
        .head_oid = review.head_oid,
        .index_digest = review.index_digest,
    };
    try repo.run(.{ .hunk = hunk });
    try repo.expectIndex(&.{path}, &.{partial});
    try repo.expectFile(path, after);
    try t.expectError(error.IndexChanged, repo.run(.{ .hunk = hunk }));

    // With both edits staged, unstaging the first leaves the second staged.
    try repo.run(.{ .stage = path });
    hunk.kind = .unstage;
    hunk.index_digest = (try repo.review(1)).commit.index_digest;
    try repo.run(.{ .hunk = hunk });
    const other = "one\nunchanged\nlast\n";
    try repo.expectIndex(&.{path}, &.{other});
    try repo.expectFile(path, after);

    // Restore from the index, which differs from HEAD on the last line.
    hunk.kind = .restore;
    hunk.before = other;
    const pending = "first\nunchanged\npending\n";
    hunk.after = pending;
    hunk.index_digest = (try repo.review(1)).commit.index_digest;
    const stale = "first\nunchanged\nchanged again\n";
    try repo.file(path, stale);
    try t.expectError(error.WorkspaceChanged, repo.run(.{ .hunk = hunk }));
    try repo.expectFile(path, stale);
    try repo.file(path, pending);
    try repo.run(.{ .hunk = hunk });
    try repo.expectFile(path, "one\nunchanged\npending\n");
    try repo.expectIndex(&.{path}, &.{other});
}

test "Git hunks distinguish an absent path from an empty file" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.run(.{ .init = "main" });
    try repo.file("base", "");
    try repo.run(.{ .stage = "base" });
    try repo.run(try repo.review(1));
    const review = (try repo.review(0)).commit;
    try repo.tmp.dir.deleteFile(io, "base");
    var hunk: write.Hunk = .{
        .path = "base",
        .kind = .restore,
        .before = "",
        .after = "",
        .old_range = .{ .start = 0, .end = 0 },
        .new_range = .{ .start = 0, .end = 0 },
        .head_digest = review.head_digest,
        .head_oid = review.head_oid,
        .index_digest = review.index_digest,
        .work_exists = false,
    };
    try t.expectError(error.Unsupported, repo.run(.{ .hunk = hunk }));
    try t.expectError(error.FileNotFound, repo.read("base"));
    hunk.old_range.end = 1;
    hunk.kind = .stage;
    try t.expectError(error.InvalidHunk, repo.run(.{ .hunk = hunk }));
    try repo.expectIndex(&.{"base"}, &.{""});
    hunk.old_range.end = 0;
    hunk.work_exists = true;
    try t.expectError(error.WorkspaceChanged, repo.run(.{ .hunk = hunk }));
    try repo.expectIndex(&.{"base"}, &.{""});
    hunk.work_exists = false;
    try repo.run(.{ .hunk = hunk });
    try repo.expectIndex(&.{}, &.{});
    hunk.kind = .unstage;
    hunk.index_digest = (try repo.review(1)).commit.index_digest;
    try repo.run(.{ .hunk = hunk });
    try repo.expectIndex(&.{"base"}, &.{""});
    try t.expectError(error.FileNotFound, repo.read("base"));
}

test "Git writes a loose ref shadowing a packed branch" {
    var repo: Repo = .{ .tmp = t.tmpDir(.{}) };
    defer repo.tmp.cleanup();
    try repo.setup();
    try repo.run(.{ .init = "work/topic" });
    try repo.file("file", "first");
    try repo.run(.{ .stage = "file" });
    try repo.run(try repo.review(1));

    const head = (try repo.review(1)).commit.head_oid.?;
    var buf: [128]u8 = undefined;
    const packed_text = try std.fmt.bufPrint(&buf, "# pack-refs with: sorted\n{x} refs/heads/work/topic\n", .{&head});
    try repo.file(".git/packed-refs", packed_text);
    try repo.tmp.dir.deleteTree(io, ".git/refs/heads/work");

    try repo.file("file", "second");
    try repo.run(.{ .stage = "file" });
    try repo.run(.{ .unstage = "file" });
    try repo.expectIndex(&.{"file"}, &.{"first"});
    try t.expectError(error.FileNotFound, repo.read(".git/refs/heads/work/topic"));
    try repo.run(.{ .stage = "file" });
    const review = try repo.review(1);
    try repo.run(review);
    try t.expectError(error.HeadChanged, repo.run(review));
    try repo.expectFile(".git/packed-refs", packed_text);
    const latest = (try repo.review(0)).commit.head_oid.?;
    try t.expect(!std.mem.eql(u8, &head, &latest));
    var loose_buf: [41]u8 = undefined;
    try repo.expectFile(".git/refs/heads/work/topic", try std.fmt.bufPrint(&loose_buf, "{x}\n", .{&latest}));
    const dir = try repo.tmp.dir.openDir(io, ".git", .{});
    defer dir.close(io);
    const raw = try git.looseObject(a, io, dir, latest, 1024);
    defer a.free(raw);
    var parent_buf: [48]u8 = undefined;
    const parent = try std.fmt.bufPrint(&parent_buf, "\nparent {x}", .{&head});
    try t.expect(std.mem.indexOf(u8, git.payload(raw), parent) != null);
}
