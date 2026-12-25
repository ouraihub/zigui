const std = @import("std");
const markers = @import("../markers.zig");
const history = @import("history.zig");
const git = @import("../repository.zig");
const project = @import("../../root.zig");
const t = std.testing;
const io = t.io;
const a = t.allocator;
const Dir = std.Io.Dir;
const Oid = @import("autocode_project_contract").GitOid;

fn object(dir: Dir, kind: []const u8, body: []const u8) !Oid {
    const raw = try std.fmt.allocPrint(a, "{s} {d}\x00{s}", .{ kind, body.len, body });
    defer a.free(raw);
    return git.fixtureObject(dir, raw);
}

fn commit(dir: Dir, tree_id: Oid, parents: []const Oid, seconds: i64, title: []const u8) !Oid {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const tree_hex = std.fmt.bytesToHex(tree_id, .lower);
    try out.writer.print("tree {s}\n", .{&tree_hex});
    for (parents) |parent| {
        const hex = std.fmt.bytesToHex(parent, .lower);
        try out.writer.print("parent {s}\n", .{&hex});
    }
    try out.writer.print("author Test Author <test@example.test> {d} +0000\ncommitter T <t@example.test> {d} +0000\n\n{s}\n\nBody\n", .{ seconds, seconds, title });
    return object(dir, "commit", out.written());
}

fn tree(dir: Dir, text: []const u8) !Oid {
    const blob = try object(dir, "blob", text);
    const entry = "100644 file.txt\x00";
    var raw: [entry.len + 20]u8 = undefined;
    raw[0..entry.len].* = entry.*;
    raw[entry.len..].* = blob;
    return object(dir, "tree", &raw);
}

fn writeRef(dir: Dir, path: []const u8, oid: Oid) !void {
    try dir.createDirPath(io, Dir.path.dirname(path).?);
    const hex = std.fmt.bytesToHex(oid, .lower);
    try dir.writeFile(io, .{ .sub_path = path, .data = &hex });
}

fn modelFor(dir: Dir) !project.Model {
    var path: [Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &path);
    return project.Model.init(a, io, path[0..len], .{});
}

test "Git history orders branches and merges, honors loose refs, and marks missing ancestry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var model = try modelFor(dir);
    defer model.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    {
        var result = try history.scan(&model, &cancel);
        defer result.deinit();
        try t.expectEqual(.not_repository, result.status);
    }
    const empty_tree = try object(dir, "tree", "");
    const missing: Oid = @splat(0x55);
    const base = try commit(dir, empty_tree, &.{missing}, 500, "Older with a newer clock");
    const side = try commit(dir, empty_tree, &.{base}, 2, "Side");
    const main = try commit(dir, empty_tree, &.{ base, side }, 1, "Merge");
    try writeRef(dir, ".git/refs/heads/main", main);
    try writeRef(dir, ".git/refs/heads/nested/topic", side);
    try dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    const hex = std.fmt.bytesToHex(base, .lower);
    var buffer: [256]u8 = undefined;
    const packed_refs = try std.fmt.bufPrint(&buffer, "# pack-refs with: peeled sorted\n{s} refs/heads/main\n{s} refs/remotes/origin/trunk\n", .{ &hex, &hex });
    try dir.writeFile(io, .{ .sub_path = ".git/packed-refs", .data = packed_refs });
    try dir.createDirPath(io, ".git/refs/remotes/origin");
    try dir.writeFile(io, .{ .sub_path = ".git/refs/remotes/origin/HEAD", .data = "ref: refs/remotes/origin/trunk\n" });
    const gitdir = try history.openRepo(io, dir);
    defer gitdir.close(io);
    try t.expectEqual(@as(?Oid, base), try history.resolveDefaultBranch(a, io, gitdir, &cancel));
    try writeRef(dir, ".git/refs/remotes/upstream/trunk", side);
    try dir.writeFile(io, .{ .sub_path = ".git/refs/remotes/upstream/HEAD", .data = "ref: refs/remotes/upstream/trunk\n" });
    try t.expectEqual(@as(?Oid, side), try history.resolveDefaultBranch(a, io, gitdir, &cancel));

    var result = try history.scan(&model, &cancel);
    defer result.deinit();
    try t.expectEqual(.partial, result.status);
    try t.expectEqual(@as(?Oid, main), result.head);
    try t.expectEqual(@as(usize, 4), result.branches.len);
    try t.expectEqualStrings("main", result.branches[0].name);
    try t.expect(result.branches[0].current);
    try t.expectEqual(main, result.branches[0].oid);
    try t.expectEqual(@as(usize, 3), result.commits.len);
    try t.expectEqual(main, result.commits[0].oid);
    try t.expectEqual(side, result.commits[1].oid);
    try t.expectEqual(base, result.commits[2].oid);
    try t.expectEqualSlices(Oid, &.{ base, side }, result.commits[0].parents);
    try t.expectEqualStrings("Test Author", result.commits[0].author);
    try t.expectEqualStrings("Merge", result.commits[0].summary);
    try t.expectEqual(@as(i64, 500), result.commits[2].timestamp);
    try dir.deleteFile(io, ".git/refs/remotes/upstream/HEAD");
    try dir.deleteFile(io, ".git/refs/remotes/origin/HEAD");
    try t.expectEqual(@as(?Oid, main), try history.resolveDefaultBranch(a, io, gitdir, &cancel));
    try dir.writeFile(io, .{ .sub_path = ".git/refs/remotes/origin/HEAD", .data = "ref: refs/heads/main\n" });
    try t.expectError(error.Unsupported, history.resolveDefaultBranch(a, io, gitdir, &cancel));
    cancel.store(true, .release);
    try t.expectError(error.Canceled, history.scan(&model, &cancel));
}

