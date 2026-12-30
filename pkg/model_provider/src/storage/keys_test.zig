const std = @import("std");
const builtin = @import("builtin");
const provider = @import("../root.zig");
const t = std.testing;
const fixtures = @import("../test_helpers.zig");
const primary = fixtures.primary;
const backup = fixtures.backup;

test "v2 inventory enforces key capacity and validates stored IDs" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var keys: [provider.max_keys + 1]provider.Key = undefined;
    for (&keys, 1..) |*key, id| {
        key.* = .{ .id = @intCast(id), .label = "", .enabled = true, .ciphertext = "AQID" };
    }
    var items: [1]provider.Provider = .{.{ .id = 1, .name = "Limited", .lines = &.{primary}, .keys = &keys }};
    const store = .{
        .version = @as(u32, 2),
        .revision = @as(u64, 1),
        .next_id = @as(u32, 4),
        .next_key_id = @as(u32, provider.max_keys + 2),
        .providers = &items,
    };
    {
        const json = try std.json.Stringify.valueAlloc(a, store, .{});
        defer a.free(json);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data = json });
        try t.expectError(error.ProviderKeyLimit, provider.load(a, t.io, tmp.dir));
    }
    items[0].keys = keys[0..provider.max_keys];
    {
        const json = try std.json.Stringify.valueAlloc(a, store, .{});
        defer a.free(json);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data = json });
        try t.expectError(error.ProviderKeyLimit, provider.mutate(a, t.io, tmp.dir, .{ .save_key = .{
            .id = 1,
            .key_id = null,
            .label = "",
            .ciphertext = "AQID",
        } }));
        try t.expectError(error.InvalidProviderKeyLabel, provider.mutate(a, t.io, tmp.dir, .{ .save_key = .{
            .id = 1,
            .key_id = keys[0].id,
            .label = "Invalid\nlabel",
            .ciphertext = null,
        } }));
        var buffer: [4096]u8 = undefined;
        try t.expectEqualStrings(json, try tmp.dir.readFile(t.io, "model-providers.json", &buffer));
    }
    keys[1].id = keys[0].id;
    const duplicated = try std.json.Stringify.valueAlloc(a, store, .{});
    defer a.free(duplicated);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data = duplicated });
    try t.expectError(error.InvalidProviderConfig, provider.load(a, t.io, tmp.dir));
}

test "key rotation wraps in stored order and skips disabled keys" {
    const keys = [_]provider.Key{
        .{ .id = 1, .label = "", .enabled = false, .ciphertext = "AA==" },
        .{ .id = 2, .label = "", .enabled = true, .ciphertext = "AQ==" },
        .{ .id = 3, .label = "", .enabled = false, .ciphertext = "Ag==" },
        .{ .id = 4, .label = "", .enabled = true, .ciphertext = "Aw==" },
    };
    var item: provider.Provider = .{ .id = 1, .name = "Rotate", .lines = &.{primary}, .keys = &keys };
    try t.expectEqual(@as(usize, 2), item.enabledKeyCount());
    for ([_]u32{ 2, 4, 2, 4, 2 }, 0..) |id, ordinal| try t.expectEqual(id, item.enabledKey(ordinal).?.id);
    try t.expectEqual(@as(u32, 4), item.enabledKey(std.math.maxInt(usize)).?.id);
    item.keys = keys[0..1];
    try t.expectEqual(@as(usize, 0), item.enabledKeyCount());
    try t.expectEqual(null, item.enabledKey(0));
    item.keys = &.{};
    try t.expectEqual(null, item.enabledKey(0));
}

test "a rejected replacement leaves a saved credential intact" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = t.allocator;
    const secrets = @import("zigui_secrets");
    const fixture = "synthetic-key";
    const sealed = try provider.seal(a, fixture);
    defer a.free(sealed);
    const id = provider.presets[0].id;
    var saved = try provider.mutate(a, t.io, tmp.dir, .{ .save_key = .{
        .id = id,
        .key_id = null,
        .label = "Test",
        .ciphertext = sealed,
    } });
    defer saved.deinit();
    const stored = saved.providers[0].keys[0];
    var encoded: [8192]u8 = undefined;
    const before = try tmp.dir.readFileAlloc(t.io, "model-providers.json", a, .limited(16384));
    defer a.free(before);
    try t.expect(std.mem.find(u8, before, fixture) == null);
    var other = try secrets.seal(fixture, null);
    defer other.deinit();
    const wrong = std.base64.standard.Encoder.encode(&encoded, other.bytes);
    try t.expectError(error.CredentialUnsealFailed, provider.unseal(a, wrong));
    try t.expectError(error.CredentialUnsealFailed, provider.mutate(a, t.io, tmp.dir, .{
        .save_key = .{ .id = id, .key_id = stored.id, .label = "Other", .ciphertext = wrong },
    }));
    var buffer: [16384]u8 = undefined;
    try t.expectEqualSlices(u8, before, try tmp.dir.readFile(t.io, "model-providers.json", &buffer));
    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    const plaintext = try provider.unseal(a, reopened.providers[0].keys[0].ciphertext);
    defer {
        provider.zero(plaintext);
        a.free(plaintext);
    }
    try t.expect(std.mem.eql(u8, fixture, plaintext));
}

