//! Bundled language integration checks.
const std = @import("std");
const settings = @import("autocode_settings");
const page_mod = @import("autocode_shell").extensions_page;
const Host = @import("extension_host.zig").Host;
const bundled = @import("extension_catalog.zig").bundled;

test "bundled languages highlight representative syntax and resolve local servers" {
    const t = std.testing;
    var cfg = t.tmpDir(.{});
    defer cfg.cleanup();
    var host: Host = .init(t.allocator, t.io, cfg.dir);
    defer host.deinit();
    var page: page_mod.Page = .{};
    defer page.deinit();
    const ids = .{ "c-cpp", "csharp", "python", "typescript", "css", "svelte", "astro", "tailwindcss" };
    inline for (ids) |id| {
        for (bundled, &host.bundled_paths) |item, *path| {
            if (std.mem.eql(u8, item.row.id, id)) path.* = "examples/extensions/" ++ id;
        }
        var installed = host.handle(&page, .en, .{ .install = id }, null) orelse {
            std.debug.print("{s}: {s}\n", .{ id, page.notice orelse "missing catalog entry" });
            return error.LanguageInstallFailed;
        };
        installed.config.deinit();
    }
    var config = try settings.Config.load(t.allocator, t.io, cfg.dir);
    defer config.deinit();
    const Case = struct { path: []const u8, name: []const u8, text: []const u8, token: []const u8, scope: []const u8 };
    for ([_]Case{
        .{ .path = "main.c", .name = "C", .text = "int answer(void) { return 42; }", .token = "answer", .scope = "function" },
        .{ .path = "main.c++", .name = "C++", .text = "namespace demo { auto value = R\"(text)\"; }", .token = "namespace", .scope = "keyword" },
        .{ .path = "Greeter.cs", .name = "C#", .text = "class Greeter { int Answer() => 42; }", .token = "Answer", .scope = "function" },
        .{ .path = "greet.py", .name = "Python", .text = "def greet():\n    return 42\n", .token = "greet", .scope = "function" },
        .{ .path = "user.mts", .name = "TypeScript", .text = "interface User { name: string }", .token = "User", .scope = "type" },
        .{ .path = "view.tsx", .name = "TSX", .text = "const view = <Panel title=\"Hi\" />;", .token = "Panel", .scope = "type.tag" },
        .{ .path = "style.pcss", .name = "CSS", .text = ".card { color: #f00; }", .token = "color", .scope = "property" },
        .{ .path = "card.svelte", .name = "Svelte", .text = "{#snippet item(label: string)}<button>{label}</button>{/snippet}", .token = "item", .scope = "function" },
        .{ .path = "page.astro", .name = "Astro", .text = "---\nconst props = Astro.props;\n---\n<Card server:defer />", .token = "server:defer", .scope = "attribute.directive" },
    }) |case| {
        errdefer std.debug.print("Language fixture: {s}\n", .{case.path});
        const entry = config.matchLanguage(case.path) orelse return error.NoLanguage;
        try t.expectEqualStrings(case.name, entry.definition.name);
        const query = entry.query orelse return error.NoQuery;
        const spans = try query.highlight(t.allocator, t.io, case.text);
        defer t.allocator.free(spans);
        const at = std.mem.indexOf(u8, case.text, case.token).?;
        for (spans) |span| {
            if (span.start <= at and at < span.end) {
                try t.expectEqualStrings(case.scope, span.scope);
                break;
            }
        } else return error.NoCapture;
    }
    try t.expectEqualStrings("cpp", config.languageServer("C++").?.language_id);
    try t.expectEqualStrings("astro", config.languageServer("Astro").?.language_id);
    const tailwind = config.language_servers.resolve(config.lsp_settings, "TSX", &.{"tailwindcss-language-server"}) orelse return error.NoTailwind;
    try t.expectEqualStrings("typescriptreact", tailwind.language_id);
}
