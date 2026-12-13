const std = @import("std");
const builtin = @import("builtin");
const project = @import("root.zig");
const t = std.testing;
const Dir = std.Io.Dir;
const Model = project.Model;

fn modelIn(dir: Dir) !Model {
    var path: [Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(t.io, &path);
    return Model.init(t.allocator, t.io, path[0..n], .{});
}

fn row(snapshot: project.Snapshot, path: []const u8) ?project.Entry {
    for (snapshot.items()) |entry| if (std.mem.eql(u8, entry.relative_path, path)) return entry;
    return null;
}

test "scan policy batches visit filtered entries and preserve the final snapshot" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for (0..128) |i| {
        var name: [32]u8 = undefined;
        try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.bufPrint(&name, "ignored-{d}.txt", .{i}), .data = "" });
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "visible.txt", .data = "preview" });
    var model = try modelIn(tmp.dir);
    defer model.deinit();
    try model.configure(.{ .exclusions = &.{"ignored-*.txt"} });
    const Consumer = struct {
        calls: usize = 0,
        found: bool = false,

        fn run(ptr: *anyopaque, active: *Model) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            if (self.calls != 2) return;
            const text = active.readPreview("visible.txt", 64) catch return;
            defer active.allocator.free(text);
            self.found = std.mem.eql(u8, "preview", text);
        }
    };
    var consumer: Consumer = .{};
    var snapshot = try model.scan(.{ .between_batches = .{ .context = &consumer, .run = Consumer.run } });
    defer snapshot.deinit();
    try t.expect(consumer.found);
    try t.expectEqual(@as(usize, 2), snapshot.items().len);
    try t.expectEqualStrings("visible.txt", snapshot.items()[1].relative_path);
}

test "scan policy bounds indexed depth; expansion and complete snapshots stay separate" {
    // On Windows the user's TEMP may itself belong to a Git worktree.
    const temp = if (builtin.os.tag == .windows)
        try t.environ.getAlloc(t.allocator, "PUBLIC")
    else
        try t.allocator.dupe(u8, "/tmp");
    defer t.allocator.free(temp);
    const base = try Dir.cwd().openDir(t.io, temp, .{});
    defer base.close(t.io);
    var random: [12]u8 = undefined;
    t.io.random(&random);
    var name_buffer: [24]u8 = undefined;
    const name = std.base64.url_safe_no_pad.Encoder.encode(&name_buffer, &random);
    try base.createDir(t.io, name, .default_dir);
    defer base.deleteTree(t.io, name) catch {};
    const temp_dir = try base.openDir(t.io, name, .{});
    defer temp_dir.close(t.io);
    const tmp = .{ .dir = temp_dir };
    try tmp.dir.createDirPath(t.io, "workspace/docs/one/two");
    try tmp.dir.createDirPath(t.io, "workspace/repo/deep/inside");
    try tmp.dir.createDirPath(t.io, "workspace/repo/.git");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace/docs/one/two/plain", .data = "plain" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "workspace/repo/deep/inside/full", .data = "git" });
    var workspace = try tmp.dir.openDir(t.io, "workspace", .{});
    defer workspace.close(t.io);
    var model = try modelIn(workspace);
    defer model.deinit();
    const options: project.ScanPolicy = .{ .depth = 1 };
    try model.configure(options);
    var initial = try model.scan(.{});
    defer initial.deinit();
    try t.expect(row(initial, "repo/deep/inside/full") != null);
    try t.expect(row(initial, "docs").?.lazy);
    try t.expect(row(initial, "docs/one") == null);
    var complete = try model.scan(.{ .complete = true });
    defer complete.deinit();
    try t.expect(row(complete, "docs/one/two/plain") != null);
    var unchanged = try model.scan(.{});
    defer unchanged.deinit();
    try t.expect(row(unchanged, "docs").?.lazy);
    var request = "docs".*;
    try model.expand(&request);
    @memset(&request, 'x');
    var expanded = try model.scan(.{});
    defer expanded.deinit();
    try t.expect(!row(expanded, "docs").?.lazy);
    try t.expect(row(expanded, "docs/one").?.lazy);
    try model.configure(.{});
    var unlimited = try model.scan(.{});
    defer unlimited.deinit();
    try t.expect(row(unlimited, "docs/one/two/plain") != null);
}

