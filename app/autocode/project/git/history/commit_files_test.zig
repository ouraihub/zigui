const std = @import("std");
const git = @import("../repository.zig");
const project = @import("../../root.zig");
const scan = @import("commit_files.zig").scan;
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

/// Entries must be given in Git's canonical order.
fn treeOf(dir: Dir, entries: []const struct { []const u8, []const u8, Oid }) !Oid {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    for (entries) |e| {
        try body.print(a, "{s} {s}\x00", .{ e[0], e[1] });
        try body.appendSlice(a, &e[2]);
    }
    return object(dir, "tree", body.items);
}

fn commit(dir: Dir, tree_id: Oid, parent: ?Oid, title: []const u8) !Oid {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.print(a, "tree {s}\n", .{&std.fmt.bytesToHex(tree_id, .lower)});
    if (parent) |p| try out.print(a, "parent {s}\n", .{&std.fmt.bytesToHex(p, .lower)});
    try out.print(a, "author A <a@example.test> 1 +0000\ncommitter A <a@example.test> 1 +0000\n\n{s}\n", .{title});
    return object(dir, "commit", out.items);
}

test "Git commit files compare against the first parent, recurse, hide private paths and fail closed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const same = try object(dir, "blob", "same\n");
    const old = try object(dir, "blob", "old\n");
    const new = try object(dir, "blob", "new\n");
    const gone = try object(dir, "blob", "gone\n");
    const binary = try object(dir, "blob", "\x00\x01");
    const old_sub = try treeOf(dir, &.{.{ "100644", "deep.txt", old }});
    const new_sub = try treeOf(dir, &.{ .{ "100644", "deep.txt", new }, .{ "100644", "image.bin", binary } });
    const base_tree = try treeOf(dir, &.{
        .{ "100644", "gone.txt", gone },
        .{ "100644", "keep.txt", same },
        .{ "100644", "secret.env", old },
        .{ "40000", "src", old_sub },
    });
    const head_tree = try treeOf(dir, &.{
        .{ "100644", "added.txt", new },
        .{ "100644", "keep.txt", same },
        .{ "100644", "secret.env", new },
        .{ "40000", "src", new_sub },
    });
    const root = try commit(dir, base_tree, null, "Root");
    const head = try commit(dir, head_tree, root, "Change");

    var model = try project.Model.init(a, io, blk: {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        break :blk buffer[0..try dir.realPath(io, &buffer)];
    }, .{});
    defer model.deinit();
    try model.configure(.{ .protected = &.{"*.env"} });
    var cancel: std.atomic.Value(bool) = .init(false);

    var result = try scan(&model, head, &cancel);
    defer result.deinit();
    try t.expectEqual(.ready, result.status);
    try t.expect(!result.limited);
    const expected = [_]struct { []const u8, @TypeOf(result.files[0].status) }{
        .{ "added.txt", .added },
        .{ "gone.txt", .deleted },
        .{ "src/deep.txt", .modified },
        .{ "src/image.bin", .added },
    };
    try t.expectEqual(expected.len, result.files.len);
    for (expected, result.files) |want, got| {
        try t.expectEqualStrings(want[0], got.path);
        try t.expectEqual(want[1], got.status);
    }
    try t.expectEqualStrings("old\n", result.files[2].diff.?.before);
    try t.expectEqualStrings("new\n", result.files[2].diff.?.after);
    try t.expectEqualStrings("", result.files[0].diff.?.before);
    try t.expectEqual(@as(?@TypeOf(result.files[3].diff.?), null), result.files[3].diff);

    // A root commit lists every file as added.
    var first = try scan(&model, root, &cancel);
    defer first.deinit();
    try t.expectEqual(@as(usize, 3), first.files.len);
    for (first.files) |file| try t.expectEqual(.added, file.status);

    var missing = try scan(&model, @splat(0x44), &cancel);
    defer missing.deinit();
    try t.expect(missing.status != .ready and missing.files.len == 0);

    cancel.store(true, .release);
    try t.expectError(error.Canceled, scan(&model, head, &cancel));
}
