const std = @import("std");
const fsm = @import("zigui_stateless");
const Io = std.Io;
const State = enum { root, a, b, c };
const Event = enum { go, finish, other, audit };
const Stage = enum {
    none,
    activate,
    guard,
    exit,
    entry,
    transitioned,
    completed,
    audit,
    deactivate,
};
const Trace = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,
    current: State = .a,
    fail: Stage = .none,

    fn add(self: *Trace, word: []const u8) void {
        self.buffer[self.len] = ' ';
        self.len += 1;
        self.append(word);
    }

    fn append(self: *Trace, word: []const u8) void {
        @memcpy(self.buffer[self.len..][0..word.len], word);
        self.len += word.len;
    }

    fn write(self: *Trace, out: *Io.Writer, name: []const u8) !void {
        try out.print("{s}{s} final:{s}\n", .{
            name, self.buffer[0..self.len], @tagName(self.current),
        });
    }
};

fn nested(comptime immediate: bool, out: *Io.Writer) !void {
    const Ctx = struct {
        const Self = @This();
        const Nested = fsm.StateMachine(State, Event, Self, .{
            .firing_mode = if (immediate) .immediate else .queued,
        });
        machine: *Nested = undefined,
        trace: Trace = .{},
        failed: bool = false,

        fn get(ctx: *const Self) State {
            return ctx.trace.current;
        }
        fn set(ctx: *Self, s: State) void {
            ctx.trace.current = s;
            ctx.trace.add("write:");
            ctx.trace.append(@tagName(s));
        }
        fn recordLifecycle(comptime name: []const u8) Nested.LifecycleAction {
            return struct {
                fn run(ctx: *Self) void {
                    ctx.trace.add(name);
                }
            }.run;
        }
        fn record(comptime name: []const u8) Nested.Action {
            return struct {
                fn run(ctx: *Self, tr: *const Nested.Transition) void {
                    ctx.trace.add(name);
                    if (name[name.len - 1] == ':') ctx.trace.append(@tagName(tr.to));
                }
            }.run;
        }
        fn again(ctx: *Self, _: *const Nested.Transition) void {
            _ = ctx.machine.fire(.finish) catch {
                ctx.failed = true;
                return;
            };
            ctx.trace.add("after:");
            ctx.trace.append(@tagName(ctx.trace.current));
        }
        fn configure(d: *Nested.Definition) Nested.ConfigError!void {
            try d.substateOf(.a, .root);
            try d.substateOf(.b, .root);
            try d.onActivate(.root, recordLifecycle("+root"));
            try d.onActivate(.a, recordLifecycle("+a"));
            try d.onDeactivate(.root, recordLifecycle("-root"));
            try d.onDeactivate(.a, recordLifecycle("-a"));
            try d.onExit(.root, record("exit:root"));
            try d.onExit(.a, record("exit:a"));
            try d.permit(.a, .go, .b);
            try d.onEnter(.b, record("enter:b"));
            try d.onEnterFrom(.b, .go, again);
            try d.onEnterFrom(.b, .other, record("wrong"));
            try d.onExit(.b, record("exit:b"));
            try d.permit(.b, .finish, .c);
            try d.onEnter(.c, record("enter:c"));
            try d.onTransitioned(record("to:"));
            try d.onTransitionCompleted(record("done:"));
        }
    };
    const rules = Ctx.Nested.define(.a, Ctx.configure);
    var ctx: Ctx = .{};
    var m = try Ctx.Nested.initWithAccessors(&rules, &ctx, .{ .get = Ctx.get, .set = Ctx.set });
    ctx.machine = &m;
    try m.activate();
    try m.activate();
    try m.deactivate();
    _ = try m.fire(.go);
    if (ctx.failed) return error.NestedFireFailed;
    try ctx.trace.write(out, if (immediate) "Immediate" else "Queued");
}

const M = fsm.StateMachine(enum { a, b }, Event, AsyncContext, .{});
const AsyncContext = struct {
    trace: Trace,
    machine: *M = undefined,

    fn step(ctx: *AsyncContext, stage: Stage, io: Io) fsm.CallbackError!void {
        try io.checkCancel();
        ctx.trace.add(@tagName(stage));
        ctx.trace.append(":");
        ctx.trace.append(@tagName(ctx.machine.state()));
        if (stage == ctx.trace.fail) return error.CallbackFailed;
    }
};

fn guard(ctx: *const AsyncContext, _: *const Event, io: Io) M.GuardTask {
    return io.async(struct {
        fn run(c: *const AsyncContext, scheduler: Io) fsm.CallbackError!bool {
            // Record evaluation without changing the application state used by the guard.
            try c.machine.context.step(.guard, scheduler);
            return true;
        }
    }.run, .{ ctx, io });
}
fn life(comptime stage: Stage) M.AsyncLifecycle {
    return struct {
        fn run(ctx: *AsyncContext, io: Io) M.Task {
            return io.async(AsyncContext.step, .{ ctx, stage, io });
        }
    }.run;
}
fn action(comptime stage: Stage) M.AsyncAction {
    return struct {
        fn run(ctx: *AsyncContext, _: *const M.Transition, io: Io) M.Task {
            return io.async(AsyncContext.step, .{ ctx, stage, io });
        }
    }.run;
}
fn sync(comptime name: []const u8) M.Action {
    return struct {
        fn run(ctx: *AsyncContext, _: *const M.Transition) void {
            ctx.trace.add(name);
        }
    }.run;
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.onActivateAsync(.a, life(.activate));
    try d.permitIfAsync(.a, .go, .b, guard);
    try d.onExitAsync(.a, action(.exit));
    try d.onEnter(.b, sync("first"));
    try d.onEnterFromAsync(.b, .go, action(.entry));
    try d.onEnter(.b, sync("last"));
    try d.internalAsync(.b, .audit, action(.audit));
    try d.onDeactivateAsync(.b, life(.deactivate));
    try d.onTransitionedAsync(action(.transitioned));
    try d.onTransitioned(sync("sync"));
    try d.onTransitionCompletedAsync(action(.completed));
}
fn runAsync(m: *M, io: Io) !void {
    var start = m.activateAsync(io);
    try start.await(io);
    var go = m.fireAsync(io, .go);
    _ = try go.await(io);
    var audit = m.fireAsync(io, .audit);
    _ = try audit.await(io);
    var stop = m.deactivateAsync(io);
    try stop.await(io);
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &stdout.interface;
    try nested(false, out);
    try nested(true, out);
    try @import("hierarchy.zig").compare(out);
    const rules = M.define(.a, configure);
    for ([_]Stage{ .none, .guard, .exit, .entry, .completed }) |fail| {
        var ctx: AsyncContext = .{ .trace = .{ .fail = fail } };
        var m = try M.init(&rules, &ctx);
        ctx.machine = &m;
        runAsync(&m, init.io) catch |err| switch (err) {
            error.CallbackFailed => ctx.trace.add("failed"),
            else => return err,
        };
        ctx.trace.current = if (m.state() == .a) .a else .b;
        try ctx.trace.write(out, @tagName(fail));
    }
    try @import("compatibility.zig").compare(out, init.io);
    try out.flush();
}
