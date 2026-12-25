const std = @import("std");
const provider = @import("../root.zig");
const t = std.testing;

const primary = "https://api.example.test/v1";
const moved = "https://API.EXAMPLE.TEST:443/gateway";
const backup = "https://backup.example.test/v1";
const config_name = "providers.json";
const id = 4;

fn commit(dir: std.Io.Dir, change: provider.Mutation) !void {
    var saved = try provider.mutate(t.allocator, t.io, dir, change);
    saved.deinit();
}

const Line = struct { url: []const u8, protocol: provider.Protocol };

fn expectRoutes(dir: std.Io.Dir, expected: []const Line) !void {
    var reopened = try provider.load(t.allocator, t.io, dir);
    defer reopened.deinit();
    const item = reopened.providers[reopened.providers.len - 1];
    try t.expectEqual(id, item.id);
    try t.expectEqual(expected.len, item.lines.len);
    var nondefault: usize = 0;
    for (expected, item.lines, 0..) |line, url, index| {
        try t.expectEqualStrings(line.url, url);
        try t.expectEqual(line.protocol, item.lineProtocol(index));
        if (line.protocol != .openai_chat) nondefault += 1;
    }
    try t.expectEqual(.openai_chat, item.lineProtocol(expected.len));
    if (nondefault == 0) {
        try t.expect(item.line_protocols == null);
    } else {
        try t.expectEqual(nondefault, item.line_protocols.?.map.count());
    }
}

test "route protocols default to Chat and protocol-only edits persist sparsely in v2" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const old_v2 =
        \\{"version":2,"revision":4,"next_id":5,"next_key_id":1,"providers":[
        \\  {"id":4,"name":"Custom","lines":["https://api.example.test/v1"],"line_names":{"https://api.example.test/v1":"Main"}}
        \\]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = config_name, .data = old_v2 });
    try expectRoutes(tmp.dir, &.{.{ .url = primary, .protocol = .openai_chat }});

    var changed = try provider.mutateAtRevision(t.allocator, t.io, tmp.dir, 4, .{ .save_line = .{
        .id = id,
        .index = 0,
        .url = primary,
        .protocol = .openai_responses,
    } });
    defer changed.deinit();
    try t.expectEqual(@as(u64, 5), changed.revision);
    try t.expectEqual(.openai_responses, changed.providers[0].lineProtocol(0));
    try t.expectEqualStrings("Main", changed.providers[0].lineName(0));
    try expectRoutes(tmp.dir, &.{.{ .url = primary, .protocol = .openai_responses }});
    var buffer: [4096]u8 = undefined;
    const bytes = try tmp.dir.readFile(t.io, config_name, &buffer);
    try t.expect(std.mem.indexOf(u8, bytes, "\"version\":2") != null);
    try t.expect(std.mem.indexOf(u8, bytes, "\"line_protocols\":{\"" ++ primary ++ "\":\"openai_responses\"}") != null);

    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = 0, .name = "Renamed", .url = primary } });
    try expectRoutes(tmp.dir, &.{.{ .url = primary, .protocol = .openai_responses }});
    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = 0, .url = primary, .protocol = .openai_chat } });
    try expectRoutes(tmp.dir, &.{.{ .url = primary, .protocol = .openai_chat }});
    const cleared = try tmp.dir.readFile(t.io, config_name, &buffer);
    try t.expect(std.mem.indexOf(u8, cleared, "line_protocols") == null);
}

