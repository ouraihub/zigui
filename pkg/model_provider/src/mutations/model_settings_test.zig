const std = @import("std");
const provider = @import("../root.zig");
const t = std.testing;
const fixtures = @import("../test_helpers.zig");
const primary = fixtures.primary;
const last = fixtures.last;
const expectModels = fixtures.expectModels;

test "model purpose inference and first chat model honor saved types" {
    const cases = [_]struct { []const u8, provider.Purpose }{
        .{ "Qwen/Qwen3-VL", .chat },
        .{ "text-EMBEDDING-image", .embedding },
        .{ "bge-Reranker", .rerank },
        .{ "speech-generation", .tts },
        .{ "gpt-4o-mini-tts", .tts },
        .{ "whisper-1", .stt },
        .{ "gpt-4o-transcribe", .stt },
        .{ "black-forest-labs/FLUX.1-dev", .image },
        .{ "sora-2", .video },
    };
    for (cases) |case| try t.expectEqual(case[1], provider.inferModelPurpose(case[0]));
    for ([_][]const u8{ "vendor-model", "vendor/model", "vendor:model", "vendor" }) |id| {
        try t.expectEqualStrings("vendor", provider.modelGroup(id));
    }
    try t.expectEqualStrings("", provider.modelGroup("/leading"));

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var created = try provider.mutate(t.allocator, t.io, tmp.dir, .{ .add = .{
        .name = "Models",
        .lines = &.{primary},
        .models = &.{ "gpt-image", "whisper-1", "text-embedding" },
    } });
    defer created.deinit();
    const item = last(created);
    try t.expectEqual(null, item.firstChatModel());

    var updated = try provider.mutate(t.allocator, t.io, tmp.dir, .{ .model_purpose = .{
        .id = item.id,
        .model = .{ .id = "whisper-1", .purpose = .chat },
    } });
    defer updated.deinit();
    try t.expectEqualStrings("whisper-1", last(updated).firstChatModel().?);
}

