const t = @import("std").testing;
const ui = @import("zigui_ui");
const State = @import("debugger_view.zig").State;

const Harness = struct {
    state: State = .{ .open = true, .eligible = true },

    fn draw(self: *@This(), c: *ui.Context) void {
        _ = self.state.drawDock(c, .en, c.size.h, false, false);
        self.state.drawDialogs(c, .en);
    }
};

test "debugger deadline schedules a frame with no visible panel" {
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 300, .h = 200 } });
    defer tester.deinit();
    const state: State = .{ .deadline = 120 };
    tester.ctx.time_ms = 100;
    state.schedule(&tester.ctx);
    try t.expectEqual(@as(?u32, 20), tester.ctx.frame_after_ms);
    tester.ctx.time_ms = 121;
    state.schedule(&tester.ctx);
    try t.expectEqual(@as(?u32, 1), tester.ctx.frame_after_ms);
}

test "debugger panel separates browsing from launch and hides stale or private inspection" {
    var scene: Harness = .{};
    defer scene.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 320, .h = 600 } });
    defer tester.deinit();
    const view = ui.View.init(&scene, Harness.draw);
    tester.frame(view);
    try tester.click("New Debug Session");
    try t.expect(scene.state.request == null);
    try tester.expectText("No debug configurations. Use Launch to set one up.");
    try tester.click("Launch");
    try tester.expectText("Target path relative to workspace");
    try tester.click("Browse for debug target");
    try t.expect(scene.state.request == .pick_target and scene.state.setup);
    scene.state.request = null;
    try tester.click("Start");
    try t.expect(scene.state.request == .prepare and !scene.state.setup);
    scene.state.request = null;
    scene.state.status = .breakpoint;
    scene.state.inspection.thread = 5;
    scene.state.inspection.variables[0] = .{};
    scene.state.inspection.variables[0].name.set("counter");
    scene.state.inspection.variables[0].value.set("4");
    scene.state.inspection.variable_count = 1;
    tester.frame(view);
    try tester.click("Variables");
    try tester.expectText("counter = 4");
    scene.state.hide_payloads = true;
    tester.frame(view);
    try t.expect(!tester.has("counter = 4"));
    scene.state.hide_payloads = false;
    scene.state.inspection.clearStopped();
    scene.state.status = .running;
    tester.frame(view);
    try t.expect(!tester.has("counter = 4"));
}

test "debugger panel selects another session without requesting a launch" {
    var scene: Harness = .{};
    defer scene.state.deinit();
    scene.state.sessions[0] = .{ .title = "first.exe (LLDB DAP)", .status = .running };
    scene.state.sessions[1] = .{ .title = "second.exe (CodeLLDB)", .status = .build_failed };
    scene.state.selected = 0;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 360, .h = 600 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&scene, Harness.draw));
    try tester.click("Switch debug session");
    try tester.click("2 · second.exe (CodeLLDB)");
    try t.expectEqual(@as(?usize, 1), scene.state.select);
    try t.expect(scene.state.request == null);
}

test "debugger panel requires an adapter before attaching and hides private arguments" {
    var scene: Harness = .{};
    defer scene.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    const view = ui.View.init(&scene, Harness.draw);
    scene.state.setup = true;
    scene.state.launcher.mode = .attach;
    scene.state.launcher.allowed = true;
    scene.state.launcher.rows = &.{
        .{ .title = "fixture.exe 42", .detail = "bin/fixture.exe", .command_line = "fixture.exe --case=smoke", .index = 0 },
    };
    tester.frame(view);
    try tester.expectText("fixture.exe --case=smoke");
    try tester.click("fixture.exe 42");
    try t.expect(scene.state.request == null);
    try tester.click("Select Debugger");
    try tester.expectText("LLDB DAP");
    try tester.expectText("CodeLLDB");
    try tester.expectText("Python (debugpy)");
    try tester.expectText("Go (Delve)");
    try tester.expectText("JavaScript (Node.js)");
    try tester.click("C# (NetCoreDbg)");
    tester.frame(view);
    try tester.expectText("NetCoreDbg executable path (optional)");
    try t.expect(scene.state.request == null);
    try t.expect(scene.state.launcher.attach_adapter == .dotnet);
    scene.state.hide_payloads = true;
    tester.frame(view);
    try tester.expectText("bin/fixture.exe");
    try t.expect(!tester.has("fixture.exe --case=smoke"));
    try tester.click("fixture.exe 42");
    try t.expect(scene.state.request == .launcher_choice and scene.state.launcher.choice == 0);
}

test "debugger panel reaches processes after the first 128 rows" {
    const std = @import("std");
    var rows: [130]@import("debugger_launcher.zig").Row = undefined;
    var names: [rows.len][32]u8 = undefined;
    for (&rows, &names, 0..) |*row, *name, i| row.* = .{ .title = try std.fmt.bufPrint(name, "fixture.exe {d}", .{1000 + i}), .index = i };
    var scene: Harness = .{ .state = .{ .open = true, .setup = true, .launcher = .{ .mode = .attach, .allowed = true, .rows = &rows, .attach_adapter = .llvm } } };
    defer scene.state.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&scene, Harness.draw));
    tester.key(.up, .{});
    try tester.click("fixture.exe 1129");
    try t.expectEqual(@as(?usize, 129), scene.state.launcher.choice);
}

test "debugger panel launch lists registered profiles without enabling an incompatible launch" {
    var scene: Harness = .{};
    defer scene.state.deinit();
    scene.state.setup = true;
    scene.state.launcher.mode = .launch;
    scene.state.launcher.allowed = true;
    scene.state.setLaunchChoices(State.Adapter.Set.initMany(&.{ .llvm, .codelldb }), .codelldb);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&scene, Harness.draw));
    try t.expectEqual(State.Adapter.codelldb, scene.state.adapter);
    try tester.click("Choose debug adapter");
    try tester.expectText("LLDB DAP");
    try tester.expectText("C# (NetCoreDbg)");
    try tester.click("Python (debugpy)");
    try tester.expectText("Python interpreter path (optional)");
    try tester.click("Start");
    try t.expect(scene.state.request == null and scene.state.setup);
    scene.state.setLaunchChoices(State.Adapter.Set.initOne(.python), .python);
    tester.frame(ui.View.init(&scene, Harness.draw));
    try tester.click("Start");
    try t.expect(scene.state.request == .prepare);
}

test "debugger panel browser launch asks for a local page and browser instead of a script" {
    var scene: Harness = .{};
    defer scene.state.deinit();
    scene.state.setup = true;
    scene.state.launcher.mode = .launch;
    scene.state.launcher.allowed = true;
    scene.state.setLaunchChoices(State.Adapter.Set.initMany(&.{ .node, .browser }), .node);
    scene.state.source = "main.ts";
    scene.state.launcher.server_tasks = &.{"Start local site"};
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&scene, Harness.draw));
    try tester.click("Choose debug adapter");
    try tester.click("Browser (Chrome / Edge)");
    try tester.expectText("Local page URL");
    try tester.click("Development server task");
    try tester.click("Start local site");
    try t.expectEqual(@as(?usize, 0), scene.state.launcher.server_task);
    try tester.expectText("Browse for Chrome or Edge");
    try tester.expectText("Breakpoint line (optional)");
    try tester.click("Save to debug.json");
    try t.expect(scene.state.setup and scene.state.request == .save_browser_profile);
    try t.expect(!tester.has("Browser debug port"));
    try t.expect(!tester.has("Target path relative to workspace"));
}
