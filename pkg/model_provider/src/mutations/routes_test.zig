const std = @import("std");
const provider = @import("../root.zig");
const t = std.testing;
const fixtures = @import("../test_helpers.zig");
const primary = fixtures.primary;
const backup = fixtures.backup;
const last = fixtures.last;
const expectModels = fixtures.expectModels;

test "route names persist across reload and follow inline URL edits" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const legacy_v2 =
        \\{"version":2,"revision":4,"next_id":5,"next_key_id":1,"providers":[
        \\  {"id":4,"name":"Custom","lines":["https://api.example.test/v1"],"models":["m"]}
        \\]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data = legacy_v2 });
    var initial = try provider.load(a, t.io, tmp.dir);
    defer initial.deinit();
    try t.expectEqualStrings("", last(initial).lineName(0));
    const id = last(initial).id;

    var named = try provider.mutateAtRevision(a, t.io, tmp.dir, initial.revision, .{ .save_line = .{
        .id = id,
        .index = 0,
        .name = "主线路",
        .url = primary,
    } });
    defer named.deinit();
    var added = try provider.mutateAtRevision(a, t.io, tmp.dir, named.revision, .{ .save_line = .{
        .id = id,
        .index = null,
        .name = "Backup",
        .url = backup,
    } });
    defer added.deinit();
    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    try t.expectEqual(added.revision, reopened.revision);
    try expectLines(&.{ primary, backup }, &.{ "主线路", "Backup" }, last(reopened));

    const updated_primary = "https://api.example.test/gateway";
    var inline_edit = try provider.mutateAtRevision(a, t.io, tmp.dir, reopened.revision, .{ .save_line = .{
        .id = id,
        .index = 0,
        .url = updated_primary,
    } });
    defer inline_edit.deinit();
    try expectLines(&.{ updated_primary, backup }, &.{ "主线路", "Backup" }, last(inline_edit));

    var cleared = try provider.mutateAtRevision(a, t.io, tmp.dir, inline_edit.revision, .{ .save_line = .{
        .id = id,
        .index = 1,
        .name = "",
        .url = backup,
    } });
    defer cleared.deinit();
    var reloaded = try provider.load(a, t.io, tmp.dir);
    defer reloaded.deinit();
    try t.expectEqual(cleared.revision, reloaded.revision);
    try expectLines(&.{ updated_primary, backup }, &.{ "主线路", "" }, last(reloaded));
    try expectModels(&.{"m"}, last(reloaded));
}

test "bulk provider edits keep route names only for unchanged URLs" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var created = try provider.mutate(a, t.io, tmp.dir, .{ .add = .{ .name = "Custom", .lines = &.{} } });
    defer created.deinit();
    const id = last(created).id;
    for ([_][]const u8{ primary, backup }, [_][]const u8{ "Main", "Backup" }) |url, name| {
        var saved = try provider.mutate(a, t.io, tmp.dir, .{ .save_line = .{ .id = id, .index = null, .name = name, .url = url } });
        saved.deinit();
    }

    var renamed = try provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = id,
        .draft = .{ .name = "Renamed", .lines = &.{ primary, backup } },
    } });
    defer renamed.deinit();
    try expectLines(&.{ primary, backup }, &.{ "Main", "Backup" }, last(renamed));
    var reordered = try provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = id,
        .draft = .{ .name = "Renamed", .lines = &.{ backup, primary } },
    } });
    defer reordered.deinit();
    try expectLines(&.{ backup, primary }, &.{ "Backup", "Main" }, last(reordered));

    const replacement = "https://backup.example.test/replacement";
    var replaced = try provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = id,
        .draft = .{ .name = "Renamed", .lines = &.{ primary, replacement } },
    } });
    defer replaced.deinit();
    try expectLines(&.{ primary, replacement }, &.{ "Main", "" }, last(replaced));
    var readded = try provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = id,
        .draft = .{ .name = "Renamed", .lines = &.{ backup, primary } },
    } });
    defer readded.deinit();
    try expectLines(&.{ backup, primary }, &.{ "", "Main" }, last(readded));
}