test "sync changes only targeted synced rows and preserves saved purpose across reload" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Manual rows without metadata must survive discovery refreshes.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data =
        \\{"version":2,"revision":4,"next_id":5,"next_key_id":1,"providers":[
        \\  {"id":4,"name":"Models","lines":["https://api.example.test/v1"],"models":["legacy-chat"]}
        \\]}
    });
    const id = 4;
    {
        var manual = try provider.mutate(a, t.io, tmp.dir, .{ .set_models = .{
            .id = id,
            .models = &.{ "legacy-chat", "manual-image", "other-chat" },
        } });
        defer manual.deinit();
        try t.expectEqualStrings("legacy-chat", last(manual).firstChatModel().?);
        var buffer: [4096]u8 = undefined;
        const json = try tmp.dir.readFile(t.io, "model-providers.json", &buffer);
        try t.expect(std.mem.find(u8, json, "\"model_metadata\"") == null);
    }
    {
        var synced = try provider.mutate(a, t.io, tmp.dir, .{ .sync_models = .{
            .id = id,
            .add = true,
            .models = &.{
                .{ .id = "legacy-chat", .purpose = .image },
                .{ .id = "manual-image", .purpose = .chat },
                .{ .id = "listed-chat", .purpose = .video },
                .{ .id = "listed-rerank", .purpose = .rerank },
                .{ .id = "outside-tts", .purpose = .stt },
            },
        } });
        defer synced.deinit();
        const item = last(synced);
        try expectModels(&.{ "legacy-chat", "manual-image", "other-chat", "listed-chat", "listed-rerank", "outside-tts" }, item);
        try t.expectEqual(.chat, item.modelPurpose("legacy-chat"));
        try t.expectEqual(.image, item.modelPurpose("manual-image"));
        try t.expectEqual(.video, item.modelPurpose("listed-chat"));
        try t.expect(!item.isSyncedModel("legacy-chat"));
        try t.expect(!item.isSyncedModel("manual-image"));
        try t.expect(item.isSyncedModel("listed-chat"));
    }
    for ([_]provider.ModelEdit{
        .{ .id = "legacy-chat", .purpose = .unknown },
        .{ .id = "manual-image", .purpose = .chat },
        .{ .id = "listed-chat", .purpose = .embedding },
    }) |edit| {
        var modified = try provider.mutate(a, t.io, tmp.dir, .{ .model_purpose = .{ .id = id, .model = edit } });
        modified.deinit();
    }
    {
        var repeated = try provider.mutate(a, t.io, tmp.dir, .{ .sync_models = .{
            .id = id,
            .add = true,
            .models = &.{
                .{ .id = "legacy-chat", .purpose = .chat },
                .{ .id = "manual-image", .purpose = .image },
                .{ .id = "listed-chat", .purpose = .chat },
            },
        } });
        repeated.deinit();
    }

    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    const stored = last(reopened);
    try t.expectEqual(.unknown, stored.modelPurpose("legacy-chat"));
    try t.expectEqual(.chat, stored.modelPurpose("manual-image"));
    try t.expectEqual(.embedding, stored.modelPurpose("listed-chat"));
    try t.expectEqualDeep(provider.ModelSettings{ .purpose = .embedding }, stored.modelSettings("listed-chat"));
    try t.expectEqualDeep(provider.ModelSettings{ .purpose = .chat }, stored.modelSettings("other-chat"));
    try t.expectEqualStrings("other", stored.modelGroupName("other-chat"));
    try t.expectEqualStrings("manual-image", stored.firstChatModel().?);
    try t.expect(stored.isSyncedModel("listed-chat"));
    try t.expect(stored.isSyncedModel("outside-tts"));
    try t.expect(!stored.isSyncedModel("manual-image"));
    try t.expectError(error.ProviderModelNotFound, provider.mutate(a, t.io, tmp.dir, .{ .model_purpose = .{
        .id = id,
        .model = .{ .id = "absent", .purpose = .chat },
    } }));

    var removed = try provider.mutateAtRevision(a, t.io, tmp.dir, reopened.revision, .{ .sync_models = .{
        .id = id,
        .add = false,
        .models = &.{
            .{ .id = "legacy-chat", .purpose = .chat },
            .{ .id = "manual-image", .purpose = .image },
            .{ .id = "listed-chat", .purpose = .chat },
            .{ .id = "listed-rerank", .purpose = .rerank },
        },
    } });
    defer removed.deinit();
    try expectModels(&.{ "legacy-chat", "manual-image", "other-chat", "outside-tts" }, last(removed));
    try t.expectEqual(.stt, last(removed).modelPurpose("outside-tts"));
    try t.expect(!last(removed).isSyncedModel("listed-chat"));
    try t.expectEqual(.chat, last(removed).modelPurpose("listed-chat"));

    var bulk = try provider.mutate(a, t.io, tmp.dir, .{ .remove_models = .{
        .id = id,
        .models = &.{ "legacy-chat", "manual-image", "outside-tts" },
    } });
    defer bulk.deinit();
    var final = try provider.load(a, t.io, tmp.dir);
    defer final.deinit();
    try t.expectEqual(bulk.revision, final.revision);
    try expectModels(&.{"other-chat"}, last(final));
    var buffer: [4096]u8 = undefined;
    const json = try tmp.dir.readFile(t.io, "model-providers.json", &buffer);
    try t.expect(std.mem.find(u8, json, "\"model_metadata\"") == null);
}

test "set_models keeps metadata only for retained IDs" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = provider.presets[0].id;
    var synced = try provider.mutate(a, t.io, tmp.dir, .{ .sync_models = .{
        .id = id,
        .add = true,
        .models = &.{
            .{ .id = "kept", .purpose = .image },
            .{ .id = "reused", .purpose = .video },
        },
    } });
    defer synced.deinit();
    var replaced = try provider.mutate(a, t.io, tmp.dir, .{ .set_models = .{ .id = id, .models = &.{ "added", "kept" } } });
    defer replaced.deinit();
    var readded = try provider.mutate(a, t.io, tmp.dir, .{ .set_models = .{ .id = id, .models = &.{ "reused", "kept" } } });
    defer readded.deinit();
    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    const item = reopened.providers[0];
    try expectModels(&.{ "reused", "kept" }, item);
    try t.expectEqual(.image, item.modelPurpose("kept"));
    try t.expect(item.isSyncedModel("kept"));
    try t.expectEqual(.chat, item.modelPurpose("reused"));
    try t.expect(!item.isSyncedModel("reused"));
    try t.expectEqualStrings("reused", item.firstChatModel().?);
}

