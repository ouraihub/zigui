//! EXT06 inventory: staged installs, rollback, locking, tampering and EXT01 migration.
const std = @import("std");
const registry = @import("registry.zig");
const package = @import("package.zig");
const t = std.testing;
const gpa = t.allocator;
const io = t.io;
const Dir = std.Io.Dir;
const theme = "{\"themes\":[{\"name\":\"Moon\",\"appearance\":\"dark\",\"style\":{}}]}";

fn accept(_: std.mem.Allocator, _: []const package.Package) registry.CheckError!void {}

fn reject(_: std.mem.Allocator, packs: []const package.Package) registry.CheckError!void {
    if (packs.len > 1) return error.ThemeConflict;
}

fn makeSource(dir: Dir, id: []const u8, version: []const u8) !void {
    const manifest = try std.fmt.allocPrint(gpa,
        \\id = "{s}"
        \\name = "Pack {s}"
        \\version = "{s}"
        \\schema_version = 1
        \\themes = ["themes/main.json"]
        \\
    , .{ id, id, version });
    defer gpa.free(manifest);
    try dir.createDirPath(io, "themes");
    try dir.writeFile(io, .{ .sub_path = "extension.toml", .data = manifest });
    try dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "MIT\n" });
    try dir.writeFile(io, .{ .sub_path = "themes/main.json", .data = theme });
    // Undeclared files are never copied.
    try dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not copied" });
}

fn pathOf(dir: Dir, buffer: []u8) ![]const u8 {
    return buffer[0..try dir.realPath(io, buffer)];
}

fn snapshot(arena: *std.heap.ArenaAllocator, config: Dir) ![]const registry.Installed {
    return registry.snapshot(arena.allocator(), io, config);
}

test "installs a verified copy, replaces explicitly, and rolls back rejected changes" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var config = t.tmpDir(.{});
    defer config.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = try pathOf(source.dir, &buffer);
    try makeSource(source.dir, "alpha", "1.0.0");
    try registry.change(gpa, io, config.dir, .{ .install = .{ .path = path } }, accept);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var items = try snapshot(&arena, config.dir);
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expectEqualStrings("alpha", items[0].entry.id);
    try t.expectEqualStrings(theme, items[0].pack.?.themes()[0].bytes);
    try t.expectError(error.FileNotFound, config.dir.statFile(io, "extensions/installed/alpha/notes.txt", .{}));

    const install: registry.Action = .{ .install = .{ .path = path } };
    try t.expectError(error.AlreadyInstalled, registry.change(gpa, io, config.dir, install, accept));
    try makeSource(source.dir, "alpha", "2.0.0");
    const replace: registry.Action = .{ .install = .{ .path = path, .replace = true } };
    try registry.change(gpa, io, config.dir, replace, accept);
    items = try snapshot(&arena, config.dir);
    try t.expectEqualStrings("2.0.0", items[0].entry.version);

    // A consumer rejection publishes nothing and leaves no staged or backup copy.
    try makeSource(source.dir, "beta", "1.0.0");
    try t.expectError(error.ThemeConflict, registry.change(gpa, io, config.dir, install, reject));
    items = try snapshot(&arena, config.dir);
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expectError(error.FileNotFound, config.dir.statFile(io, "extensions/installed/beta", .{}));

    try registry.change(gpa, io, config.dir, .{ .disable = "alpha" }, accept);
    items = try snapshot(&arena, config.dir);
    try t.expect(!items[0].entry.enabled and items[0].pack == null);
    try registry.change(gpa, io, config.dir, .{ .install = .{ .path = path } }, reject);
    try t.expectError(error.ThemeConflict, registry.change(gpa, io, config.dir, .{ .enable = "alpha" }, reject));
    try registry.change(gpa, io, config.dir, .{ .uninstall = "alpha" }, accept);
    items = try snapshot(&arena, config.dir);
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expectEqualStrings("beta", items[0].entry.id);
    try t.expectError(error.FileNotFound, config.dir.statFile(io, "extensions/installed/alpha", .{}));
    try t.expectError(error.NotInstalled, registry.change(gpa, io, config.dir, .{ .enable = "alpha" }, accept));
}

test "a held lock reports Busy, and a tampered copy fails only its entry" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var config = t.tmpDir(.{});
    defer config.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    try makeSource(source.dir, "alpha", "1.0.0");
    const path = try pathOf(source.dir, &buffer);
    try registry.change(gpa, io, config.dir, .{ .install = .{ .path = path, .dev = true } }, accept);

    const lock = try config.dir.openFile(io, "extensions/index.lock", .{ .mode = .read_write });
    defer lock.close(io);
    try t.expect(try lock.tryLock(io, .exclusive));
    try t.expectError(error.Busy, registry.change(gpa, io, config.dir, .{ .disable = "alpha" }, accept));
    lock.unlock(io);

    try config.dir.writeFile(io, .{ .sub_path = "extensions/installed/alpha/themes/main.json", .data = "{}" });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const items = try snapshot(&arena, config.dir);
    try t.expect(items[0].pack == null and items[0].failure != null);
    // A dev extension is re-read from its source, which repairs the copy.
    try registry.change(gpa, io, config.dir, .{ .reinstall = "alpha" }, accept);
    try t.expect((try snapshot(&arena, config.dir))[0].pack != null);
}

test "an EXT01 registry is read in place, then migrated by the first change" {
    var config = t.tmpDir(.{});
    defer config.cleanup();
    const legacy =
        \\[{"id":"offline","name":"Offline","version":"1.0.0","enabled":false,
        \\"license":"MIT\n","files":["{\"themes\":[]}","{\"themes\":[{\"name\":\"B\"}]}"]}]
    ;
    try config.dir.writeFile(io, .{ .sub_path = ".autocode-theme-packs.json", .data = legacy });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var items = try snapshot(&arena, config.dir);
    try t.expectEqual(@as(usize, 1), items.len);
    try t.expect(!items[0].entry.enabled);
    try t.expectError(error.FileNotFound, config.dir.statFile(io, "extensions", .{}));

    try registry.change(gpa, io, config.dir, .{ .enable = "offline" }, accept);
    try t.expectError(error.FileNotFound, config.dir.statFile(io, ".autocode-theme-packs.json", .{}));
    items = try snapshot(&arena, config.dir);
    const themes = items[0].pack.?.themes();
    try t.expectEqual(@as(usize, 2), themes.len);
    try t.expectEqualStrings("{\"themes\":[{\"name\":\"B\"}]}", themes[1].bytes);
    try t.expectEqualStrings("MIT\n", items[0].pack.?.files[1].bytes);
}