test "route removal targets one row and cannot remove a final route without keys" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var created = try provider.mutate(a, t.io, tmp.dir, .{ .add = .{ .name = "Custom", .lines = &.{} } });
    defer created.deinit();
    const id = last(created).id;
    const third = "https://third.example.test/v1";
    for ([_][]const u8{ primary, backup, third }, [_][]const u8{ "Main", "Spare", "Spare" }) |url, name| {
        var saved = try provider.mutate(a, t.io, tmp.dir, .{ .save_line = .{ .id = id, .index = null, .name = name, .url = url } });
        saved.deinit();
    }

    var removed = try provider.mutate(a, t.io, tmp.dir, .{ .remove_line = .{ .id = id, .index = 1 } });
    defer removed.deinit();
    try expectLines(&.{ primary, third }, &.{ "Main", "Spare" }, last(removed));
    try t.expectError(error.StaleRevision, provider.mutateAtRevision(a, t.io, tmp.dir, removed.revision - 1, .{
        .remove_line = .{ .id = id, .index = 1 },
    }));
    try t.expectError(error.ProviderLineNotFound, provider.mutate(a, t.io, tmp.dir, .{ .remove_line = .{ .id = id, .index = 2 } }));

    var remaining = try provider.mutateAtRevision(a, t.io, tmp.dir, removed.revision, .{ .remove_line = .{ .id = id, .index = 0 } });
    defer remaining.deinit();
    try t.expect(!last(remaining).enabled);
    try t.expectEqual(@as(usize, 0), last(remaining).keys.len);
    try t.expectError(error.CannotRemoveLastProviderLine, provider.mutate(a, t.io, tmp.dir, .{ .remove_line = .{ .id = id, .index = 0 } }));
    try t.expectError(error.CannotRemoveLastProviderLine, provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = id,
        .draft = .{ .name = "Custom", .lines = &.{} },
    } }));
    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    try t.expectEqual(remaining.revision, reopened.revision);
    try expectLines(&.{third}, &.{"Spare"}, last(reopened));
}

test "route saves reject invalid names, URLs and new credential origins atomically" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // A disabled key still guards its origin, and reading this fixture need not unseal it.
    const config =
        \\{"version":2,"revision":1,"next_id":5,"next_key_id":2,"providers":[
        \\  {"id":4,"name":"Custom","lines":["https://api.example.test/v1"],
        \\   "keys":[{"id":1,"label":"","enabled":false,"ciphertext":"AQID"}]}
        \\]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data = config });
    const id = 4;
    const long_name: [provider.max_line_name_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ &long_name, "a\nb", "a\x00b", "\xff", "a\u{85}b", "a\u{2028}b", "a\u{2029}b" }) |name| {
        try t.expectError(error.InvalidProviderLineName, provider.mutate(a, t.io, tmp.dir, .{ .save_line = .{
            .id = id,
            .index = 0,
            .name = name,
            .url = primary,
        } }));
    }
    const cases = [_]struct { ?usize, []const u8, anyerror }{
        .{ 1, primary, error.ProviderLineNotFound },
        .{ null, primary ++ "/", error.DuplicateProviderLine },
        .{ null, backup, error.ClearKeyBeforeChangingLines },
        .{ 0, "https://api.example.test:444/v1", error.ClearKeyBeforeChangingLines },
        .{ null, "https://username:secret@api.example.test/v1", error.InvalidProviderUrl },
        .{ 0, "http://api.example.test/v1", error.ProviderHttpsRequired },
    };
    for (cases) |case| {
        try t.expectError(case[2], provider.mutate(a, t.io, tmp.dir, .{ .save_line = .{
            .id = id,
            .index = case[0],
            .name = "Uncommitted",
            .url = case[1],
        } }));
    }
    var buffer: [4096]u8 = undefined;
    try t.expectEqualStrings(config, try tmp.dir.readFile(t.io, "model-providers.json", &buffer));

    const at_limit: [provider.max_line_name_bytes]u8 = @splat('x');
    const same_origin = "https://API.EXAMPLE.TEST:443/gateway";
    var updated = try provider.mutateAtRevision(a, t.io, tmp.dir, 1, .{ .save_line = .{
        .id = id,
        .index = 0,
        .name = &at_limit,
        .url = same_origin,
    } });
    defer updated.deinit();
    try expectLines(&.{same_origin}, &.{&at_limit}, last(updated));

    var added = try provider.mutateAtRevision(a, t.io, tmp.dir, updated.revision, .{ .save_line = .{
        .id = id,
        .index = null,
        .url = primary,
    } });
    defer added.deinit();
    var removed = try provider.mutateAtRevision(a, t.io, tmp.dir, added.revision, .{ .remove_line = .{ .id = id, .index = 1 } });
    defer removed.deinit();
    try expectLines(&.{same_origin}, &.{&at_limit}, last(removed));
    try t.expectEqualDeep(last(updated).keys, last(removed).keys);
    try t.expectEqualStrings("AQID", last(updated).keys[0].ciphertext);
}

