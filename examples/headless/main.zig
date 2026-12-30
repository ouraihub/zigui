const std = @import("std");
const fsm = @import("zigui_stateless");

const Event = union(enum) { finished: u32 };
const Job = struct { revision: u32, deliveries: usize = 0 };
const Machine = fsm.StateMachine(enum { rendering, ready }, Event, Job, .{});
const rules = Machine.define(.rendering, configure);

fn configure(d: *Machine.Definition) Machine.ConfigError!void {
    try d.permitIf(.rendering, .finished, .ready, isCurrent);
    try d.onEnter(.ready, deliver);
    try d.ignore(.ready, .finished);
}

fn isCurrent(job: *const Job, event: *const Event) bool {
    return job.revision == event.finished;
}

fn deliver(job: *Job, _: *const Machine.Transition) void {
    job.deliveries += 1;
}

pub fn main() !void {
    var job: Job = .{ .revision = 2 };
    var machine = try Machine.init(&rules, &job);
    if (try machine.tryFire(.{ .finished = 1 }) != .guard_rejected or
        machine.state() != .rendering or job.deliveries != 0) return error.StaleResultAccepted;

    if (try machine.fire(.{ .finished = 2 }) != .ok or
        machine.state() != .ready or job.deliveries != 1) return error.ResultNotDelivered;

    if (try machine.fire(.{ .finished = 2 }) != .ignored or
        job.deliveries != 1) return error.DuplicateDelivery;
    std.debug.print("revision={d} deliveries={d}\n", .{ job.revision, job.deliveries });
}