test "scan policy classifies ignorable rows and gives exclusion priority over inclusion" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(t.io, ".git/info");
    try dir.createDirPath(t.io, "generated/nested");
    try dir.createDirPath(t.io, "src");
    try dir.writeFile(t.io, .{ .sub_path = ".git/info/exclude", .data = "*.local\n" });
    try dir.writeFile(t.io, .{ .sub_path = ".gitignore", .data = "generated/\n*.tmp\n!keep.tmp\n!public.local\n" });
    try dir.writeFile(t.io, .{ .sub_path = "src/.gitignore", .data = "!fresh.tmp\n" });
    for ([_][]const u8{ "drop.tmp", "keep.tmp", "secret.local", "public.local", "src/fresh.tmp", "generated/nested/allow.env", "generated/nested/block.env", "generated/nested/hidden" }) |name|
        try dir.writeFile(t.io, .{ .sub_path = name, .data = "test" });
    var model = try modelIn(dir);
    defer model.deinit();
    var exclusion = "**/block.{env,txt}".*;
    try model.configure(.{ .exclusions = &.{&exclusion}, .inclusions = &.{"generated/nested/*.env"} });
    @memset(&exclusion, 'x');
    var snapshot = try model.scan(.{});
    defer snapshot.deinit();
    try t.expect(row(snapshot, "drop.tmp").?.ignored);
    try t.expect(row(snapshot, "secret.local").?.ignored);
    try t.expect(!row(snapshot, "public.local").?.ignored);
    try t.expect(!row(snapshot, "keep.tmp").?.ignored);
    try t.expect(!row(snapshot, "src/fresh.tmp").?.ignored);
    try t.expect(!row(snapshot, "generated").?.lazy);
    try t.expect(!row(snapshot, "generated/nested/allow.env").?.ignored);
    try t.expect(row(snapshot, "generated/nested/hidden").?.ignored);
    try t.expect(row(snapshot, "generated/nested/block.env") == null);
    try t.expectError(error.NotFile, model.readPreview("generated/nested/block.env", 16));

    var nested = try dir.openDir(t.io, "generated/nested", .{});
    defer nested.close(t.io);
    var inside = try modelIn(nested);
    defer inside.deinit();
    var inherited = try inside.scan(.{});
    defer inherited.deinit();
    try t.expect(inherited.items()[0].ignored);
    try t.expect(row(inherited, "allow.env").?.ignored);
}

test "scan policy detects repeated directory identities only on the current branch" {
    const root: project.Ancestor = .{ .inode = 1 };
    const child: project.Ancestor = .{ .inode = 2, .parent = &root };
    try t.expect(child.contains(1));
    try t.expect(child.contains(2));
    try t.expect(!child.contains(3));
    try t.expect(!root.contains(2));
}

test "scan policy protects descendants but not similarly named siblings without links" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "real/Private");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "real/Private/藏.txt", .data = "private" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "real/Private.txt", .data = "public" });
    var model = try modelIn(tmp.dir);
    defer model.deinit();
    try model.configure(.{ .protected = &.{private_dir} });
    try t.expectError(error.NotFile, model.readBinaryPreview("real/Private/藏.txt", 64));
    const text = try model.readPreview("real/Private.txt", 64);
    defer t.allocator.free(text);
    try t.expectEqualStrings("public", text);
    try t.expectError(error.InvalidRelativePath, model.readPreview("real/../outside", 64));
}

const private_dir = if (builtin.os.tag == .windows) "real/private" else "real/Private";

test "[integration] scan policy enforces root boundaries and physical privacy through links" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(t.io, "workspace/real/Private");
    try dir.createDirPath(t.io, "workspace/.git");
    try dir.createDirPath(t.io, "external");
    try dir.writeFile(t.io, .{ .sub_path = "workspace/real/public.txt", .data = "public" });
    try dir.writeFile(t.io, .{ .sub_path = "workspace/real/Private/藏.txt", .data = "private" });
    try dir.writeFile(t.io, .{ .sub_path = "external/file", .data = "external" });
    var workspace = try dir.openDir(t.io, "workspace", .{});
    defer workspace.close(t.io);
    const link = @import("test_policy").link;
    try link("project scan", workspace, "real", "alias", .directory);
    try link("project scan", workspace, "../external", "outside", .directory);
    try link("project scan", workspace, "..", "real/cycle", .directory);
    try link("project scan", workspace, "loop-b", "loop-a", .directory);
    try link("project scan", workspace, "loop-a", "loop-b", .directory);
    try link("project scan", workspace, "real/public.txt", "file-link", .file);
    var model = try modelIn(workspace);
    defer model.deinit();
    try t.expectError(error.NotFile, model.readPreview("alias/public.txt", 32));
    try model.configure(.{ .protected = &.{private_dir} });
    var snapshot = try model.scan(.{ .complete = true });
    defer snapshot.deinit();
    try t.expect(row(snapshot, "alias").?.lazy);
    try t.expect(row(snapshot, "alias").?.linked);
    try t.expect(row(snapshot, "alias/public.txt") == null);
    try t.expect(row(snapshot, "outside") == null);
    try t.expect(row(snapshot, "real/cycle") == null);
    try t.expect(row(snapshot, "loop-a") == null);
    try t.expect(row(snapshot, "file-link") == null);
    try model.expand("alias");
    var expanded = try model.scan(.{});
    defer expanded.deinit();
    try t.expect(row(expanded, "alias/public.txt").?.linked);
    const preview = try model.readCheckedPreview("alias/public.txt", 16, true);
    defer t.allocator.free(preview.bytes);
    try t.expect(preview.linked);
    try t.expectEqualStrings("public", preview.bytes);
    try t.expectError(error.NotFile, model.readBinaryPreview("alias/Private/藏.txt", 64));
    try t.expectError(error.ReadFailed, model.readPreview("outside/file", 64));
    try t.expectError(error.FileNotFound, model.readPreview("alias/missing.txt", 64));
    try t.expectError(error.NotFile, model.readPreview("file-link", 64));

    try model.configure(.{ .symlinks = .always });
    try link("project scan", workspace, "real", "another-alias", .directory);
    var always = try model.scan(.{});
    defer always.deinit();
    try t.expect(row(always, "another-alias/public.txt").?.linked);
}