test "Windows vault stores only ciphertext and protects keys across line edits" {
    if (comptime builtin.os.tag != .windows) return error.WindowsTargetRequired;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const fake_key = "synthetic-provider-credential-for-round-trip";
    const ciphertext = try provider.seal(a, fake_key);
    defer a.free(ciphertext);
    const original = provider.presets[0];
    var lines_added = try provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = original.id,
        .draft = .{ .name = original.name, .lines = &.{ original.base_url, backup } },
    } });
    defer lines_added.deinit();
    var updated = try provider.mutate(a, t.io, tmp.dir, .{ .save_key = .{
        .id = original.id,
        .key_id = null,
        .label = "Local",
        .ciphertext = ciphertext,
    } });
    defer updated.deinit();
    const key_id = updated.providers[0].enabledKey(0).?.id;
    try t.expectError(error.InvalidSealedProviderKey, provider.mutate(a, t.io, tmp.dir, .{ .save_key = .{
        .id = original.id,
        .key_id = key_id,
        .label = "Invalid",
        .ciphertext = "invalid!",
    } }));
    var loaded = try provider.load(a, t.io, tmp.dir);
    defer loaded.deinit();
    const plaintext = try provider.unseal(a, loaded.providers[0].keys[0].ciphertext);
    defer {
        provider.zero(plaintext);
        a.free(plaintext);
    }
    try t.expectEqualStrings(fake_key, plaintext);
    var buffer: [16 * 1024]u8 = undefined;
    const json = try tmp.dir.readFile(t.io, "model-providers.json", &buffer);
    try t.expect(std.mem.find(u8, json, fake_key) == null);
    try t.expect(std.mem.find(u8, json, ciphertext) != null);
    try t.expectError(error.ClearKeyBeforeChangingLines, provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = original.id,
        .draft = .{ .name = "Renamed", .lines = &.{primary} },
    } }));
    var disabled = try provider.mutate(a, t.io, tmp.dir, .{ .enable_key = .{
        .id = original.id,
        .key_id = key_id,
        .enabled = false,
    } });
    defer disabled.deinit();
    try t.expectEqual(@as(usize, 0), disabled.providers[0].enabledKeyCount());

    const same_origin = "https://API.QNAIGC.COM:443/other/path";
    var edited = try provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = original.id,
        .draft = .{ .name = "Renamed", .lines = &.{same_origin} },
    } });
    defer edited.deinit();
    try t.expectEqual(key_id, edited.providers[0].keys[0].id);
    try t.expectEqualStrings(ciphertext, edited.providers[0].keys[0].ciphertext);
    try t.expectEqualStrings(same_origin, edited.providers[0].lines[0]);
    for ([_][]const u8{ primary, backup, "https://api.qnaigc.com:444/v1" }) |foreign| {
        try t.expectError(error.ClearKeyBeforeChangingLines, provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
            .id = original.id,
            .draft = .{ .name = "Renamed", .lines = &.{ same_origin, foreign } },
        } }));
    }

    const replacement = try provider.seal(a, "synthetic-replacement");
    defer a.free(replacement);
    var replaced = try provider.mutate(a, t.io, tmp.dir, .{ .save_key = .{
        .id = original.id,
        .key_id = key_id,
        .label = "Replacement",
        .ciphertext = replacement,
    } });
    defer replaced.deinit();
    const stored = replaced.providers[0].keys[0];
    try t.expectEqual(key_id, stored.id);
    try t.expect(!stored.enabled);
    try t.expectEqualStrings("Replacement", stored.label);
    try t.expectEqualStrings(replacement, stored.ciphertext);

    var cleared = try provider.mutate(a, t.io, tmp.dir, .{ .remove_key = .{ .id = original.id, .key_id = key_id } });
    defer cleared.deinit();
    try t.expectEqual(@as(usize, 0), cleared.providers[0].keys.len);
    var changed_origin = try provider.mutate(a, t.io, tmp.dir, .{ .edit = .{
        .id = original.id,
        .draft = .{ .name = "Renamed", .lines = &.{primary} },
    } });
    defer changed_origin.deinit();
    var readded = try provider.mutate(a, t.io, tmp.dir, .{ .save_key = .{
        .id = original.id,
        .key_id = null,
        .label = "",
        .ciphertext = ciphertext,
    } });
    defer readded.deinit();
    try t.expect(readded.providers[0].keys[0].id > key_id);
    try t.expectError(error.ProviderKeyNotFound, provider.mutate(a, t.io, tmp.dir, .{ .remove_key = .{ .id = original.id, .key_id = key_id } }));
}
