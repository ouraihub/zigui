const std = @import("std");
const managed = @import("managed.zig");
const Spec = @import("spec.zig").Spec;
const testing = std.testing;
const io = testing.io;
const allocator = testing.allocator;
const Dir = std.Io.Dir;

const spec: Spec = .{ .id = "tool", .package = "@example/toolkit", .version = "1.2.3", .bin = "tool" };
const package_dir = "node_modules/@example/toolkit";
const bin_path = "tool/" ++ package_dir ++ "/dist/tool.js";
const manifest_path = "tool/" ++ package_dir ++ "/package.json";
const manifest = "{\"name\":\"@example/toolkit\",\"version\":\"1.2.3\",\"bin\":{\"tool\":\"./dist/tool.js\"}}";

fn write(dir: Dir, path: []const u8, bytes: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn fixture(dir: Dir, slot_name: []const u8) !void {
    try dir.createDir(io, slot_name, .default_dir);
    const slot = try dir.openDir(io, slot_name, .{});
    defer slot.close(io);
    try slot.createDirPath(io, package_dir ++ "/dist");
    try write(slot, package_dir ++ "/package.json", manifest);
    try write(slot, package_dir ++ "/dist/tool.js", "original");
}

fn expectOnly(dir: Dir, names: []const []const u8) !void {
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        var found = false;
        for (names) |name| {
            if (std.mem.eql(u8, name, entry.name)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
        count += 1;
    }
    try testing.expectEqual(names.len, count);
}

test "managed removal detaches only the confirmed slot" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try fixture(tmp.dir, spec.id);
    try fixture(tmp.dir, "sibling");
    const plan = try managed.prepare(arena.allocator(), io, tmp.dir, spec);
    const entry = (try managed.locate(allocator, io, tmp.dir, spec)).?;
    defer allocator.free(entry);
    try testing.expect(Dir.path.isAbsolute(plan.entry));
    try testing.expectEqualStrings(entry, plan.entry);
    try testing.expectEqualStrings("tool.js", Dir.path.basename(entry));

    try managed.remove(allocator, io, tmp.dir, spec, plan);
    try testing.expectEqual(@as(?[]u8, null), try managed.locate(allocator, io, tmp.dir, spec));
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, io, tmp.dir, spec, plan));
    try expectOnly(tmp.dir, &.{"sibling"});
    try tmp.dir.access(io, "sibling/" ++ package_dir ++ "/dist/tool.js", .{});
}

test "managed removal rejects changed bin, manifest, and same-content slot replacement" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try fixture(tmp.dir, spec.id);
    const plan = try managed.prepare(arena.allocator(), io, tmp.dir, spec);
    try write(tmp.dir, bin_path, "modified"); // Same length, different digest.
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, io, tmp.dir, spec, plan));
    try expectOnly(tmp.dir, &.{spec.id});

    const new_plan = try managed.prepare(arena.allocator(), io, tmp.dir, spec);
    try write(tmp.dir, manifest_path, manifest ++ "\n"); // Still a valid match.
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, io, tmp.dir, spec, new_plan));
    try expectOnly(tmp.dir, &.{spec.id});

    try write(tmp.dir, bin_path, "original");
    try write(tmp.dir, manifest_path, manifest);
    const original_plan = try managed.prepare(arena.allocator(), io, tmp.dir, spec);
    try tmp.dir.renamePreserve(spec.id, tmp.dir, "old", io);
    try fixture(tmp.dir, spec.id);
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, io, tmp.dir, spec, original_plan));
    try expectOnly(tmp.dir, &.{ spec.id, "old" });
}

test "managed removal restores a replacement that races the detach" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try fixture(tmp.dir, spec.id);
    try fixture(tmp.dir, "replacement");
    const plan = try managed.prepare(arena.allocator(), io, tmp.dir, spec);
    const Race = struct {
        fn rename(_: ?*anyopaque, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Dir.RenamePreserveError!void {
            if (std.mem.eql(u8, old_name, spec.id)) {
                try old_dir.renamePreserve(spec.id, old_dir, "original", io);
                try old_dir.renamePreserve("replacement", old_dir, spec.id, io);
            }
            try old_dir.renamePreserve(old_name, new_dir, new_name, io);
        }
    };
    var vtable = io.vtable.*;
    vtable.dirRenamePreserve = Race.rename;
    const racing_io: std.Io = .{ .vtable = &vtable, .userdata = io.userdata };
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, racing_io, tmp.dir, spec, plan));
    try expectOnly(tmp.dir, &.{ spec.id, "original" });
    try tmp.dir.access(io, bin_path, .{});
    try tmp.dir.access(io, "original/" ++ package_dir ++ "/dist/tool.js", .{});
}

test "managed removal ignores a forged entry path and cannot target another slot" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try fixture(tmp.dir, spec.id);
    try fixture(tmp.dir, "other");
    var other_spec = spec;
    other_spec.id = "other";
    const plan = try managed.prepare(arena.allocator(), io, tmp.dir, spec);
    const other = try managed.prepare(arena.allocator(), io, tmp.dir, other_spec);
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, io, tmp.dir, other_spec, plan));
    var forged = plan;
    forged.entry = other.entry;
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, io, tmp.dir, spec, forged));
    try expectOnly(tmp.dir, &.{ spec.id, "other" });
}

test "managed lookup and removal never traverse a linked slot" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try fixture(tmp.dir, spec.id);
    const plan = try managed.prepare(arena.allocator(), io, tmp.dir, spec);
    try tmp.dir.renamePreserve(spec.id, tmp.dir, "outside", io);
    tmp.dir.symLink(io, "outside", spec.id, .{ .is_directory = true }) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied, error.FileSystem => return error.SkipZigTest,
        else => |e| return e,
    };
    try testing.expectEqual(@as(?[]u8, null), try managed.locate(allocator, io, tmp.dir, spec));
    try testing.expectError(error.InstallationChanged, managed.remove(allocator, io, tmp.dir, spec, plan));
    try tmp.dir.access(io, "outside/" ++ package_dir ++ "/dist/tool.js", .{});
    try expectOnly(tmp.dir, &.{ spec.id, "outside" });
}

test "managed lookup checks the installed pin and install never replaces an occupied slot" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();

    try fixture(tmp.dir, spec.id);
    var wrong = spec;
    wrong.version = "9.9.9";
    try testing.expectEqual(@as(?[]u8, null), try managed.locate(allocator, io, tmp.dir, wrong));
    try testing.expectError(error.PackageVersionMismatch, managed.prepare(allocator, io, tmp.dir, wrong));
    try testing.expectError(error.AlreadyInstalled, managed.install(allocator, io, tmp.dir, spec, .bun, .{ .exe = "invalid" }, &env));
    try expectOnly(tmp.dir, &.{spec.id});
}

test "managed install cleans staging on rejected runner without touching siblings" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();

    try fixture(tmp.dir, "sibling");
    try testing.expectError(error.InvalidExecutable, managed.install(allocator, io, tmp.dir, spec, .npm, .{ .exe = "invalid" }, &env));
    try expectOnly(tmp.dir, &.{"sibling"});
}