test "Git default-branch gutter compares with the best shared commit, not either tip" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const older = try commit(dir, try tree(dir, "older\nkeep\nlast\n"), &.{}, 900, "Older");
    const base_tree = try tree(dir, "first\nkeep\nlast\n");
    const base = try commit(dir, base_tree, &.{older}, 500, "Base");
    // Main and topic touched unrelated lines. Both have a shorter path to the
    // older common commit, and timestamps do not reflect ancestry.
    const main = try commit(dir, try tree(dir, "default-only\nkeep\nlast\n"), &.{ older, base }, 2, "Default branch change");
    const intermediate = try commit(dir, base_tree, &.{base}, 3, "Topic intermediate");
    const current = "first\nkeep\ntopic-only\n";
    const head = try commit(dir, try tree(dir, current), &.{ older, intermediate }, 1, "Topic branch change");
    try writeRef(dir, ".git/refs/heads/main", main);
    try writeRef(dir, ".git/refs/heads/topic", head);
    try dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/topic\n" });
    const gitdir = try history.openRepo(io, dir);
    defer gitdir.close(io);
    const cancel: std.atomic.Value(bool) = .init(false);
    try t.expectEqual(@as(?Oid, base), try history.resolveDefaultMergeBase(a, io, gitdir, head, &cancel));
    try t.expectEqual(@as(?Oid, base), try history.resolveDefaultMergeBase(a, io, gitdir, base, &cancel));

    var model = try modelFor(dir);
    defer model.deinit();
    try model.configure(.{ .git_default_branch = true });
    const marks = try markers.read(&model, "file.txt", current, &cancel);
    defer a.free(marks);
    try t.expectEqualSlices(git.Mark, &.{.{ .line = 2, .kind = .modified }}, marks);
}

test "Git default-branch gutter refuses incomplete ancestry even with a known common commit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const tree_id = try tree(dir, "base\n");
    const base = try commit(dir, tree_id, &.{}, 1, "Common commit");
    const missing: Oid = @splat(0x56);
    const main = try commit(dir, tree_id, &.{ base, missing }, 2, "Unavailable second parent");
    const current = "edited on topic\n";
    const head = try commit(dir, try tree(dir, current), &.{base}, 3, "Topic change");
    try writeRef(dir, ".git/refs/heads/main", main);
    try writeRef(dir, ".git/HEAD", head);
    const gitdir = try history.openRepo(io, dir);
    defer gitdir.close(io);
    var cancel: std.atomic.Value(bool) = .init(false);
    try t.expectError(error.Unsupported, history.resolveDefaultMergeBase(a, io, gitdir, head, &cancel));

    var model = try modelFor(dir);
    defer model.deinit();
    try model.configure(.{ .git_default_branch = true });
    try t.expectError(error.Unsupported, markers.read(&model, "file.txt", current, &cancel));
    cancel.store(true, .release);
    try t.expectError(error.Canceled, history.resolveDefaultMergeBase(a, io, gitdir, head, &cancel));
}

test "Git default merge base distinguishes unrelated history from a criss-cross merge" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const tree_id = try object(dir, "tree", "");
    const left = try commit(dir, tree_id, &.{}, 1, "Left root");
    const right = try commit(dir, tree_id, &.{}, 2, "Right root");
    try writeRef(dir, ".git/refs/heads/main", left);
    const gitdir = try history.openRepo(io, dir);
    defer gitdir.close(io);
    try t.expectEqual(@as(?Oid, null), try history.resolveDefaultMergeBase(a, io, gitdir, right, null));

    const main = try commit(dir, tree_id, &.{ left, right }, 3, "Main merge");
    const head = try commit(dir, tree_id, &.{ right, left }, 4, "Topic merge");
    try writeRef(dir, ".git/refs/heads/main", main);
    try t.expectError(error.Unsupported, history.resolveDefaultMergeBase(a, io, gitdir, head, null));

    // All objects are present, but a shallow boundary changes the parent graph.
    const hex = std.fmt.bytesToHex(main, .lower);
    try dir.writeFile(io, .{ .sub_path = ".git/shallow", .data = &hex });
    try t.expectError(error.Unsupported, history.resolveDefaultMergeBase(a, io, gitdir, left, null));
}

