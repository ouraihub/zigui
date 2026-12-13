//! Query-driven highlighting and transactional rollback of invalid extension updates.
const std = @import("std");
const settings = @import("autocode_settings");
const registry = @import("autocode_extensions").registry;

test "query assets control highlight scopes without host changes and a bad update preserves the live version" {
    const t = std.testing;
    const io = t.io;
    const gpa = t.allocator;
    var config = t.tmpDir(.{});
    defer config.cleanup();
    var package = t.tmpDir(.{});
    defer package.cleanup();
    const original = "examples/extensions/zig";
    const text = "fn foo() void {}\nfn bar() void { foo(); }";
    const original_action: registry.Action = .{ .install = .{ .path = original } };
    var upstream = try settings.Config.changeExtensions(gpa, io, config.dir, original_action);
    defer upstream.deinit();
    try expectScope(&upstream, text, @intCast(std.mem.indexOf(u8, text, "foo").?), "function.definition");
    try expectScope(&upstream, text, @intCast(std.mem.lastIndexOf(u8, text, "foo").?), "function.call");

    try package.dir.createDirPath(io, "languages/custom");
    const manifest = "id = \"custom\"\nname = \"Custom\"\nversion = \"1\"\nschema_version = 1\n" ++
        "languages = [\"languages/custom/config.toml\"]\n";
    try package.dir.writeFile(io, .{ .sub_path = "extension.toml", .data = manifest });
    try package.dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "Test package license\n" });
    try package.dir.writeFile(io, .{ .sub_path = "languages/custom/config.toml", .data = "name = \"Custom\"\ngrammar = \"zig\"\npath_suffixes = [\"custom.zig\"]\n" });
    const custom_query = "languages/custom/highlights.scm";
    const good = "(function_declaration name: (identifier) @type)\n";
    try package.dir.writeFile(io, .{ .sub_path = custom_query, .data = good });
    var absolute: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = absolute[0..try package.dir.realPath(io, &absolute)];
    var active = try settings.Config.changeExtensions(gpa, io, config.dir, .{ .install = .{ .path = path } });
    defer active.deinit();
    try expectScope(&active, text, 3, "type");

    const index_path = "extensions/index.json";
    const before = try config.dir.readFileAlloc(io, index_path, gpa, .limited(64 * 1024));
    defer gpa.free(before);
    // Valid S-expression, but its node does not exist in the registered grammar.
    try package.dir.writeFile(io, .{ .sub_path = custom_query, .data = "(unknown_node) @type\n" });
    if (settings.Config.changeExtensions(gpa, io, config.dir, .{ .install = .{
        .path = path,
        .replace = true,
    } })) |snapshot| {
        var rejected = snapshot;
        rejected.deinit();
        return error.InvalidQueryWasInstalled;
    } else |err| try t.expectEqual(error.QueryNodeType, err);
    const after = try config.dir.readFileAlloc(io, index_path, gpa, .limited(64 * 1024));
    defer gpa.free(after);
    try t.expectEqualStrings(before, after);
    const installed_path = "extensions/installed/custom/" ++ custom_query;
    const copy = try config.dir.readFileAlloc(io, installed_path, gpa, .limited(4096));
    defer gpa.free(copy);
    try t.expectEqualStrings(good, copy);
    try expectScope(&active, text, 3, "type");

    var disabled = try settings.Config.changeExtensions(gpa, io, config.dir, .{ .disable = "custom" });
    defer disabled.deinit();
    try expectScope(&disabled, text, 3, "function.definition");
}

fn expectScope(config: *const settings.Config, text: []const u8, offset: u32, scope: []const u8) !void {
    const t = std.testing;
    const entry = config.languages.match("src/test.custom.zig") orelse return error.NoLanguage;
    const query = entry.query orelse return error.NoQuery;
    const spans = try query.highlight(t.allocator, t.io, text);
    defer t.allocator.free(spans);
    for (spans) |span| {
        if (span.start <= offset and offset < span.end) return t.expectEqualStrings(scope, span.scope);
    }
    return error.NoCapture;
}
