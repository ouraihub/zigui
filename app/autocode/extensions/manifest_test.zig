//! Manifest acceptance: unknown and unrunnable fields are rejected, not ignored.
const std = @import("std");
const manifest = @import("manifest.zig");
const t = std.testing;
const base = "id = \"pack\"\nname = \"Pack\"\nversion = \"1.0.0\"\nschema_version = 1\n";

test "manifest rejects unknown and unrunnable fields instead of ignoring them" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try manifest.parse(a, base ++ "themes = [\"themes/a.json\"]\n");
    try t.expectEqualStrings("pack", parsed.id);
    try t.expectEqualStrings("themes/a.json", parsed.themes.?[0]);
    try t.expectError(error.UnsupportedPackage, manifest.parse(a, base ++ "[lib]\nkind = \"Rust\"\n"));
    try t.expectError(error.UnsupportedPackage, manifest.parse(a, base ++ "[debug_locators.z]\n"));
    try t.expectError(error.InvalidManifest, manifest.parse(a, base ++ "typo = 1\n"));
    try t.expectError(error.InvalidManifest, manifest.parse(a, base ++ "themes = 1.5\n"));
    try t.expectError(
        error.UnsupportedPackage,
        manifest.parse(a, "id = \"p\"\nname = \"P\"\nversion = \"1\"\nschema_version = 2\n"),
    );
    try t.expectError(error.InvalidManifest, manifest.parse(a, "id = \"Bad\"\nschema_version = 1\n"));
}

test "server manifest retains launch metadata and defaults" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const parsed = try manifest.parse(arena.allocator(), base ++
        \\[language_servers.zls]
        \\name = "Zig Language Server"
        \\languages = ["Zig", "ZON"]
        \\command = 'C:\Program Files\Zig\zls.exe'
        \\args = ["--stdio", ""]
        \\env = { ZIG_DEBUG = "1" }
        \\language_ids = { Zig = "zig-custom" }
        \\initialization_options = { toggles = [true, false], limit = 7 }
        \\settings_key = "zig_tools"
        \\
        \\[language_servers.json]
        \\name = "JSON Language Server"
        \\languages = ["JSON"]
        \\command = "/usr/local/bin/json-ls"
    );
    const servers = parsed.language_servers;
    try t.expectEqual(@as(usize, 2), servers.len);
    try t.expectEqualStrings("zls", servers[0].id);
    try t.expectEqualStrings("pack", servers[0].source_id);
    try t.expectEqualStrings("Zig Language Server", servers[0].name);
    try t.expectEqualStrings("C:\\Program Files\\Zig\\zls.exe", servers[0].command);
    try t.expectEqualStrings("--stdio", servers[0].args[0]);
    try t.expectEqualStrings("", servers[0].args[1]);
    try t.expectEqualStrings("ZIG_DEBUG", servers[0].env[0].name);
    try t.expectEqualStrings("1", servers[0].env[0].value);
    try t.expectEqualStrings("zig-custom", servers[0].languageId("Zig"));
    try t.expectEqualStrings("zon", servers[0].languageId("ZON"));
    try t.expectEqualStrings("", servers[0].languageId("zig"));
    try t.expectEqual(@as(i64, 7), servers[0].initialization_options.?.object.get("limit").?.integer);
    try t.expectEqualStrings("zig_tools", servers[0].settings_key);
    try t.expectEqualStrings("json", servers[1].settings_key);
    try t.expectEqual(@as(usize, 0), servers[1].args.len);
    try t.expectEqual(@as(usize, 0), servers[1].env.len);
    try t.expect(servers[1].initialization_options == null);
}

test "server manifest rejects malformed fields and relative executable paths" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = "[language_servers.zls]\nname = \"zls\"\nlanguages = [\"Zig\"]\n";
    const server = base ++ table ++ "command = \"zls\"\n";
    for ([_][]const u8{
        base ++ "language_servers = []\n",
        base ++ "[language_servers.bad_id]\n",
        base ++ "[language_servers.zls]\n",
        base ++ table,
        base ++ table ++ "command = './bin/zls'\n",
        base ++ table ++ "command = 'bin\\zls.exe'\n",
        base ++ table ++ "command = 'C:zls.exe'\n",
        base ++ table ++ "command = '/usr/local/bin/'\n",
        base ++ table ++ "command = 'zls --stdio'\n",
        base ++ table ++ "command = '\\\\.\\zls.exe'\n",
        base ++ "[language_servers.zls]\nname = 'zls'\nlanguages = []\ncommand = 'zls'\n",
        base ++ "[language_servers.zls]\nname = 'zls'\nlanguages = ['Zig', 'Zig']\ncommand = 'zls'\n",
        server ++ "args = [1]\n",
        server ++ "args = [\"\\u0000\"]\n",
        server ++ "language_ids = { Missing = 'zig' }\n",
        server ++ "language_ids = { Zig = '' }\n",
        server ++ "env = { FOO = false }\n",
        server ++ "env = { FOO = 'a', foo = 'b' }\n",
        server ++ "env = { 'Y=Z' = 'a' }\n",
        server ++ "settings_key = ' '\n",
        server ++ "transport = 'tcp'\n",
        server ++ "[language_servers.second]\nname = 'zls'\nlanguages = ['Zig']\ncommand = 'zls'\n",
        server ++ "[language_servers.zls]\n",
    }) |bad| try t.expectError(error.InvalidManifest, manifest.parse(a, bad));
}
