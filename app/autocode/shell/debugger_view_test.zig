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
