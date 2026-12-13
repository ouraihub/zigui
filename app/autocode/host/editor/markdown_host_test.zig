//! Hidden desktop composition with isolated project data. No external browser or network.
const std = @import("std");
const t = std.testing;
const ui = @import("zigui_ui");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");
const click = @import("../../startup/startup_smoke.zig").clickWindow;

fn waitFor(app: *Workbench, name: []const u8, image: bool) !void {
    const deadline = std.Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(5));
    while (true) {
        app.window.frame();
        for (app.window.ctx.nodes.items) |node| {
            if (!std.mem.eql(u8, node.name orelse continue, name)) continue;
            if ((node.content == .image) == image) return;
        }
        if (std.Io.Timestamp.now(t.io, .awake).nanoseconds >= deadline.nanoseconds)
            return error.MarkdownViewTimedOut;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "Markdown desktop gates local images, clears stale pixels and routes relative links" {
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "docs");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var pm = try ui.Pixmap.init(a, 32, 16);
    defer pm.deinit(a);
    pm.fill(0xff11aaff);
    const bytes = try ui.png.encode(a, pm);
    defer a.free(bytes);
    for ([_][]const u8{ "icon x.png", ".env.png" }) |path|
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = bytes });
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "docs/test.svg",
        .data = "<svg viewBox=\"0 0 32 12\"><rect width=\"32\" height=\"12\"/></svg>",
    });
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "docs/index.md",
        .data = "[Read next](other.md#second)\n\n![PNG fixture](../icon%20x.png)\n\n" ++
            "![Private fixture](../.env.png)\n\n![SVG fixture](test.svg)\n\n" ++
            "![Remote fixture](https://example.test/not-requested.png)",
    });
    const filler: [55][8]u8 = @splat("filler\n\n".*);
    const flat: [440]u8 = @bitCast(filler);
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "docs/other.md",
        .data = "# First\n\n" ++ flat ++ "# [Second](../a.txt#L2)",
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    var cfg = try @import("autocode_settings").Config.load(a, t.io, null);
    defer cfg.deinit();
    cfg.general.auto_update = false;
    cfg.general.trust_all_worktrees = false;
    var text = try ui.FakeText.init(a);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{
        .allocator = a,
        .config = &cfg,
        .window = &window,
        .io = t.io,
        .log = .disabled,
        .shell = .{ .locale = .en },
    };
    try window.init(a, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{
        .visible = false,
        .gpu = null,
        .size = .{ .w = 1024, .h = 640 },
    });
    window.frame_hooks = .{
        .ptr = &app,
        .before = Workbench.beforeFrame,
        .after = Workbench.afterFrame,
    };
    defer window.deinit();
    defer app.deinit();
    app.open(root);
    app.openPreview("docs/index.md", null);
    app.shell.workspace.show_source = false;
    try waitFor(&app, "PNG fixture", false);
    try t.expect(app.markdown_host.images.job == null);
    try click(&window, "Read next");
    try t.expectEqualStrings("docs/index.md", app.selected.?);
    cfg.general.trust_all_worktrees = true;
    trust.settingsChanged(&app);
    try waitFor(&app, "PNG fixture", true);
    try waitFor(&app, "SVG fixture", true);
    for (window.ctx.nodes.items) |node| {
        const name = node.name orelse continue;
        if (std.mem.eql(u8, name, "PNG fixture")) {
            try t.expectEqual(@as(u32, 32), node.content.image.w);
            try t.expectEqual(@as(u32, 16), node.content.image.h);
            try t.expectEqual(@as(u32, 0xff11aaff), node.content.image.pixels[0]);
        }
        if (std.mem.eql(u8, name, "SVG fixture"))
            try t.expectEqual(@as(u32, 12), node.content.image.h);
        if (std.mem.eql(u8, name, "Private fixture") or std.mem.eql(u8, name, "Remote fixture"))
            try t.expect(node.content != .image);
    }
    cfg.general.trust_all_worktrees = false;
    trust.settingsChanged(&app);
    try waitFor(&app, "PNG fixture", false);
    try t.expectEqual(@as(usize, 0), app.markdown_host.images.pixels);
    cfg.general.trust_all_worktrees = true;
    trust.settingsChanged(&app);
    try click(&window, "Read next");
    try waitFor(&app, "Second", false);
    try t.expectEqualStrings("docs/other.md", app.selected.?);
    for (window.ctx.nodes.items) |node| {
        if (std.mem.eql(u8, node.name orelse continue, "markdown-document")) {
            try t.expect(window.ctx.scrollOffset(node.id).y > 0);
            break;
        }
    } else return error.MissingViewport;
    try click(&window, "Second");
    try t.expectEqualStrings("a.txt", app.selected.?);
    const deadline = std.Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(3));
    while (app.shell.workspace.preview == .loading) {
        if (std.Io.Timestamp.now(t.io, .awake).nanoseconds >= deadline.nanoseconds)
            return error.SourceTimedOut;
        try t.io.sleep(.fromMilliseconds(5), .awake);
        Workbench.beforeFrame(&app);
    }
    try t.expectEqual(@as(usize, 1), app.shell.workspace.navigation.?.line);
}