test "model settings edits preserve synced provenance; recreating a removed row is manual" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = provider.presets[0].id;
    const model_id = "vendor/whisper-1";
    const sync_edits: []const provider.ModelEdit = &.{.{ .id = model_id, .purpose = .chat }};
    const settings: provider.ModelSettings = .{
        .name = "My chat model",
        .group = "Favorite models",
        .vision = true,
        .reasoning = true,
        .tools = true,
        .efforts = 0b1101101,
    };
    {
        var seeded = try provider.mutate(a, t.io, tmp.dir, .{ .set_models = .{ .id = id, .models = &.{"other/model"} } });
        seeded.deinit();
        var synced = try provider.mutate(a, t.io, tmp.dir, .{ .sync_models = .{ .id = id, .models = sync_edits, .add = true } });
        defer synced.deinit();
        var edited = try provider.mutateAtRevision(a, t.io, tmp.dir, synced.revision, .{ .model_settings = .{
            .id = id,
            .model_id = model_id,
            .settings = settings,
            .create = false,
        } });
        defer edited.deinit();
        try t.expect(edited.providers[0].isSyncedModel(model_id));
    }
    {
        var reopened = try provider.load(a, t.io, tmp.dir);
        defer reopened.deinit();
        const item = reopened.providers[0];
        try expectModels(&.{ "other/model", model_id }, item);
        try t.expect(item.isSyncedModel(model_id));
        try t.expectEqualDeep(settings, item.modelSettings(model_id));
        try t.expectEqualStrings(settings.group, item.modelGroupName(model_id));
        try t.expectEqual(.chat, item.modelPurpose(model_id));
        var removed = try provider.mutateAtRevision(a, t.io, tmp.dir, reopened.revision, .{ .sync_models = .{ .id = id, .models = sync_edits, .add = false } });
        defer removed.deinit();
        try expectModels(&.{"other/model"}, removed.providers[0]);
        try t.expectEqualDeep(provider.ModelSettings{ .purpose = .stt }, removed.providers[0].modelSettings(model_id));
    }
    {
        var recreated = try provider.mutate(a, t.io, tmp.dir, .{ .model_settings = .{
            .id = id,
            .model_id = model_id,
            .settings = .{ .purpose = .embedding, .vision = true, .reasoning = true, .tools = true, .efforts = 0x7f },
            .create = true,
        } });
        recreated.deinit();
        var unsynced = try provider.mutate(a, t.io, tmp.dir, .{ .sync_models = .{ .id = id, .models = sync_edits, .add = false } });
        unsynced.deinit();
    }
    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    const item = reopened.providers[0];
    try expectModels(&.{ "other/model", model_id }, item);
    try t.expect(!item.isSyncedModel(model_id));
    try t.expectEqualDeep(provider.ModelSettings{ .purpose = .embedding, .vision = true }, item.modelSettings(model_id));
    try t.expectEqualStrings("vendor", item.modelGroupName(model_id));
}

test "purpose changes preserve other settings but clear chat-only fields" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = provider.presets[0].id;
    const model_id = "model";
    var created = try provider.mutate(a, t.io, tmp.dir, .{ .model_settings = .{
        .id = id,
        .model_id = model_id,
        .settings = .{ .name = "Name", .group = "Group", .vision = true, .reasoning = true, .tools = true, .efforts = 3 },
        .create = true,
    } });
    defer created.deinit();

    var still_chat = try provider.mutate(a, t.io, tmp.dir, .{ .model_purpose = .{ .id = id, .model = .{ .id = model_id, .purpose = .chat } } });
    defer still_chat.deinit();
    try t.expectEqualDeep(created.providers[0].modelSettings(model_id), still_chat.providers[0].modelSettings(model_id));
    var changed = try provider.mutate(a, t.io, tmp.dir, .{ .model_purpose = .{ .id = id, .model = .{ .id = model_id, .purpose = .image } } });
    changed.deinit();

    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    var expected: provider.ModelSettings = .{ .name = "Name", .group = "Group", .purpose = .image, .vision = true };
    try t.expectEqualDeep(expected, reopened.providers[0].modelSettings(model_id));
    var restored = try provider.mutate(a, t.io, tmp.dir, .{ .model_purpose = .{ .id = id, .model = .{ .id = model_id, .purpose = .chat } } });
    defer restored.deinit();
    expected.purpose = .chat;
    try t.expectEqualDeep(expected, restored.providers[0].modelSettings(model_id));
}

