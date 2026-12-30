//! Consume the public package without a workbench, real credentials or network access.
const std = @import("std");
const provider = @import("zigui_model_provider");
const t = std.testing;

test "a stale edit cannot replace the saved route or its discovery protocol" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var initial = try provider.load(t.allocator, t.io, tmp.dir);
    defer initial.deinit();
    const saved_id = id: {
        var saved = try provider.mutateAtRevision(t.allocator, t.io, tmp.dir, initial.revision, .{
            .add = .{
                .name = "Relay",
                .lines = &.{"https://relay.invalid/team"},
                .protocol = .openai_responses,
            },
        });
        defer saved.deinit();
        break :id saved.providers[saved.providers.len - 1].id;
    };
    try t.expectError(error.StaleRevision, provider.mutateAtRevision(
        t.allocator,
        t.io,
        tmp.dir,
        initial.revision,
        .{ .save_line = .{ .id = saved_id, .index = 0, .url = "https://other.invalid" } },
    ));
    var current = try provider.load(t.allocator, t.io, tmp.dir);
    defer current.deinit();
    try t.expectEqual(initial.revision + 1, current.revision);
    for (current.providers) |item| {
        if (item.id != saved_id) continue;
        const url = try provider.modelsUrl(t.allocator, item.lines[0], item.lineProtocol(0));
        defer t.allocator.free(url);
        return t.expectEqualStrings("https://relay.invalid/team/models", url);
    }
    return error.MissingSavedProvider;
}
