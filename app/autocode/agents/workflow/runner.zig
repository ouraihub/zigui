//! Headless owner for an explicitly submitted dependency graph. Workers only
//! publish Turn events. No worker touches another task's results or privileges.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const events = @import("autocode_agent_events");
const Session = @import("autocode_transcript").Session;
const Turn = @import("../execution/turn.zig").Turn;
const Selection = @import("../execution/managed.zig").Selection;
const plan = @import("plan.zig");

pub const Host = struct {
    env: *const std.process.Environ.Map,
    config: Io.Dir,
    root: []const u8,
    inode: Io.File.INode,
    context: *anyopaque,
    authorize: *const fn (*anyopaque) anyerror!void,
    route: *const fn (*anyopaque, events.Backend) anyerror!?Selection,
    accepted: *const fn (*anyopaque, u32) void,
};

const Signal = struct {
    io: Io,
    event: Io.Event = .unset,
    fn wake(raw: *anyopaque) void {
        const self: *Signal = @ptrCast(@alignCast(raw));
        self.event.set(self.io);
    }
};

const Slot = struct {
    worker: *Turn,
    session: Session,
    generation: u64,
    index: usize,

    fn start(host: Host, signal: *Signal, index: usize, schedule: *const plan.Schedule, gpa: Allocator) !Slot {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const prompt = try schedule.prompt(index, scratch.allocator());
        const backend = schedule.plan.tasks[index].backend;
        const source = try host.route(host.context, backend);
        var session = Session.init(gpa);
        errdefer session.deinit();
        const generation = try session.begin(prompt);
        const worker = try Turn.startWithSource(gpa, signal.io, .{ .ptr = signal, .wakeFn = Signal.wake }, host.env, backend, host.root, host.inode, prompt, source, host.config, null, null, .ask, null);
        if (source) |selection| host.accepted(host.context, selection.id);
        return .{ .worker = worker, .index = index, .session = session, .generation = generation };
    }

    fn deinit(self: *Slot) void {
        self.worker.deinit();
        self.session.deinit();
    }

    fn drain(self: *Slot, gpa: Allocator) !?Turn.Result {
        var items: [Turn.capacity]events.Event = undefined;
        const batch = self.worker.take(&items);
        defer for (items[0..batch.len]) |item| Turn.release(gpa, item);
        for (items[0..batch.len]) |item| {
            if (item == .native_id) continue;
            try self.session.apply(self.generation, item);
            if (item == .permission_requested) {
                const id = item.permission_requested.id;
                // The CLI has no interactive card. Never infer approval from trust.
                if (self.worker.reply(id, .deny)) {
                    try self.session.decide(self.generation, id, .deny);
                    _ = self.session.takeReply();
                }
            }
        }
        if (batch.result) |r| try self.session.apply(self.generation, .{ .done = r.outcome });
        return batch.result;
    }

    fn response(self: *const Slot, a: Allocator) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(a);
        for (self.session.transcript()) |*entry| {
            if (entry.* != .assistant) continue;
            // Card boundaries (including a tool interrupt) are not response bytes.
            try text.appendSlice(a, entry.text());
        }
        return text.toOwnedSlice(a);
    }
};

/// Returned text belongs to result_arena; IDs borrow the parsed plan. Only
/// this coordinator allocates from result_arena, never the worker threads.
pub fn execute(gpa: Allocator, io: Io, host: Host, schedule: *plan.Schedule, result_arena: Allocator) !void {
    var signal = Signal{ .io = io };
    // A shared wakeup is enough: drain every active slot after resetting it.
    var slots: [plan.max_parallel]?Slot = @splat(null);
    defer {
        for (&slots) |*slot| if (slot.*) |*job| job.worker.stop();
        for (&slots) |*slot| if (slot.*) |*job| job.deinit();
    }
    const interval: Io.Clock.Duration = .{ .clock = .awake, .raw = .fromSeconds(1) };
    var recheck = Io.Clock.Timestamp.fromNow(io, interval);
    while (true) {
        while (schedule.claim()) |index| {
            try host.authorize(host.context);
            for (&slots) |*slot| {
                if (slot.* != null) continue;
                slot.* = Slot.start(host, &signal, index, schedule, gpa) catch |err| {
                    schedule.finish(index, .failed, "", @errorName(err));
                    break;
                };
                break;
            } else unreachable;
        }
        if (schedule.active == 0) return;
        signal.event.waitTimeout(io, .{ .deadline = recheck }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return err,
        };
        signal.event.reset();
        if (!Io.Clock.Timestamp.now(io, .awake).compare(.lt, recheck)) {
            try host.authorize(host.context);
            recheck = Io.Clock.Timestamp.fromNow(io, interval);
        }
        for (&slots) |*slot| {
            const job = if (slot.*) |*active| active else continue;
            const result = job.drain(gpa) catch |err| {
                schedule.finish(job.index, .failed, "", @errorName(err));
                job.deinit();
                slot.* = null;
                continue;
            } orelse continue;
            const text = if (result.outcome == .completed) try job.response(result_arena) else "";
            const reason = if (result.failure) |failure| @tagName(failure.reason) else null;
            schedule.finish(job.index, result.outcome, text, reason);
            job.deinit();
            slot.* = null;
        }
    }
}