test "invalid model settings and mismatched create/edit do not modify inventory" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = provider.presets[0].id;
    const model_id = "existing";
    const name: [64][2]u8 = @splat(.{ 0xc3, 0xa9 }); // 64 UTF-8 characters, 128 bytes.
    const long_name: [65][2]u8 = @splat(.{ 0xc3, 0xa9 });
    const group: [128]u8 = @splat('g');
    const long_group: [129]u8 = @splat('g');
    const settings: provider.ModelSettings = .{ .name = std.mem.asBytes(&name), .group = &group, .efforts = 0x7f };
    var created = try provider.mutate(a, t.io, tmp.dir, .{ .model_settings = .{
        .id = id,
        .model_id = model_id,
        .settings = settings,
        .create = true,
    } });
    defer created.deinit();
    try t.expectError(error.DuplicateModelId, provider.mutate(a, t.io, tmp.dir, .{ .model_settings = .{
        .id = id,
        .model_id = model_id,
        .settings = .{},
        .create = true,
    } }));
    try t.expectError(error.ProviderModelNotFound, provider.mutate(a, t.io, tmp.dir, .{ .model_settings = .{
        .id = id,
        .model_id = "missing",
        .settings = .{},
        .create = false,
    } }));
    try t.expectError(error.InvalidModelId, provider.mutate(a, t.io, tmp.dir, .{ .model_settings = .{
        .id = id,
        .model_id = "invalid\nid",
        .settings = .{},
        .create = true,
    } }));
    for ([_]provider.ModelSettings{
        .{ .name = "bad\nname" },
        .{ .name = std.mem.asBytes(&long_name) },
        .{ .name = "\xff" },
        .{ .group = "bad\x00group" },
        .{ .group = "bad\u{85}group" },
        .{ .group = "bad\u{2028}group" },
        .{ .group = &long_group },
        .{ .efforts = 0x80 },
        .{ .efforts = 0x80, .purpose = .video },
    }) |invalid| {
        try t.expectError(error.InvalidModelSettings, provider.mutate(a, t.io, tmp.dir, .{ .model_settings = .{
            .id = id,
            .model_id = model_id,
            .settings = invalid,
            .create = false,
        } }));
    }
    var reopened = try provider.load(a, t.io, tmp.dir);
    defer reopened.deinit();
    try t.expectEqual(created.revision, reopened.revision);
    try expectModels(&.{model_id}, reopened.providers[0]);
    try t.expectEqualDeep(settings, reopened.providers[0].modelSettings(model_id));
}

test "explicit purpose takes precedence over model ID inference" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data =
        \\{"version":2,"revision":4,"next_id":5,"next_key_id":1,"providers":[
        \\  {"id":4,"name":"Models","lines":[],"models":["vendor/whisper-1","vendor/embedding"],
        \\   "model_metadata":{"vendor/whisper-1":{"purpose":"chat","synced":true}}}
        \\]}
    });
    var reopened = try provider.load(t.allocator, t.io, tmp.dir);
    defer reopened.deinit();
    const item = last(reopened);
    try t.expectEqualDeep(provider.ModelSettings{}, item.modelSettings("vendor/whisper-1"));
    try t.expect(item.isSyncedModel("vendor/whisper-1"));
    try t.expectEqualDeep(provider.ModelSettings{ .purpose = .embedding }, item.modelSettings("vendor/embedding"));
    try t.expect(!item.isSyncedModel("vendor/embedding"));
    try t.expectEqualStrings("vendor", item.modelGroupName("vendor/whisper-1"));
}

test "v2 inventory rejects invalid model metadata" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const prefix =
        \\{"version":2,"revision":1,"next_id":4,"next_key_id":1,"providers":[
        \\  {"id":1,"name":"Models","lines":[],"models":["m","n"],"model_metadata":{
    ;
    const cases = [_]struct { []const u8, anyerror }{
        .{ "\"absent\":{\"purpose\":\"chat\",\"synced\":true}", error.InvalidProviderConfig },
        .{ "\"m\":{\"purpose\":\"invalid\"}", error.InvalidEnumTag },
        .{ "\"m\":{\"purpose\":\"chat\",\"synced\":\"true\"}", error.UnexpectedToken },
        .{ "\"m\":{\"purpose\":\"chat\"},\"m\":{\"purpose\":\"video\"}", error.DuplicateField },
        .{ "\"m\":{\"purpose\":\"chat\",\"group\":\"bad\\ngroup\"}", error.InvalidModelSettings },
        .{ "\"m\":{\"purpose\":\"chat\",\"efforts\":128}", error.InvalidModelSettings },
    };
    for (cases) |case| {
        const json = try std.mem.concat(a, u8, &.{ prefix, case[0], "}}]}" });
        defer a.free(json);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "model-providers.json", .data = json });
        try t.expectError(case[1], provider.load(a, t.io, tmp.dir));
    }
}
