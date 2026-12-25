const std = @import("std");
const provider = @import("../root.zig");
const t = std.testing;
const fixtures = @import("../test_helpers.zig");
const primary = fixtures.primary;
const backup = fixtures.backup;
const last = fixtures.last;

test "preset labels and endpoints mirror Rust; missing inventory seeds disabled templates" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var snapshot = try provider.load(t.allocator, t.io, tmp.dir);
    defer snapshot.deinit();
    try t.expectEqual(@as(u64, 0), snapshot.revision);
    try t.expectEqual(@as(usize, 3), snapshot.providers.len);
    const expected = [_][4][]const u8{
        .{ "qiniu", "七牛云", "https://api.qnaigc.com", "https://s.qiniu.com/BfyeU3" },
        .{ "siliconflow", "硅基流动", "https://api.siliconflow.cn/v1", "https://cloud.siliconflow.cn/i/ieP7r6Bx" },
        .{ "fenno", "Fenno", "https://api.fenno.ai/v1", "https://api.fenno.ai/s/vWbM" },
    };
    for (snapshot.providers, expected) |item, fields| {
        const preset = provider.preset(item.id).?;
        try t.expectEqualStrings(fields[0], preset.slug);
        try t.expectEqualStrings(fields[1], item.name);
        try t.expectEqualStrings(fields[2], item.lines[0]);
        try t.expectEqualStrings(fields[3], preset.api_key_url);
        try t.expect(!item.enabled);
        try t.expectEqual(@as(usize, 0), item.keys.len);
        try t.expectEqual(@as(usize, 0), item.models.len);
    }
}

test "inventory revisions preserve models and survive reopening; invalid mutations do not write" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var created = try provider.mutateAtRevision(a, t.io, tmp.dir, 0, .{ .add = .{ .name = "Custom", .lines = &.{} } });
    defer created.deinit();
    const id = last(created).id;
    try t.expectError(error.InvalidProviderLines, provider.mutate(a, t.io, tmp.dir, .{ .set_enabled = .{ .id = id, .enabled = true } }));
    var manually_populated = try provider.mutate(a, t.io, tmp.dir, .{ .set_models = .{ .id = id, .models = &.{ "a", "b" } } });
    defer manually_populated.deinit();
    try t.expectError(error.StaleRevision, provider.mutateAtRevision(a, t.io, tmp.dir, created.revision, .{ .remove = id }));
    try t.expectError(error.ProviderHttpsRequired, provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = id,
        .draft = .{ .name = "Insecure", .lines = &.{"http://example.test/v1"} },
    } }));
    var edited = try provider.mutateAtRevision(a, t.io, tmp.dir, manually_populated.revision, .{ .edit = .{
        .id = id,
        .draft = .{ .name = "Renamed", .lines = &.{ primary, backup } },
    } });
    defer edited.deinit();
    var loaded = try provider.load(a, t.io, tmp.dir);
    defer loaded.deinit();
    try t.expectEqual(manually_populated.revision + 1, loaded.revision);
    try t.expectEqual(edited.revision, loaded.revision);
    const stored = last(loaded);
    try t.expectEqualStrings("Renamed", stored.name);
    try t.expectEqualStrings(primary, stored.lines[0]);
    try t.expectEqualStrings(backup, stored.lines[1]);
    try t.expectEqualStrings("a", stored.models[0]);
    try t.expectEqualStrings("b", stored.models[1]);
    try t.expectError(error.DuplicateModelId, provider.mutate(a, t.io, tmp.dir, .{ .set_models = .{ .id = id, .models = &.{ "a", "a" } } }));
    var removed = try provider.mutate(a, t.io, tmp.dir, .{ .remove = 1 });
    defer removed.deinit();
    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    for (reopened.providers) |item| try t.expect(item.id != 1);
}

test "both mutation entry points respect the same exclusive inventory lock" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var seeded = try provider.mutate(a, t.io, tmp.dir, .{ .add = .{ .name = "Custom", .lines = &.{} } });
    defer seeded.deinit();
    const change: provider.Mutation = .{ .remove = last(seeded).id };

    {
        const lock = try tmp.dir.createFile(t.io, "providers.lock", .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .resolve_beneath = true,
        });
        defer lock.close(t.io);
        try t.expectError(error.WouldBlock, provider.mutate(a, t.io, tmp.dir, change));
        try t.expectError(error.WouldBlock, provider.mutateAtRevision(a, t.io, tmp.dir, seeded.revision, change));
        var unchanged = try provider.load(a, t.io, tmp.dir);
        defer unchanged.deinit();
        try t.expectEqual(seeded.revision, unchanged.revision);
        try t.expectEqual(last(seeded).id, last(unchanged).id);
    }

    var committed = try provider.mutateAtRevision(a, t.io, tmp.dir, seeded.revision, change);
    defer committed.deinit();
    try t.expectEqual(seeded.revision + 1, committed.revision);
    try t.expectEqual(seeded.providers.len - 1, committed.providers.len);
    try t.expectError(error.StaleRevision, provider.mutateAtRevision(a, t.io, tmp.dir, seeded.revision, change));
}

