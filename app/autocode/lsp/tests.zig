const std = @import("std");
const Controller = @import("client/controller.zig").Controller;
const View = @import("autocode_language_contract").State;
const settings = @import("autocode_settings");

test {
    _ = @import("session/session.zig");
    _ = @import("server/grants.zig");
    _ = @import("protocol/uri.zig");
    _ = @import("document/features.zig");
}

test "restricted workspaces cannot prepare or approve a language server" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const definition: settings.server_registry.Definition = .{
        .id = "fixture",
        .name = "Fixture",
        .source_id = "fixture",
        .languages = &.{"Fixture"},
        .language_ids = &.{.{ .language = "Fixture", .id = "fixture" }},
        .command = "never-installed-workspace-fixture.exe",
        .settings_key = "fixture",
    };
    var wake_target: u8 = 0;
    const ctx: Controller.Context = .{
        .gpa = t.allocator,
        .io = t.io,
        .waker = .{ .ptr = &wake_target, .wakeFn = struct {
            fn wake(_: *anyopaque) void {}
        }.wake },
        .allowed = false,
        .root = root,
        .root_inode = (try tmp.dir.stat(t.io)).inode,
        .server = .{ .definition = &definition, .language_id = "fixture", .path = null, .args = &.{}, .configuration = null, .initialization_options = null },
        .path = "main.fixture",
        .text = "non-executable fixture",
        .generation = 1,
    };
    var controller: Controller = .{ .runtime = .{ .env = &env, .config = tmp.dir, .exe = tmp.dir } };
    var view: View = .{};
    defer controller.reset(&view, t.allocator);
    var storage: [32]u8 = undefined;
    try t.expect(controller.beforeFrame(&view, ctx, &storage) == null);
    try t.expect(controller.preparation == null and controller.session == null);
    view.intent = .approve;
    controller.afterFrame(&view, ctx);
    try t.expect(view.intent == null and controller.preparation == null and controller.session == null);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "language-server-grants.json", .{}));
}

test "[integration] local zls honors authorization, definition, diagnostics and exit" {
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    var env = try t.environ.createMap(a);
    defer env.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try env.put("USERPROFILE", root);
    try env.put("LOCALAPPDATA", root);
    try env.put("APPDATA", root);
    const policy = @import("test_policy");
    const tool = @import("server/zls_test_tool.zig");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const zls = try tool.locate(arena.allocator(), io, &env, tmp.dir) orelse
        return policy.missing("local ZLS", "set AUTOCODE_TEST_ZLS or put zls.exe on PATH");
    try tool.checkVersion(a, io, &env, root, zls, policy.strict);
    const source = "const lib = @import(\"lib.zig\");\npub const result = lib.answer;\n";
    const broken = "pub const broken = ;\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib.zig", .data = "pub const answer = 42;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.zig", .data = broken });
    var config = try settings.Config.changeExtensions(a, io, tmp.dir, .{
        .install = .{ .path = "examples/extensions/zig" },
    });
    defer config.deinit();
    var server = config.languageServer("Zig") orelse return error.MissingZlsContribution;
    server.path = zls;
    var controller: Controller = .{ .runtime = .{ .env = &env, .config = tmp.dir, .exe = tmp.dir } };
    var view: View = .{};
    defer controller.reset(&view, a);
    var wake_target: u8 = 0;
    var ctx: Controller.Context = .{
        .gpa = a,
        .io = io,
        .waker = .{ .ptr = &wake_target, .wakeFn = struct {
            fn wake(_: *anyopaque) void {}
        }.wake },
        .root = root,
        .root_inode = (try tmp.dir.stat(io)).inode,
        .allowed = true,
        .server = server,
        .path = "main.zig",
        .text = source,
        .generation = 1,
    };
    var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const stages = .{ .approval, .denied, .approval, .ready };
    inline for (stages) |stage| {
        const until = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(12));
        while (view.status != stage) {
            _ = controller.beforeFrame(&view, ctx, &storage);
            if (view.status == .failed) {
                std.debug.print("Language service failed: {?}\n", .{view.notice});
                return error.LanguageServiceFailed;
            }
            pauseUntil(io, until) catch |err| {
                std.debug.print("waiting for {s}: current {s}\n", .{ @tagName(stage), @tagName(view.status) });
                return err;
            };
        }
        switch (stage) {
            .approval => {
                try t.expect(controller.session == null);
                view.intent = if (controller.plan != null and ctx.generation == 1) .decline else .approve;
            },
            .denied => {
                try t.expect(controller.session == null);
                controller.reset(&view, a);
                _ = controller.beforeFrame(&view, ctx, &storage);
                while (view.status == .preparing) {
                    _ = controller.beforeFrame(&view, ctx, &storage);
                    try pauseUntil(io, until);
                }
                try t.expect(view.status == .denied and controller.session == null);
                try controller.revoke(&view, a, io, "zig");
                ctx.generation = 2;
            },
            .ready => {},
            else => unreachable,
        }
        controller.afterFrame(&view, ctx);
    }
    view.definition = .{ .line = 1, .character = 24 };
    controller.afterFrame(&view, ctx);
    const definition_deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(12));
    const target = while (true) {
        if (controller.beforeFrame(&view, ctx, &storage)) |navigation| break navigation;
        if (view.notice != null) return error.DefinitionFailed;
        pauseUntil(io, definition_deadline) catch return error.DefinitionTimedOut;
    };
    try t.expectEqualStrings("lib.zig", target.targets[0].path);
    try t.expectEqual(@as(u32, 0), target.targets[0].point.line);

    ctx.path = "broken.zig";
    ctx.text = broken;
    ctx.generation += 1;
    const diagnostic_deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(12));
    while (view.diagnostics.len == 0) {
        _ = controller.beforeFrame(&view, ctx, &storage);
        if (view.status == .failed) return error.DiagnosticsFailed;
        pauseUntil(io, diagnostic_deadline) catch return error.DiagnosticsTimedOut;
    }
    const diagnostic = controller.results.diagnostics.?.items[0];
    try t.expectEqual(.@"error", diagnostic.severity);
    try t.expectEqual(@as(u32, 0), diagnostic.range.start.line);
    try t.expectEqual(.graceful, controller.session.?.shutdown());
    try controller.revoke(&view, a, io, "zig");
    try t.expect(controller.session == null);
}

fn pauseUntil(io: std.Io, until: std.Io.Timestamp) !void {
    if (std.Io.Timestamp.now(io, .awake).nanoseconds >= until.nanoseconds) return error.ZlsTimedOut;
    try io.sleep(.fromMilliseconds(10), .awake);
}
