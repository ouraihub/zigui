const std = @import("std");
const fsm = @import("zigui_stateless");
const State = enum { off, group, sub, leaf };
const M = fsm.StateMachine(State, enum { start, restart }, Context, .{
    .check_reachability = false,
});
const Context = struct {
    state: State,
    log: *std.Io.Writer,

    fn get(ctx: *const Context) State {
        return ctx.state;
    }
    fn set(ctx: *Context, value: State) void {
        ctx.state = value;
        ctx.log.print(" write:{s}", .{@tagName(value)}) catch @panic("trace overflow");
    }
};

fn mark(comptime name: []const u8) M.Action {
    return struct {
        fn run(ctx: *Context, tr: *const M.Transition) void {
            ctx.log.print(" {s}:{s}>{s}@{s}", .{
                name, @tagName(tr.from), @tagName(tr.to), @tagName(ctx.state),
            }) catch @panic("trace overflow");
        }
    }.run;
}

pub fn compare(out: *std.Io.Writer) !void {
    for ([_]bool{ false, true }) |reentry| {
        var d = M.Definition.init(.off);
        try d.permit(.off, .start, .group);
        try d.permitReentry(.group, .restart);
        try d.substateOf(.sub, .group);
        try d.substateOf(.leaf, .sub);
        for ([_]State{ .group, .sub, .leaf }) |s| {
            try d.onEnter(s, mark("enter"));
            try d.onExit(s, mark("exit"));
        }
        if (!reentry) {
            try d.initialTransition(.group, .sub);
            try d.initialTransition(.sub, .leaf);
        }
        try d.onTransitioned(mark("to"));
        try d.onTransitionCompleted(mark("done"));
        try d.seal();
        var buf: [1024]u8 = undefined;
        var log = std.Io.Writer.fixed(&buf);
        var ctx: Context = .{ .state = if (reentry) .leaf else .off, .log = &log };
        var m = try M.initWithAccessors(&d, &ctx, .{ .get = Context.get, .set = Context.set });
        _ = try m.fire(if (reentry) .restart else .start);
        try out.print("{s}{s} final:{s}\n", .{
            if (reentry) "reentry" else "initial", log.buffered(), @tagName(ctx.state),
        });
    }
}