test "route protocols follow inline moves and retained exact URLs in legacy bulk edits" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try commit(tmp.dir, .{ .add = .{ .name = "Custom", .lines = &.{primary} } });
    try expectRoutes(tmp.dir, &.{.{ .url = primary, .protocol = .openai_chat }});
    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = 0, .url = primary, .protocol = .openai_responses } });
    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = null, .url = backup, .protocol = .anthropic_messages } });
    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = 0, .url = moved } });
    try expectRoutes(tmp.dir, &.{
        .{ .url = moved, .protocol = .openai_responses },
        .{ .url = backup, .protocol = .anthropic_messages },
    });
    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = null, .url = primary } });
    try expectRoutes(tmp.dir, &.{
        .{ .url = moved, .protocol = .openai_responses },
        .{ .url = backup, .protocol = .anthropic_messages },
        .{ .url = primary, .protocol = .openai_chat },
    });

    try commit(tmp.dir, .{ .edit = .{ .id = id, .draft = .{ .name = "Renamed", .lines = &.{ backup, primary, moved } } } });
    try expectRoutes(tmp.dir, &.{
        .{ .url = backup, .protocol = .anthropic_messages },
        .{ .url = primary, .protocol = .openai_chat },
        .{ .url = moved, .protocol = .openai_responses },
    });
    try commit(tmp.dir, .{ .edit = .{ .id = id, .draft = .{ .name = "Renamed", .lines = &.{ backup, moved ++ "/" } } } });
    try expectRoutes(tmp.dir, &.{
        .{ .url = backup, .protocol = .anthropic_messages },
        .{ .url = moved ++ "/", .protocol = .openai_chat },
    });
    try commit(tmp.dir, .{ .remove_line = .{ .id = id, .index = 0 } });
    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = null, .url = backup } });
    try expectRoutes(tmp.dir, &.{
        .{ .url = moved ++ "/", .protocol = .openai_chat },
        .{ .url = backup, .protocol = .openai_chat },
    });
}

test "v1 route protocols migrate to v2 without weakening credential origin checks" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // The portable fixture is read as an opaque sealed blob, never unsealed.
    const old_v1 =
        \\{"version":1,"revision":7,"next_id":5,"providers":[
        \\  {"id":4,"name":"Legacy","lines":["https://api.example.test/v1"],"key":"AQID"}
        \\]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = config_name, .data = old_v1 });
    try expectRoutes(tmp.dir, &.{.{ .url = primary, .protocol = .openai_chat }});
    var buffer: [4096]u8 = undefined;
    try t.expectEqualStrings(old_v1, try tmp.dir.readFile(t.io, config_name, &buffer));

    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = 0, .url = primary, .protocol = .anthropic_messages } });
    try t.expectError(error.ClearKeyBeforeChangingLines, provider.mutate(t.allocator, t.io, tmp.dir, .{ .save_line = .{
        .id = id,
        .index = 0,
        .url = backup,
        .protocol = .openai_responses,
    } }));
    try expectRoutes(tmp.dir, &.{.{ .url = primary, .protocol = .anthropic_messages }});
    try commit(tmp.dir, .{ .save_line = .{ .id = id, .index = 0, .url = moved } });
    try expectRoutes(tmp.dir, &.{.{ .url = moved, .protocol = .anthropic_messages }});
    var reopened = try provider.load(t.allocator, t.io, tmp.dir);
    defer reopened.deinit();
    try t.expectEqual(@as(u64, 9), reopened.revision);
    try t.expectEqualStrings("AQID", reopened.providers[0].enabledKey(0).?.ciphertext);
}

test "v2 rejects route protocol metadata with invalid tags, defaults or detached URLs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const prefix =
        \\{"version":2,"revision":1,"next_id":5,"next_key_id":1,"providers":[
        \\  {"id":4,"name":"Custom","lines":["https://api.example.test/v1"],"line_protocols":{
    ;
    const cases = [_]struct { []const u8, anyerror }{
        .{ "\"" ++ primary ++ "\":\"unknown\"", error.InvalidEnumTag },
        .{ "\"" ++ primary ++ "\":\"openai_chat\"", error.InvalidProviderConfig },
        .{ "\"" ++ primary ++ "/\":\"openai_responses\"", error.InvalidProviderConfig },
    };
    for (cases) |case| {
        const bytes = try std.mem.concat(t.allocator, u8, &.{ prefix, case[0], "}}]}" });
        defer t.allocator.free(bytes);
        try tmp.dir.writeFile(t.io, .{ .sub_path = config_name, .data = bytes });
        try t.expectError(case[1], provider.load(t.allocator, t.io, tmp.dir));
    }
}
