//! Cross-layer coverage for extension themes rendered in the desktop workspace.
const std = @import("std");
const ui = @import("zigui_ui");
const Workspace = @import("autocode_shell").Workspace;

test "Zig preview renders built-in and imported syntax colors without reparsing" {
    const t = std.testing;
    const Config = @import("autocode_settings").Config;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var zig = try Config.changeExtensions(t.allocator, t.io, tmp.dir, .{
        .install = .{ .path = "examples/extensions/zig" },
    });
    defer zig.deinit();
    var config = try Config.changeExtensions(t.allocator, t.io, tmp.dir, .{
        .install = .{ .path = "examples/extensions/catppuccin" },
    });
    defer config.deinit();
    const line = "const url = \"https://example.test\"; // note";
    var workspace: Workspace = .{ .status = .ready, .preview = .{ .lines = &.{line} } };
    defer workspace.deinit(t.allocator);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 600, .h = 320 } });
    defer tester.deinit();
    const view = ui.View.init(&workspace, struct {
        fn draw(model: *Workspace, c: *ui.Context) void {
            model.document(c, .en, 200);
        }
    }.draw);
    for ([_][]const u8{ "src/main.zig", "build.zon" }) |path| {
        workspace.selection = path;
        workspace.source = line;
        workspace.language_name = "Zig";
        const language = config.languages.match(path) orelse return error.MissingLanguage;
        const query = language.query orelse return error.MissingQuery;
        const spans = try query.highlight(t.allocator, t.io, line);
        defer t.allocator.free(spans);
        workspace.source_spans = spans;
        for ([_]struct { theme: []const u8, keyword: u24, string: u24, comment: u24 }{
            .{ .theme = "autocode Light", .keyword = 0x5b43e8, .string = 0x15803d, .comment = 0x6b7280 },
            .{ .theme = "autocode Dark", .keyword = 0x8b7cf6, .string = 0x34d399, .comment = 0x92929a },
            .{ .theme = "Catppuccin Mocha", .keyword = 0xcba6f7, .string = 0xa6e3a1, .comment = 0x9399b2 },
        }) |case| {
            const prefs = config.projectNamedTheme(case.theme) orelse return error.MissingTheme;
            tester.ctx.theme = prefs.theme;
            workspace.syntax = prefs.syntax;
            tester.frame(view);
            var keyword = false;
            var string = false;
            var comment = false;
            for (tester.ctx.nodes.items) |node| if (node.content == .canvas) {
                for (node.content.canvas.shapes.items) |shape| if (shape == .text) {
                    const run = shape.text;
                    const eql = std.mem.eql;
                    if (eql(u8, run.str, "const")) keyword =
                        std.meta.eql(run.color, ui.Color.hex(case.keyword));
                    if (eql(u8, run.str, "\"https://example.test\"")) string =
                        std.meta.eql(run.color, ui.Color.hex(case.string));
                    if (eql(u8, run.str, "// note")) comment =
                        std.meta.eql(run.color, ui.Color.hex(case.comment));
                };
            };
            try t.expect(keyword and string and comment);
        }
        workspace.language_name = null;
        workspace.source_spans = &.{};
        tester.frame(view);
        try t.expect((try tester.node(line)).content == .text);
    }
}
