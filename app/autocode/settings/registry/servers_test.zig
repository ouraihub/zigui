//! Declarative language server publication and settings projection, without starting a process.
const std = @import("std");
const settings = @import("../root.zig");
const extensions = @import("autocode_extensions");
const Config = settings.Config;
const t = std.testing;
const gpa = t.allocator;
const io = t.io;
const Dir = std.Io.Dir;

fn makeSource(dir: Dir, package_id: []const u8, server_id: []const u8, name: []const u8, command: []const u8) !void {
    const bytes = try std.fmt.allocPrint(gpa,
        \\id = "{s}"
        \\name = "Server Pack"
        \\version = "1.0.0"
        \\schema_version = 1
        \\[language_servers.{s}]
        \\name = "{s}"
        \\languages = ["Zig", "ZON"]
        \\command = "{s}"
        \\args = ["--stdio"]
        \\language_ids = {{ Zig = "zig-custom" }}
        \\initialization_options = {{ log = true }}
        \\settings_key = "zig_tools"
    , .{ package_id, server_id, name, command });
    defer gpa.free(bytes);
    try dir.writeFile(io, .{ .sub_path = "extension.toml", .data = bytes });
    try dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "MIT\n" });
}

const local_settings =
    \\// Keep the user file intact through every inventory change.
    \\{"theme":"autocode Dark","ui_font_size":18,
    \\ "lsp":{
    \\  "zls":{"binary":{"path":"ignored-zls"}},
    \\  "zig_tools":{
    \\    "binary":{"path":"/opt/local/bin/workspace-zls","arguments":[],"extra": true},
    \\    "settings":{"enable_snippets":false},
    \\    "initialization_options":null,
    \\  },
    \\ }}
;

fn expectServer(config: *const Config, command: []const u8) !void {
    const projected = config.languageServer("Zig") orelse return error.MissingServer;
    try t.expectEqualStrings("original", projected.definition.source_id);
    try t.expectEqualStrings("zls", projected.definition.id);
    try t.expectEqualStrings(command, projected.definition.command);
    try t.expectEqualStrings("zig-custom", projected.language_id);
    try t.expectEqualStrings("zon", config.languageServer("ZON").?.language_id);
    try t.expectEqualStrings("/opt/local/bin/workspace-zls", projected.path.?);
    try t.expectEqual(@as(usize, 0), projected.args.len);
    try t.expectEqualStrings("--stdio", projected.definition.args[0]);
    try t.expect(!projected.configuration.?.object.get("enable_snippets").?.bool);
    try t.expect(projected.initialization_options.? == .null);
    try t.expect(config.languageServer("zig") == null);
    try t.expect(config.languageServer("HTML") == null);
    try t.expectEqual(@as(f32, 18), config.projectUi(.light).theme.font_size);
}

