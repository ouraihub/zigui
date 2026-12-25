//! EXT01 contract through the EXT06 inventory: projection, conflicts and fallback.
const std = @import("std");
const config = @import("../root.zig");
const extensions = @import("autocode_extensions");
const registry = extensions.registry;

fn change(dir: std.Io.Dir, action: registry.Action) !void {
    return registry.change(gpa, io, dir, action, config.extension_themes.check);
}

fn install(path: []const u8) registry.Action {
    return .{ .install = .{ .path = path } };
}
const t = std.testing;
const gpa = t.allocator;
const io = t.io;
const Dir = std.Io.Dir;
const theme =
    \\{"themes":[{"name":"Moon","appearance":"dark","style":{"background":"#102030"}},
    \\{"name":"autocode Dark","appearance":"dark","style":{"background":"#253647"}}]}
;

fn makeSource(dir: Dir, id: []const u8, extra: []const u8) !void {
    const manifest = try std.fmt.allocPrint(
        gpa,
        "id = \"{s}\"\nname = \"Theme #1\" # comment\n" ++
            "version = \"1.0.0\"\nschema_version = 1\n{s}\n",
        .{ id, extra },
    );
    defer gpa.free(manifest);
    try dir.createDirPath(io, "themes");
    try dir.writeFile(io, .{ .sub_path = "extension.toml", .data = manifest });
    try dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "Fixture license\n" });
    try dir.writeFile(io, .{ .sub_path = "themes/main.json", .data = theme });
}

fn installed(dir: Dir) !void {
    var loaded = try config.Config.load(gpa, io, dir);
    defer loaded.deinit();
    try t.expectEqualStrings("Moon", loaded.configuredThemeName(.dark));
    try t.expectEqual(config.Appearance.dark, loaded.projectUi(.dark).appearance);
    try t.expectApproxEqAbs(@as(f32, 16.0 / 255.0), loaded.projectUi(.dark).theme.background.r, 0.001);
    for (loaded.themeCatalog()) |item| if (std.mem.eql(u8, item.name, "Moon")) {
        try t.expectEqualStrings("offline", item.package_id.?);
        return;
    };
    return error.MissingTheme;
}

test "offline packages survive discovery, preserve config, and fall back when disabled or removed" {
    var staging = t.tmpDir(.{});
    defer staging.cleanup();
    var destination = t.tmpDir(.{});
    defer destination.cleanup();
    const dir = destination.dir;
    const settings = "// keep this comment\n{\"theme\":\"Moon\"}\n";
    try dir.writeFile(io, .{ .sub_path = "settings.json", .data = settings });
    try makeSource(staging.dir, "offline", "themes = [\"themes/main.json\"]");
    var abs: [Dir.max_path_bytes]u8 = undefined;
    const path = abs[0..try staging.dir.realPath(io, &abs)];
    try change(dir, install(path));
    try installed(dir);
    {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const packs = try registry.snapshot(scratch.allocator(), io, dir);
        try t.expectEqual(@as(usize, 1), packs.len);
        try t.expectEqualStrings("Fixture license\n", packs[0].pack.?.files[1].bytes);
        try t.expectEqualStrings(theme, packs[0].pack.?.themes()[0].bytes);
    }
    try t.expectError(error.AlreadyInstalled, change(dir, install(path)));

    try makeSource(staging.dir, "collision", "");
    try t.expectError(error.ThemeConflict, change(dir, install(path)));
    try makeSource(staging.dir, "bad-path", "themes = [\"themes/../outside.json\"]");
    try t.expectError(error.InvalidPackage, change(dir, install(path)));
    try makeSource(staging.dir, "mixed", "[debug_adapters.example]");
    try t.expectError(error.UnsupportedPackage, change(dir, install(path)));
    try makeSource(staging.dir, "mixed", "");
    try staging.dir.createDirPath(io, "languages/html");
    try t.expectError(error.UnsupportedPackage, change(dir, install(path)));
    try staging.dir.deleteDir(io, "languages/html");
    try staging.dir.deleteDir(io, "languages");
    try makeSource(staging.dir, "invalid-json", "");
    try staging.dir.writeFile(io, .{ .sub_path = "themes/bad.json", .data = "[" });
    try t.expectError(error.InvalidJson, change(dir, install(path)));
    try installed(dir);

    const explicit =
        \\{"themes":[{"name":"Moon","appearance":"light","style":{"background":"#445566"}}]}
    ;
    try dir.writeFile(io, .{ .sub_path = "theme.json", .data = explicit });
    var overridden = try config.Config.load(gpa, io, dir);
    defer overridden.deinit();
    const color = overridden.projectUi(.dark).theme.background;
    try t.expectApproxEqAbs(@as(f32, 68.0 / 255.0), color.r, 0.001);
    try change(dir, .{ .disable = "offline" });
    var local_only = try config.Config.load(gpa, io, dir);
    defer local_only.deinit();
    try t.expectEqualStrings("Moon", local_only.configuredThemeName(.dark));
    try t.expectEqual(color, local_only.projectUi(.dark).theme.background);
    try change(dir, .{ .enable = "offline" });
    try dir.deleteFile(io, "theme.json");

    const modes = [_]registry.Action{
        .{ .disable = "offline" }, .{ .enable = "offline" }, .{ .uninstall = "offline" },
    };
    var defaults = try config.Config.fromLayers(gpa, &.{});
    defer defaults.deinit();
    for (modes) |action| {
        try change(dir, action);
        if (action == .enable) {
            try installed(dir);
        } else {
            var loaded = try config.Config.load(gpa, io, dir);
            defer loaded.deinit();
            try t.expect(loaded.projectNamedTheme("Moon") == null);
            try t.expectEqualStrings(config.dark_theme_name, loaded.configuredThemeName(.dark));
            try t.expectEqual(defaults.projectUi(.dark), loaded.projectUi(.dark));
        }
    }
    try t.expectError(error.NotInstalled, change(dir, .{ .enable = "offline" }));
    const after = try dir.readFileAlloc(io, "settings.json", gpa, .limited(4096));
    defer gpa.free(after);
    try t.expectEqualStrings(settings, after);
}
