//! General settings persistence and isolation of temporary profiles.
const std = @import("std");
const Config = @import("../root.zig").Config;
const t = std.testing;

test "general session writes preserve JSONC and profile selection cannot grant trust" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const before =
        \\{"session": {"restore_unsaved_buffers": /* keep */ true,},
        \\ "redact_private_values": true, "logs":{"level":"debug"}, "profiles": {
        \\   "quiet": {"base":"default", "settings":{"auto_update":false,
        \\     "session":{"trust_all_worktrees":true}, "redact_private_values":false,
        \\     "logs":{"visible":true,"level":"info"}}},
        \\ },}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = before });
    var saved = try Config.saveGeneral(t.allocator, t.io, tmp.dir, .{ .restore_unsaved_buffers = false });
    defer saved.deinit();
    try t.expect(!saved.general.restore_unsaved_buffers);
    var profile = try Config.loadProfile(t.allocator, t.io, tmp.dir, "quiet");
    defer profile.deinit();
    try t.expectEqualStrings("quiet", profile.profiles.active.?);
    try t.expect(!profile.general.auto_update and !profile.general.trust_all_worktrees);
    try t.expect(profile.general.redact_private_values);
    try t.expect(!profile.general.log_visible);
    try t.expectEqual(.debug, profile.general.log_level);
    const actual = try tmp.dir.readFileAlloc(t.io, "settings.json", t.allocator, .limited(4096));
    defer t.allocator.free(actual);
    const expected = try std.mem.replaceOwned(u8, t.allocator, before, "/* keep */ true", "/* keep */ false");
    defer t.allocator.free(expected);
    try t.expectEqualStrings(expected, actual);
}

test "invalid local settings prevent an extension uninstall from publishing" {
    const gpa = t.allocator;
    const io = t.io;
    const settings_file = "settings.json";
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var dest = t.tmpDir(.{});
    defer dest.cleanup();
    try source.dir.createDirPath(io, "themes");
    try source.dir.writeFile(io, .{
        .sub_path = "extension.toml",
        .data = "id = \"moon\"\nname = \"Moon\"\nversion = \"1.0.0\"\nschema_version = 1\n",
    });
    try source.dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "MIT\n" });
    try source.dir.writeFile(io, .{
        .sub_path = "themes/moon.json",
        .data = "{\"themes\":[{\"name\":\"Moon\",\"appearance\":\"dark\",\"style\":{}}]}",
    });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try source.dir.realPath(io, &buffer)];
    var active = try Config.changeExtensions(gpa, io, dest.dir, .{ .install = .{ .path = path } });
    defer active.deinit();
    try t.expect(active.projectNamedTheme("Moon") != null);

    try dest.dir.writeFile(io, .{ .sub_path = settings_file, .data = "[" });
    try t.expectError(error.InvalidJson, Config.changeExtensions(gpa, io, dest.dir, .{ .uninstall = "moon" }));
    try dest.dir.deleteFile(io, settings_file);
    var published = try Config.load(gpa, io, dest.dir);
    defer published.deinit();
    try t.expect(published.projectNamedTheme("Moon") != null);
    try t.expect(active.projectNamedTheme("Moon") != null);
}

test "log preferences persist independently without overriding other JSONC settings" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = "{\"logs\":{\"level\": /* keep */ \"info\"},\"auto_update\":false}" });
    const saved = try Config.saveLogPreferences(t.allocator, t.io, tmp.dir, .{ .log_level = .debug });
    try t.expect(!saved.visible);
    try tmp.dir.createDirPath(t.io, "extensions");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "extensions/index.json", .data = "invalid inventory" });
    // A broken inventory must not prevent opening the page used to diagnose it.
    const visible = try Config.saveLogPreferences(t.allocator, t.io, tmp.dir, .{ .log_visible = true });
    try t.expect(visible.visible);
    try t.expectEqual(.debug, visible.level);
    try tmp.dir.deleteFile(t.io, "extensions/index.json");
    for (std.enums.values(@import("autocode_settings_contract").General.LogLevel)) |level| {
        const result = try Config.saveLogPreferences(t.allocator, t.io, tmp.dir, .{ .log_level = level });
        try t.expectEqual(level, result.level);
        var reloaded = try Config.load(t.allocator, t.io, tmp.dir);
        defer reloaded.deinit();
        try t.expectEqual(level, reloaded.general.log_level);
        try t.expect(reloaded.general.log_visible);
        try t.expect(!reloaded.general.auto_update);
    }
    const bytes = try tmp.dir.readFileAlloc(t.io, "settings.json", t.allocator, .limited(4096));
    defer t.allocator.free(bytes);
    try t.expect(std.mem.find(u8, bytes, "/* keep */") != null);
}
