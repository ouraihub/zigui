const std = @import("std");
const fsm = @import("zigui_stateless");
const State = enum { active, created, paid, cancelled };
const Event = union(enum) { pay: u32, audit, cancel };
const Order = struct { due: u32, received: u32 = 0, audits: usize = 0 };
const Machine = fsm.StateMachine(State, Event, Order, .{});
const definition = Machine.define(.created, configure);

fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.substateOf(.created, .active);
    try d.substateOf(.paid, .active);
    try d.permit(.active, .cancel, .cancelled);
    try d.permitIf(.created, .pay, .paid, exactAmount);
    try d.onEnter(.paid, recordPayment);
    try d.internal(.paid, .audit, audit);
    try d.ignore(.cancelled, .pay);
}

fn exactAmount(order: *const Order, event: *const Event) bool {
    return order.due == event.pay;
}

fn recordPayment(order: *Order, transition: *const Machine.Transition) void {
    order.received = transition.event.pay;
}

fn audit(order: *Order, _: *const Machine.Transition) void {
    order.audits += 1;
}

pub fn main() !void {
    var order: Order = .{ .due = 120 };
    var machine = try Machine.init(&definition, &order);
    for ([_]Event{ .{ .pay = 50 }, .{ .pay = 120 }, .audit, .cancel, .{ .pay = 120 } }) |event| {
        const result = try machine.tryFire(event);
        std.debug.print("{s}: {s} -> {s}\n", .{
            @tagName(event), @tagName(result), @tagName(machine.state()),
        });
    }
    std.debug.print("received={d} audits={d}\n", .{ order.received, order.audits });
}
