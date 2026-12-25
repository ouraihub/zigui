const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");

test {
    _ = @import("configuration.zig");
    _ = @import("events.zig");
    _ = @import("formats.zig");
    _ = @import("phone.zig");
    _ = @import("queue.zig");
    _ = @import("routing.zig");
    _ = @import("callbacks.zig");
    _ = @import("async.zig");
    _ = @import("compatibility.zig");
}

const State = enum(u16) { group = 9, a = 1000, b = 2, other = 7, c = 88 };
const Event = enum { next, leave, back, reset, block, ping, retry, select, missing };
const M = fsm.StateMachine(State, Event, Trace, .{ .queue_capacity = 0 });
const Trace = struct {
    machine: *M = undefined,
    log: [64]u8 = undefined,
    used: usize = 0,
    last: ?fsm.FireResult = null,
    nested_fire: ?fsm.FireError = null,
    nested_restore: bool = false,
    incorrect_state: bool = false,

    fn mark(self: *Trace, c: u8) void {
        self.log[self.used] = c;
        self.used += 1;
    }

    fn expect(self: *Trace, expected: []const u8) !void {
        try t.expectEqualStrings(expected, self.log[0..self.used]);
        try t.expect(!self.incorrect_state);
        self.used = 0;
    }
};

fn action(comptime c: u8) M.Action {
    return struct {
        fn run(trace: *Trace, tr: *const M.Transition) void {
            const expected: State = if (tr.event.* == .reset)
                .a
            else if (std.ascii.isLower(c)) tr.from else tr.to;
            if (trace.machine.state() != expected) trace.incorrect_state = true;
            trace.mark(c);
        }
    }.run;
}

fn nested(trace: *Trace, _: *const M.Transition) void {
    trace.mark('i');
    _ = trace.machine.fire(.next) catch |err| blk: {
        trace.nested_fire = err;
        break :blk .ignored;
    };
    trace.machine.restore("") catch |err| {
        trace.nested_restore = err == error.Reentrant;
    };
}

fn result(trace: *Trace, _: *const Event, value: fsm.FireResult) void {
    trace.last = value;
    trace.mark('.');
}

fn reject(_: *const Trace, _: *const Event) bool {
    return false;
}

fn configure(d: *M.Definition) M.ConfigError!void {
    try d.substateOf(.a, .group);
    try d.substateOf(.b, .group);
    try d.substateOf(.c, .other);
    try d.permit(.a, .next, .b);
    try d.permit(.group, .leave, .c);
    try d.permitIf(.b, .leave, .a, reject);
    try d.permit(.c, .back, .a);
    try d.permit(.group, .block, .c);
    try d.ignore(.a, .block);
    try d.permit(.group, .select, .a);
    try d.internal(.group, .ping, nested);
    try d.permitReentry(.group, .reset);
    try d.permitReentry(.a, .retry);
    try d.onTransitioned(action('T'));
    try d.onTransitionCompleted(action('D'));
    try d.onResult(result);
    const states = [_]State{ .group, .a, .b, .other, .c };
    inline for (states, "gaboc", "GABOC") |s, exit, enter| {
        try d.onExit(s, action(exit));
        try d.onEnter(s, action(enter));
    }
}
const definition = M.define(.a, configure);

test "keep common ancestor; fall back after rejected guard; cross both roots" {
    var trace: Trace = .{};
    var m = try M.init(&definition, &trace);
    trace.machine = &m;
    try t.expect(m.isInState(.group));
    try t.expectEqual(.ok, try m.fire(.next));
    try trace.expect("aTBD.");
    try t.expect(try m.canFire(.leave));
    try t.expectEqual(.ok, try m.fire(.leave));
    try trace.expect("bgTOCD.");
    try t.expect(m.isInState(.other));
    try t.expect(!m.isInState(.group));
    try t.expectEqual(.ok, try m.fire(.back));
    try trace.expect("coTGAD.");
}

test "reentry of leaf and inherited reentry of parent are distinct from recursive fire" {
    var trace: Trace = .{};
    var m = try M.init(&definition, &trace);
    trace.machine = &m;
    try t.expectEqual(.internal, try m.fire(.ping));
    try trace.expect("i.");
    try t.expectEqual(error.Reentrant, trace.nested_fire.?);
    try t.expect(trace.nested_restore);
    try t.expectEqual(.a, m.state());
    try t.expectEqual(.ok, try m.fire(.retry));
    try trace.expect("aTAD.");
    try t.expectEqual(.ok, try m.fire(.reset));
    try trace.expect("agTGD.");
    try t.expectEqual(.group, m.state());
    try t.expectEqual(.ok, try m.fire(.select));
    try trace.expect("TAD.");
}

test "ignore masks parent, inherited target already active, strict and non-strict results" {
    var trace: Trace = .{};
    var m = try M.init(&definition, &trace);
    trace.machine = &m;
    try t.expect(try m.canFire(.block));
    try t.expectEqual(.ignored, try m.fire(.block));
    try t.expectEqual(.ignored, try m.fire(.select));
    try t.expectEqual(.ignored, trace.last.?);
    try t.expectError(error.UnhandledTrigger, m.fire(.missing));
    try t.expectEqual(.not_permitted, try m.tryFire(.missing));
    try t.expectEqual(.not_permitted, trace.last.?);
    try t.expectEqual(.a, m.state());
    try trace.expect("....");
    var buf: [9]Event = undefined;
    const allowed = try m.permittedTriggers(&buf);
    const expected = [_]Event{ .next, .leave, .reset, .block, .ping, .retry, .select };
    try t.expectEqualSlices(Event, &expected, allowed);
    try t.expectError(error.BufferTooSmall, m.permittedTriggers(buf[0..1]));
}