test "revision exhaustion leaves the stored inventory untouched" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const saturated =
        \\{"version":2,"revision":18446744073709551615,"next_id":4,"next_key_id":1,"providers":[]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "providers.json", .data = saturated });
    const change: provider.Mutation = .{ .add = .{ .name = "Uncommitted", .lines = &.{} } };
    try t.expectError(error.ProviderRevisionLimit, provider.mutateAtRevision(a, t.io, tmp.dir, std.math.maxInt(u64), change));
    var buffer: [4096]u8 = undefined;
    try t.expectEqualStrings(saturated, try tmp.dir.readFile(t.io, "providers.json", &buffer));
}

test "v1 migrates a sealed key without writing until a valid mutation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Inventory reads need not unseal the stored blob; a base64 fixture is portable.
    const legacy =
        \\{"revision":7,"next_id":8,"providers":[
        \\  {"id":5,"name":"Legacy","enabled":true,"lines":["https://api.example.test/v1"],"models":["m"],"key":"AQID"},
        \\  {"id":6,"name":"Empty","lines":[],"key":""}
        \\],"version":1}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "providers.json", .data = legacy });
    var migrated = try provider.load(t.allocator, t.io, tmp.dir);
    defer migrated.deinit();
    try t.expectEqual(@as(u64, 7), migrated.revision);
    try t.expectEqual(@as(usize, 2), migrated.providers.len);
    const item = migrated.providers[0];
    try t.expectEqual(@as(u32, 5), item.id);
    try t.expectEqualStrings("Legacy", item.name);
    try t.expect(item.enabled);
    try t.expectEqualStrings(primary, item.lines[0]);
    try t.expectEqualStrings("", item.lineName(0));
    try t.expectEqualStrings("m", item.models[0]);
    try t.expectEqual(@as(usize, 1), item.keys.len);
    try t.expect(!item.isSyncedModel("m"));
    try t.expectEqual(.chat, item.modelPurpose("m"));
    try t.expectEqual(@as(usize, 0), migrated.providers[1].keys.len);
    const key = item.enabledKey(0).?;
    try t.expect(key.id != 0);
    try t.expectEqualStrings("", key.label);
    try t.expectEqualStrings("AQID", key.ciphertext);

    try t.expectError(error.InvalidSealedProviderKey, provider.mutate(t.allocator, t.io, tmp.dir, .{ .save_key = .{
        .id = item.id,
        .key_id = null,
        .label = "Missing",
        .ciphertext = null,
    } }));
    var buffer: [4096]u8 = undefined;
    try t.expectEqualStrings(legacy, try tmp.dir.readFile(t.io, "providers.json", &buffer));

    var named = try provider.mutateAtRevision(t.allocator, t.io, tmp.dir, migrated.revision, .{ .save_line = .{
        .id = item.id,
        .index = 0,
        .name = "Imported route",
        .url = primary,
    } });
    defer named.deinit();

    var labeled = try provider.mutateAtRevision(t.allocator, t.io, tmp.dir, named.revision, .{ .save_key = .{
        .id = item.id,
        .key_id = key.id,
        .label = "Imported",
        .ciphertext = null,
    } });
    defer labeled.deinit();
    const json = try tmp.dir.readFile(t.io, "providers.json", &buffer);
    try t.expect(std.mem.find(u8, json, "\"version\":2") != null);
    try t.expect(std.mem.find(u8, json, "\"key\":") == null);
    var reopened = try provider.load(t.allocator, t.io, tmp.dir);
    defer reopened.deinit();
    try t.expectEqual(@as(u64, 9), reopened.revision);
    try t.expectEqualStrings("Imported route", reopened.providers[0].lineName(0));
    const stored = reopened.providers[0].enabledKey(0).?;
    try t.expectEqual(key.id, stored.id);
    try t.expectEqualStrings("Imported", stored.label);
    try t.expectEqualStrings(key.ciphertext, stored.ciphertext);
    var added = try provider.mutate(t.allocator, t.io, tmp.dir, .{ .add = .{ .name = "New", .lines = &.{} } });
    defer added.deinit();
    try t.expectEqual(@as(u32, 8), last(added).id);
}
