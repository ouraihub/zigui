const std = @import("std");
const fsm = @import("zigui_stateless");
const Io = std.Io;
const S = enum { A, B, C };
const T = enum { X, Y };
const M = fsm.StateMachine(S, T, usize, .{ .check_reachability = false });
fn yes(_: *const usize, _: *const T) bool {
    return true;
}
fn no(_: *const usize, _: *const T) bool {
    return false;
}
fn open(_: *const usize, _: *const T, _: Io) M.GuardTask {
    return .{ .any_future = null, .result = true };
}
fn count(ctx: *usize, _: *const M.Transition) void {
    ctx.* += 1;
}
fn note(ctx: *usize, _: *const M.Transition, _: Io) M.Task {
    ctx.* += 10;
    return .{ .any_future = null, .result = {} };
}
fn select(_: *const usize, _: *const T, _: Io) M.SelectorTask {
    return .{ .any_future = null, .result = .B };
}
pub fn compare(out: *Io.Writer, io: Io) !void {
    var n: usize = 0;
    {
        var d = M.Definition.init(.A);
        try d.permitIfAsync(.A, .X, .C, open);
        try d.permitIf(.A, .X, .B, yes);
        try d.seal();
        var m = try M.init(&d, &n);
        var task = m.fireAsync(io, .X);
        _ = try task.await(io);
        try out.print("mixed:{s}\n", .{@tagName(m.state())});
    }
    {
        var d = M.Definition.init(.A);
        try d.permit(.A, .X, .B);
        try d.onTransitioned(count);
        try d.onTransitionedAsync(note);
        try d.seal();
        var m = try M.init(&d, &n);
        if (m.fire(.X)) |_| return error.ExpectedAsyncRequired else |err| {
            if (err != error.AsyncRequired) return err;
        }
        try out.print("rejected:{s}:{d}\n", .{ @tagName(m.state()), n });
    }
    {
        var d = M.Definition.init(.A);
        try d.permitDynamicAsync(.A, .X, select);
        try d.onEnterAsync(.B, note);
        try d.onTransitionCompleted(count);
        try d.seal();
        var m = try M.init(&d, &n);
        _ = try m.fire(.X);
        try out.print("dynamic:{s}:{d}\n", .{ @tagName(m.state()), n });
    }
    {
        var d = M.Definition.init(.A);
        try d.permitAll(.A, .X, .B, &.{
            .{ .condition = .{ .sync = no }, .name = "one" },
            .{ .condition = .{ .sync = no }, .description = "two" },
        });
        try d.seal();
        const m = try M.init(&d, &n);
        var report: M.Diagnostics = undefined;
        _ = try m.canFireDetailed(.X, &report);
        try out.writeAll("blocked");
        for (report.unmet().?) |name| try out.print(":{s}", .{name});
        try out.writeByte('\n');
    }
    {
        var d = M.Definition.init(.A);
        try d.ignore(.A, .Y);
        try d.permitAll(.A, .X, .B, &.{.{
            .condition = .{ .sync = yes },
            .description = "allowed",
        }});
        try d.onEnterFrom(.B, .X, count);
        try d.describeHook(.{ .description = "entered" });
        try d.seal();
        var buf: [2048]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try d.writeDot(&w);
        try graph(out, "DOT", w.buffered());
        w = .fixed(&buf);
        try d.writeMermaid(&w, .LR);
        try graph(out, "Mermaid", w.buffered());
    }
}
fn graph(out: *Io.Writer, name: []const u8, bytes: []const u8) !void {
    try out.print("{s}:", .{name});
    for (bytes) |c| try out.writeByte(if (c == '\n') '|' else c);
    try out.writeByte('\n');
}
