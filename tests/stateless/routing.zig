const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const Stage = enum { draft, review, regional, pending, approved, declined };
const Event = union(enum) { submit, decide: i32, note: bool };
const M = fsm.StateMachine(Stage, Event, Application, .{});
const Application = struct {
    stage: Stage = .draft,
    path: [16]Stage = undefined,
    steps: usize = 0,
    completions: usize = 0,
    entries: usize = 0,
    exits: usize = 0,
    notes: usize = 0,
    final: ?Stage = null,
    machine: *M = undefined,
    queued: bool = false,
};

fn decide(_: *const Application, event: *const Event) Stage {
    return switch (event.decide) {
        0 => .pending,
        1 => .approved,
        else => .declined,
    };
}
fn valid(_: *const Application, event: *const Event) bool {
    return event.decide >= 0;
}
fn saveNote(_: *const Application, event: *const Event) bool {
    return event.note;
}
fn skipNote(_: *const Application, event: *const Event) bool {
    return !event.note;
}
fn record(a: *Application, _: *const M.Transition) void {
    a.notes += 1;
}
fn entered(a: *Application, _: *const M.Transition) void {
    a.entries += 1;
}
fn exited(a: *Application, _: *const M.Transition) void {
    a.exits += 1;
}
fn changed(a: *Application, _: *const M.Transition) void {
    a.path[a.steps] = a.stage;
    a.steps += 1;
}
fn completed(a: *Application, tr: *const M.Transition) void {
    a.completions += 1;
    a.final = tr.to;
}
fn schedule(a: *Application, _: *const M.Transition) void {
    const result = a.machine.fire(.{ .note = true }) catch return;
    a.queued = result == .queued;
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permit(.draft, .submit, .review);
    try d.initialTransition(.review, .regional);
    try d.initialTransition(.regional, .pending);
    try d.substateOf(.regional, .review);
    try d.substateOf(.pending, .regional);
    try d.onEnter(.review, schedule);
    try d.onEnter(.pending, entered);
    try d.onExit(.pending, exited);
    try d.internalIf(.pending, .note, record, saveNote);
    try d.ignoreIf(.pending, .note, skipNote);
    try d.permitDynamicIf(.pending, .decide, decide, valid);
    try d.onTransitioned(changed);
    try d.onTransitionCompleted(completed);
}
const workflow = M.define(.draft, configure);

test "submission reaches the initial leaf before processing events posted by parent entry" {
    var app: Application = .{};
    var m = try M.initExternal(&workflow, &app, &app.stage);
    app.machine = &m;
    _ = try m.fire(.submit);
    try t.expectEqualSlices(Stage, &.{ .review, .review, .review }, app.path[0..app.steps]);
    try t.expectEqual(.pending, app.stage);
    try t.expectEqual(1, app.completions);
    try t.expectEqual(.pending, app.final.?);
    try t.expect(app.queued);
    try t.expectEqual(1, app.notes);
    try t.expectEqual(.ignored, try m.fire(.{ .note = false }));
    try t.expectEqual(1, app.notes);
    try t.expectError(error.GuardRejected, m.fire(.{ .decide = -1 }));
    try t.expectEqual(0, app.exits);
    _ = try m.fire(.{ .decide = 0 });
    try t.expectEqual(1, app.exits);
    try t.expectEqual(2, app.entries);
    try t.expectEqual(.pending, app.stage);
    _ = try m.fire(.{ .decide = 1 });
    try t.expectEqual(.approved, app.stage);
    try t.expectEqual(.approved, m.state());
}

test "attach to saved business state, select alternative route, restore through same slot" {
    var app: Application = .{ .stage = .pending };
    var m = try M.initExternal(&workflow, &app, &app.stage);
    try t.expectEqual(.pending, m.state());
    var buf: [32]u8 = undefined;
    const saved = try m.snapshot(&buf);
    _ = try m.fire(.{ .decide = 2 });
    try t.expectEqual(.declined, app.stage);
    try m.restore(saved);
    try t.expectEqual(.pending, app.stage);
    try t.expectEqual(0, app.entries);
}

test "initial destination must be a direct child; dynamic targets are not guessed in DOT" {
    var d = M.Definition.init(.draft);
    try d.initialTransition(.review, .pending);
    try t.expectError(error.DuplicateInitialTransition, d.initialTransition(.review, .regional));
    try d.substateOf(.regional, .review);
    try d.substateOf(.pending, .regional);
    try t.expectError(error.InvalidInitialTransition, d.seal());
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try workflow.writeDot(&w);
    try t.expect(std.mem.find(u8, w.buffered(), "shape = \"diamond\"") != null);
    try t.expect(std.mem.find(u8, w.buffered(), "label=\"initial\"") != null);
}