test "server-only packages project user LSP settings and roll back conflicting changes" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var config = t.tmpDir(.{});
    defer config.cleanup();
    const dir = config.dir;
    try dir.writeFile(io, .{ .sub_path = "settings.json", .data = local_settings });
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try source.dir.realPath(io, &buffer)];
    try makeSource(source.dir, "original", "zls", "Zig Language Server", "zls");
    var installed = try Config.changeExtensions(gpa, io, dir, .{ .install = .{ .path = path, .dev = true } });
    defer installed.deinit();
    try expectServer(&installed, "zls");

    // Both server ID and display name collisions must leave the active snapshot and disk alone.
    for ([_][2][]const u8{ .{ "zls", "Other Server" }, .{ "other", "Zig Language Server" } }) |other| {
        try makeSource(source.dir, "collision", other[0], other[1], "another-zls");
        try t.expectError(error.LanguageServerConflict, Config.changeExtensions(gpa, io, dir, .{ .install = .{ .path = path } }));
        try t.expectError(error.FileNotFound, dir.statFile(io, "extensions/installed/collision", .{}));
    }
    try makeSource(source.dir, "original", "zls", "Zig Language Server", "./package-zls");
    try t.expectError(error.InvalidManifest, Config.changeExtensions(gpa, io, dir, .{ .reinstall = "original" }));
    var reloaded = try Config.load(gpa, io, dir);
    defer reloaded.deinit();
    try expectServer(&reloaded, "zls");
    try expectServer(&installed, "zls");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const inventory = try extensions.registry.snapshot(arena.allocator(), io, dir);
    try t.expectEqual(@as(usize, 1), inventory.len);
    try t.expectEqual(@as(usize, 1), inventory[0].entry.provides.len);
    try t.expectEqualStrings("language_servers", inventory[0].entry.provides[0]);

    var disabled = try Config.changeExtensions(gpa, io, dir, .{ .disable = "original" });
    defer disabled.deinit();
    try t.expect(disabled.languageServer("Zig") == null);
    try makeSource(source.dir, "collision", "zls", "Other Server", "another-zls");
    var other = try Config.changeExtensions(gpa, io, dir, .{ .install = .{ .path = path } });
    defer other.deinit();
    try t.expectEqualStrings("collision", other.languageServer("Zig").?.definition.source_id);
    try t.expectError(error.LanguageServerConflict, Config.changeExtensions(gpa, io, dir, .{ .enable = "original" }));
    var only_other = try Config.load(gpa, io, dir);
    defer only_other.deinit();
    try t.expectEqualStrings("collision", only_other.languageServer("Zig").?.definition.source_id);

    var removed = try Config.changeExtensions(gpa, io, dir, .{ .uninstall = "collision" });
    defer removed.deinit();
    try t.expect(removed.languageServer("Zig") == null);
    var enabled = try Config.changeExtensions(gpa, io, dir, .{ .enable = "original" });
    defer enabled.deinit();
    try expectServer(&enabled, "zls");

    const saved = try dir.readFileAlloc(io, "settings.json", gpa, .limited(4096));
    defer gpa.free(saved);
    try t.expectEqualStrings(local_settings, saved);
    try dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"lsp\":{\"zig_tools\":{\"binary\":true}}}" });
    try t.expectError(error.InvalidSettings, Config.changeExtensions(gpa, io, dir, .{ .uninstall = "original" }));
    try dir.deleteFile(io, "settings.json");
    var fallback = try Config.load(gpa, io, dir);
    defer fallback.deinit();
    const defaults = fallback.languageServer("Zig") orelse return error.MissingServer;
    try t.expectEqualStrings("zls", defaults.definition.command);
    try t.expect(defaults.path == null and defaults.configuration == null);
    try t.expectEqualStrings("--stdio", defaults.args[0]);
    try t.expect(defaults.initialization_options.?.object.get("log").?.bool);
}

test "startup prefers the lexicographically first package for shadowed server declarations" {
    var source = t.tmpDir(.{});
    defer source.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try makeSource(source.dir, "zulu", "zls", "Zig Server", "zls");
    const zulu = try extensions.package.read(a, io, source.dir);
    try makeSource(source.dir, "alpha", "zls", "Another Zig Server", "zls");
    const alpha = try extensions.package.read(a, io, source.dir);
    try makeSource(source.dir, "middle", "other", "Other Server", "other-zls");
    const middle = try extensions.package.read(a, io, source.dir);
    const registry = try settings.server_registry.Registry.collect(a, gpa, &.{ zulu, middle, alpha }, false);
    try t.expectEqual(@as(usize, 2), registry.entries.len);
    try t.expectEqualStrings("middle", registry.resolve(.{}, "Zig", &.{"..."}).?.definition.source_id);
    try t.expectEqualStrings("alpha", registry.resolve(.{}, "Zig", &.{ "...", "!other" }).?.definition.source_id);
    try t.expectEqualStrings("alpha", registry.resolve(.{}, "Zig", &.{ "zls", "..." }).?.definition.source_id);
    try t.expect(registry.resolve(.{}, "Zig", &.{"not-declared"}) == null);
    try t.expectEqualStrings("alpha", registry.entries[1].source_id);
}