test "appending respects route capacity without blocking existing row edits" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const urls = comptime blk: {
        var urls: [provider.max_lines][]const u8 = undefined;
        for (&urls, 0..) |*url, i| url.* = std.fmt.comptimePrint("{s}/{d}", .{ primary, i });
        break :blk urls;
    };
    var full = try provider.mutate(a, t.io, tmp.dir, .{ .add = .{ .name = "Custom", .lines = &urls } });
    defer full.deinit();
    const id = last(full).id;
    try t.expectError(error.InvalidProviderLines, provider.mutate(a, t.io, tmp.dir, .{ .save_line = .{
        .id = id,
        .index = null,
        .url = backup,
    } }));
    var edited = try provider.mutateAtRevision(a, t.io, tmp.dir, full.revision, .{ .save_line = .{
        .id = id,
        .index = urls.len - 1,
        .name = "Backup",
        .url = backup,
    } });
    defer edited.deinit();
    const item = last(edited);
    try t.expectEqual(urls.len, item.lines.len);
    for (urls[0 .. urls.len - 1], item.lines[0 .. urls.len - 1]) |expected, actual| {
        try t.expectEqualStrings(expected, actual);
    }
    try t.expectEqualStrings(backup, item.lines[urls.len - 1]);
    try t.expectEqualStrings("Backup", item.lineName(urls.len - 1));
}

test "v2 checks stored route names and rejects names detached from URLs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const prefix =
        \\{"version":2,"revision":1,"next_id":4,"next_key_id":1,"providers":[
        \\  {"id":1,"name":"Custom","lines":["https://api.example.test/v1"],"line_names":{
    ;
    const cases = [_]struct { []const u8, anyerror }{
        .{ "\"" ++ primary ++ "\":\"bad\\nname\"", error.InvalidProviderLineName },
        .{ "\"" ++ backup ++ "\":\"Other\"", error.InvalidProviderConfig },
    };
    for (cases) |case| {
        const json = try std.mem.concat(t.allocator, u8, &.{ prefix, case[0], "}}]}" });
        defer t.allocator.free(json);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data = json });
        try t.expectError(case[1], provider.load(t.allocator, t.io, tmp.dir));
    }
}

fn expectLines(urls: []const []const u8, names: []const []const u8, item: provider.Provider) !void {
    try t.expectEqual(urls.len, item.lines.len);
    for (urls, names, item.lines, 0..) |url, name, actual, i| {
        try t.expectEqualStrings(url, actual);
        try t.expectEqualStrings(name, item.lineName(i));
    }
    try t.expectEqualStrings("", item.lineName(urls.len));
}
