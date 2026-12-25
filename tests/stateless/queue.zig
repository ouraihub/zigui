const t = @import("std").testing;
const fsm = @import("zigui_stateless");
const Event = union(enum) { x, y, missing, note: u8 };
const M = fsm.StateMachine(enum { a, b }, Event, Context, .{ .queue_capacity = 2 });
const Context = struct {
    machine: *M = undefined,
    mode: enum { normal, overflow, fail } = .normal,
    log: [32]u8 = undefined,
    len: usize = 0,
    failure: ?fsm.FireError = null,
    queued: usize = 0,

    fn mark(self: *Context, value: u8) void {
        self.log[self.len] = value;
        self.len += 1;
    }
    fn post(self: *Context, event: Event) void {
        const result = self.machine.fire(event) catch |err| {
            self.failure = err;
            return;
        };
        if (result == .queued) self.queued += 1;
    }
};

fn enterB(ctx: *Context, _: *const M.Transition) void {
    switch (ctx.mode) {
        .normal => ctx.post(.y),
        .overflow => {
            ctx.post(.{ .note = '1' });
            ctx.post(.{ .note = '2' });
            ctx.post(.{ .note = '!' });
        },
        .fail => {
            ctx.post(.missing);
            ctx.post(.{ .note = '!' });
        },
    }
    ctx.mark('B');
}
fn note(ctx: *Context, tr: *const M.Transition) void {
    if (tr.event.note == '1') ctx.post(.y);
    ctx.mark(tr.event.note);
}
fn mark(comptime c: u8) M.Action {
    return struct {
        fn run(ctx: *Context, _: *const M.Transition) void {
            ctx.mark(c);
        }
    }.run;
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permit(.a, .x, .b);
    try d.permit(.b, .y, .a);
    try d.internal(.b, .note, note);
    try d.onExit(.a, mark('a'));
    try d.onEnter(.a, mark('A'));
    try d.onExit(.b, mark('b'));
    try d.onEnter(.b, enterB);
    try d.onTransitionCompleted(mark('.'));
}
const definition = M.define(.a, configure);

test "QueuedEntryAProcessedAfterEnterB: finish entry and completion before next exit" {
    var ctx: Context = .{};
    var m = try M.init(&definition, &ctx);
    ctx.machine = &m;
    try t.expectEqual(.ok, try m.fire(.x));
    try t.expectEqualStrings("aB.bA.", ctx.log[0..ctx.len]);
    try t.expectEqual(1, ctx.queued);
    try t.expectEqual(.a, m.state());
}

test "FIFO preserves payload even when a callback reuses its slot; overflow keeps older items" {
    var ctx: Context = .{ .mode = .overflow };
    var m = try M.init(&definition, &ctx);
    ctx.machine = &m;
    _ = try m.fire(.x);
    try t.expectEqual(error.QueueFull, ctx.failure.?);
    try t.expectEqual(3, ctx.queued);
    try t.expectEqualStrings("aB.12bA.", ctx.log[0..ctx.len]);
    try t.expectEqual(.a, m.state());
}

test "queued failure propagates and clears pending work without rolling back" {
    var ctx: Context = .{ .mode = .fail };
    var m = try M.init(&definition, &ctx);
    ctx.machine = &m;
    try t.expectError(error.UnhandledTrigger, m.tryFire(.x));
    try t.expectEqual(.b, m.state());
    _ = try m.fire(.y);
    try t.expectEqualStrings("aB.bA.", ctx.log[0..ctx.len]);
}
