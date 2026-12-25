// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
const fsm = @import("zigui_stateless");
const Io = @import("std").Io;

pub const State = enum { a, b, c };
pub const Pair = struct { first: i32, second: i32 };
pub const Triple = struct { first: i32, second: i32, third: i32 };
pub const Event = union(enum) { x, one: i32, two: Pair, three: Triple };
pub const Context = struct {
    choose_b: bool = false,
    exits: usize = 0,
    entries: usize = 0,
    from_entries: usize = 0,
    transitioned: usize = 0,
    completed: usize = 0,
};
pub const Machine = fsm.StateMachine(State, Event, Context, .{});

pub fn chooseByContext(ctx: *const Context, _: *const Event) State {
    return if (ctx.choose_b) .b else .c;
}
pub fn chooseB(_: *const Context, _: *const Event) State {
    return .b;
}
pub fn chooseOne(_: *const Context, event: *const Event) State {
    return if (event.one == 1) .b else .c;
}
pub fn chooseTwo(_: *const Context, event: *const Event) State {
    const p = event.two;
    return if (p.first == 1 and p.second == 2) .c else .b;
}
pub fn chooseThree(_: *const Context, event: *const Event) State {
    const p = event.three;
    return if (p.first == 1 and p.second == 2 and p.third == 3) .c else .b;
}
pub fn guardOne(_: *const Context, event: *const Event) bool {
    return event.one == 1;
}
pub fn guardTwo(_: *const Context, event: *const Event) bool {
    const p = event.two;
    return p.first == 1 and p.second == 2;
}
pub fn guardThree(_: *const Context, event: *const Event) bool {
    const p = event.three;
    return p.first == 1 and p.second == 2 and p.third == 3;
}
pub fn countExit(ctx: *Context, _: *const Machine.Transition) void {
    ctx.exits += 1;
}
pub fn countEntry(ctx: *Context, _: *const Machine.Transition) void {
    ctx.entries += 1;
}
pub fn countFromEntry(ctx: *Context, _: *const Machine.Transition) void {
    ctx.from_entries += 1;
}
pub fn countTransition(ctx: *Context, _: *const Machine.Transition) void {
    ctx.transitioned += 1;
}
pub fn countCompleted(ctx: *Context, _: *const Machine.Transition) void {
    ctx.completed += 1;
}

pub fn asyncA(_: *const Context, _: *const Event, io: Io) Machine.SelectorTask {
    return io.async(struct {
        fn run(_: Io) fsm.CallbackError!State {
            return .a;
        }
    }.run, .{io});
}
pub fn asyncB(_: *const Context, _: *const Event, io: Io) Machine.SelectorTask {
    return io.async(struct {
        fn run(_: Io) fsm.CallbackError!State {
            return .b;
        }
    }.run, .{io});
}
pub fn asyncByContext(ctx: *const Context, _: *const Event, io: Io) Machine.SelectorTask {
    return io.async(struct {
        fn run(value: bool, _: Io) fsm.CallbackError!State {
            return if (value) .b else .c;
        }
    }.run, .{ ctx.choose_b, io });
}
pub fn asyncOne(_: *const Context, event: *const Event, io: Io) Machine.SelectorTask {
    return io.async(struct {
        fn run(value: i32, _: Io) fsm.CallbackError!State {
            return if (value == 1) .b else .c;
        }
    }.run, .{ event.one, io });
}
pub fn asyncTwo(_: *const Context, event: *const Event, io: Io) Machine.SelectorTask {
    return io.async(struct {
        fn run(value: Pair, _: Io) fsm.CallbackError!State {
            return if (value.first == 1 and value.second == 2) .c else .b;
        }
    }.run, .{ event.two, io });
}
pub fn asyncThree(_: *const Context, event: *const Event, io: Io) Machine.SelectorTask {
    return io.async(struct {
        fn run(value: Triple, _: Io) fsm.CallbackError!State {
            return if (value.first == 1 and value.second == 2 and value.third == 3) .c else .b;
        }
    }.run, .{ event.three, io });
}
pub fn asyncFail(_: *const Context, _: *const Event, io: Io) Machine.SelectorTask {
    return io.async(struct {
        fn run(_: Io) fsm.CallbackError!State {
            return error.CallbackFailed;
        }
    }.run, .{io});
}
pub fn asyncEntry(ctx: *Context, _: *const Machine.Transition, io: Io) Machine.Task {
    return io.async(struct {
        fn run(c: *Context) fsm.CallbackError!void {
            c.entries += 1;
        }
    }.run, .{ctx});
}
pub fn asyncExit(ctx: *Context, _: *const Machine.Transition, io: Io) Machine.Task {
    return io.async(struct {
        fn run(c: *Context) fsm.CallbackError!void {
            c.exits += 1;
        }
    }.run, .{ctx});
}
pub fn asyncTransition(ctx: *Context, _: *const Machine.Transition, io: Io) Machine.Task {
    return io.async(struct {
        fn run(c: *Context) fsm.CallbackError!void {
            c.transitioned += 1;
        }
    }.run, .{ctx});
}