test "Git blame attributes only the captured HEAD text and does not guess at ancestry boundaries" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var model = try modelFor(dir);
    defer model.deinit();
    const old_tree = try tree(dir, "first\nlast\n");
    const base = try commit(dir, old_tree, &.{}, 1, "Base");
    const current = "first\nnew\nlast\n";
    const new_tree = try tree(dir, current);
    const next = try commit(dir, new_tree, &.{base}, 2, "Insert a line");
    try writeRef(dir, ".git/HEAD", next);
    const gitdir = try history.openRepo(io, dir);
    defer gitdir.close(io);
    const bytes = (try history.readCommitFile(a, io, gitdir, next, "file.txt", null)).?;
    defer a.free(bytes);
    try t.expectEqualStrings(current, bytes);
    try t.expectEqual(@as(?[]u8, null), try history.readCommitFile(a, io, gitdir, next, "missing.txt", null));
    try t.expectError(error.Unsupported, history.readCommitFile(a, io, gitdir, next, "../file.txt", null));
    const malformed = try git.fixtureObject(dir, "blob 5\x00four");
    try t.expectError(error.Invalid, git.readTypedObject(a, io, gitdir, malformed, "blob", 128));
    try t.expectError(error.Invalid, git.readTypedObject(a, io, gitdir, next, "tree", 1024));

    var cancel: std.atomic.Value(bool) = .init(false);
    {
        var result = try history.blame(&model, "file.txt", current, &cancel);
        defer result.deinit();
        try t.expectEqual(.ready, result.status);
        try t.expectEqual(@as(?Oid, next), result.head);
        try t.expectEqual(project.editor_file.digest(current), result.digest);
        try t.expectEqualSlices(?usize, &.{ 1, 0, 1 }, result.lines);
        try t.expectEqual(next, result.commits[0].oid);
        try t.expectEqual(base, result.commits[1].oid);
    }
    {
        var result = try history.blame(&model, "file.txt", "dirty\n", &cancel);
        defer result.deinit();
        try t.expectEqual(.unsupported, result.status);
        try t.expectEqual(@as(usize, 0), result.lines.len);
    }
    const missing: Oid = @splat(0x56);
    const boundary = try commit(dir, new_tree, &.{missing}, 2, "Parent not loose");
    try writeRef(dir, ".git/HEAD", boundary);
    {
        var result = try history.blame(&model, "file.txt", current, &cancel);
        defer result.deinit();
        try t.expectEqual(.partial, result.status);
        try t.expectEqualSlices(?usize, &.{ null, null, null }, result.lines);
    }
    const merge = try commit(dir, new_tree, &.{ next, base }, 3, "Merge");
    try writeRef(dir, ".git/HEAD", merge);
    {
        var result = try history.blame(&model, "file.txt", current, &cancel);
        defer result.deinit();
        try t.expectEqual(.partial, result.status);
        try t.expectEqualSlices(?usize, &.{ null, null, null }, result.lines);
    }
    try model.configure(.{ .protected = &.{"file.txt"} });
    var hidden = try history.blame(&model, "file.txt", current, &cancel);
    defer hidden.deinit();
    try t.expectEqual(.unsupported, hidden.status);
    try t.expectEqualStrings("", hidden.path);
}

test "Git tracking counts exclusive merge ancestry and distinguishes gone from unknown" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var model = try modelFor(dir);
    defer model.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    const empty = try object(dir, "tree", "");
    const base = try commit(dir, empty, &.{}, 9, "Base");
    const side = try commit(dir, empty, &.{base}, 3, "Side");
    const local = try commit(dir, empty, &.{ base, side }, 2, "Local merge");
    const remote = try commit(dir, empty, &.{base}, 4, "Remote");
    try writeRef(dir, ".git/refs/heads/main", local);
    try writeRef(dir, ".git/refs/remotes/origin/custom/trunk", remote);
    try dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[remote \"origin\"]\nurl = ../remote.git\nfetch = +refs/heads/*:refs/remotes/origin/custom/*\n[branch \"main\"]\nremote = origin\nmerge = refs/heads/trunk\n" });
    {
        var snapshot = try history.scan(&model, &cancel);
        defer snapshot.deinit();
        const counts = snapshot.remote_plan.?.tracking.tracked;
        try t.expectEqual(@as(usize, 1), counts.behind);
        try t.expectEqualSlices(Oid, &.{ local, side }, counts.ahead);
    }
    try dir.deleteFile(io, ".git/refs/remotes/origin/custom/trunk");
    {
        var snapshot = try history.scan(&model, &cancel);
        defer snapshot.deinit();
        try t.expectEqual(.gone, std.meta.activeTag(snapshot.remote_plan.?.tracking));
    }
    try writeRef(dir, ".git/refs/remotes/origin/custom/trunk", @splat(0x55));
    {
        var snapshot = try history.scan(&model, &cancel);
        defer snapshot.deinit();
        try t.expectEqual(.unknown, std.meta.activeTag(snapshot.remote_plan.?.tracking));
    }
}
