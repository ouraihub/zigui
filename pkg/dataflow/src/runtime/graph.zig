//! One lock serializes admission, reservations and routing; callbacks run outside it.
const std = @import("std");
const c = @import("../contracts/types.zig");
const Completion = @import("../contracts/completion.zig").Completion;
const Io = std.Io;
const Diagnostics = @import("../contracts/diagnostics.zig");

pub const Deferred = struct {
    next: ?*Deferred = null,
    step: *const fn (*Deferred, *Node) bool,
    destroy: *const fn (*Deferred, *Node) void,
};

pub const Graph = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    first: ?*Node = null,
    next_id: usize = 1,
    stopped: bool = false,
    trace: ?c.Trace = null,
    diagnostics: ?Diagnostics.Sink = null,

    /// Use a thread-safe allocator and Io. Keep this value at its final address.
    pub fn init(a: std.mem.Allocator, io: Io) Graph {
        return .{ .allocator = a, .io = io };
    }
    pub fn lock(g: *Graph) void {
        g.mutex.lockUncancelable(g.io);
    }
    pub fn unlock(g: *Graph) void {
        g.mutex.unlock(g.io);
    }
    /// Registration is atomic: no partially initialized node is visible.
    pub fn register(g: *Graph, n: *Node) error{Closed}!void {
        g.lock();
        defer g.unlock();
        try g.registerLocked(n);
        g.pump();
    }
    pub fn registerLocked(g: *Graph, n: *Node) error{Closed}!void {
        if (g.stopped) return error.Closed;
        n.id = g.next_id;
        g.next_id += 1;
        n.next = g.first;
        g.first = n;
        n.trace(.created);
        if (n.initially_canceled) n.stop(.canceled, null);
    }
    /// Every successful step consumes, transfers or finalizes something.
    pub fn pump(g: *Graph) void {
        var progress = true;
        while (progress) {
            progress = false;
            var it = g.first;
            while (it) |n| : (it = n.next) {
                if (!n.completion.finished()) {
                    if (n.drainOffers()) progress = true;
                    if (n.advance(n)) progress = true;
                }
            }
        }
        g.changed.broadcast(g.io);
    }
    /// Stop a branch atomically before any completion propagation runs.
    pub fn cancelStages(g: *Graph, nodes: []const *Node) error{DifferentGraph}!void {
        for (nodes) |n| if (n.graph != g) return error.DifferentGraph;
        g.lock();
        defer g.unlock();
        for (nodes) |n| n.stop(.canceled, null);
        g.pump();
    }
    /// Abort all nodes together. No link can turn a canceled peer into success.
    pub fn cancel(g: *Graph) void {
        g.lock();
        defer g.unlock();
        g.stopped = true;
        var it = g.first;
        while (it) |n| : (it = n.next) n.stop(.canceled, null);
        g.pump();
    }
    /// Lifecycle owner only. External calls must have stopped before destruction.
    pub fn deinit(g: *Graph) void {
        g.cancel();
        var it = g.first;
        while (it) |n| : (it = n.next) if (n.join) |join| join(n);
        while (g.first) |n| {
            g.first = n.next;
            n.destroy(n);
        }
        g.* = undefined;
    }
};

pub const Node = struct {
    graph: *Graph,
    id: usize = 0,
    next: ?*Node = null,
    completion: Completion = .{},
    token: c.Token = .{},
    goal: c.Status = .completed,
    counters: c.Metrics = .{},
    advance: *const fn (*Node) bool,
    destroy: *const fn (*Node) void,
    join: ?*const fn (*Node) void = null,
    close: ?*const fn (*Node) void = null,
    path: ?*const fn (*Node, *Node) bool = null,
    offers: ?*Deferred = null,
    external_limit: usize = 0,
    initially_canceled: bool = false,
    visiting: bool = false,
    discard_sink: bool = false,
    name_format: []const u8 = "{0} Id={1}",
    type_name: []const u8 = "Node",

    pub fn reaches(n: *Node, wanted: *Node) bool {
        if (n == wanted) return true;
        if (n.visiting) return false;
        n.visiting = true;
        defer n.visiting = false;
        return if (n.path) |path| path(n, wanted) else false;
    }

    pub fn init(comptime Owner: type, g: *Graph, opts: c.Options) c.InitError!*Owner {
        if (opts.scheduler != null and !@hasField(Owner, "executor")) return error.InvalidOptions;
        if (opts.max_messages_per_task == 0 or (opts.max_messages_per_task != null and !@hasField(Owner, "executor"))) return error.InvalidOptions;
        if (opts.max_concurrency != 1 and !@hasField(Owner, "executor"))
            return error.InvalidOptions;
        if (!opts.greedy and !@hasField(Owner, "groups")) return error.InvalidOptions;
        if (opts.max_groups != null and !@hasField(Owner, "groups")) return error.InvalidOptions;
        if (opts.capacity == 0 or opts.max_concurrency == 0 or opts.max_groups == 0)
            return error.InvalidOptions;
        const block = try g.allocator.create(Owner);
        block.* = .{ .node = .{
            .graph = g,
            .name_format = opts.name_format,
            .type_name = if (@hasDecl(Owner, "block_name")) Owner.block_name else @typeName(Owner),
            .initially_canceled = opts.initially_canceled,
            .external_limit = opts.capacity,
            .token = .{ .graph = g },
            .advance = Owner.advance,
            .destroy = Owner.destroy,
            .path = if (@hasField(Owner, "output") and @FieldType(Owner, "output") != void) struct {
                fn visit(node: *Node, wanted: *Node) bool {
                    const parent: *Owner = @fieldParentPtr("node", node);
                    return parent.output.reaches(wanted);
                }
            }.visit else null,
        } };
        return block;
    }

    pub fn describe(n: *const Node, buffer: []u8) error{ NoSpaceLeft, InvalidFormat }![]u8 {
        var out: std.Io.Writer = .fixed(buffer);
        var rest = n.name_format;
        while (rest.len != 0) {
            const i = std.mem.indexOfAny(u8, rest, "{}") orelse rest.len;
            out.writeAll(rest[0..i]) catch return error.NoSpaceLeft;
            rest = rest[i..];
            if (rest.len == 0) break;
            if (rest.len >= 2 and rest[0] == rest[1]) {
                out.writeByte(rest[0]) catch return error.NoSpaceLeft;
                rest = rest[2..];
                continue;
            }
            if (rest.len < 3 or rest[0] != '{' or rest[2] != '}') return error.InvalidFormat;
            switch (rest[1]) {
                '0' => out.writeAll(n.type_name) catch return error.NoSpaceLeft,
                '1' => out.print("{d}", .{n.id}) catch return error.NoSpaceLeft,
                else => return error.InvalidFormat,
            }
            rest = rest[3..];
        }
        return out.buffered();
    }
    pub fn snapshot(n: *Node) Diagnostics.Snapshot {
        n.graph.lock();
        defer n.graph.unlock();
        return .{ .id = n.id, .status = n.completion.status(), .goal = n.goal, .metrics = n.counters };
    }

    pub fn drainOffers(n: *Node) bool {
        var progress = false;
        var slot = &n.offers;
        while (slot.*) |item| {
            if (item.step(item, n)) {
                slot.* = item.next;
                item.destroy(item, n);
                progress = true;
            } else slot = &item.next;
        }
        return progress;
    }

    pub fn metrics(n: *Node) c.Metrics {
        n.graph.lock();
        defer n.graph.unlock();
        return n.counters;
    }
    pub fn trace(n: *Node, event: c.Trace.Event) void {
        if (n.graph.trace) |t| t.record(t.context, n.id, event);
        const kind: ?Diagnostics.Event = switch (event) {
            .created => .created,
            .linked => .linked,
            .unlinked => .unlinked,
            else => null,
        };
        if (kind) |diagnostic| if (n.graph.diagnostics) |sink| sink.record(sink.context, diagnostic, .{
            .id = n.id,
            .status = n.completion.status(),
            .goal = n.goal,
            .metrics = n.counters,
        });
    }
    pub fn active(n: *Node) bool {
        return n.completion.status() == .active;
    }
    pub fn aborting(n: *Node) bool {
        return n.goal != .completed;
    }
    pub fn complete(n: *Node) void {
        n.request(.completed, null);
    }
    pub fn cancel(n: *Node) void {
        n.request(.canceled, null);
    }
    pub fn fault(n: *Node, err: anyerror) void {
        n.request(.faulted, err);
    }
    fn request(n: *Node, goal: c.Status, err: ?anyerror) void {
        const g = n.graph;
        g.lock();
        defer g.unlock();
        n.stop(goal, err);
        g.pump();
    }
    /// Locked. Graceful close may still be interrupted by an execution fault.
    pub fn stop(n: *Node, goal: c.Status, err: ?anyerror) void {
        if (n.discard_sink and goal != .canceled) return;
        if (n.completion.finished() or n.aborting()) return;
        if (goal != .completed) {
            n.token.requested.store(true, .release);
            n.goal = goal;
            if (err) |e| n.recordFailure(e);
        }
        if (!n.active() and goal == .completed) return;
        n.completion.state.store(.completing, .release);
        // Aborting an in-progress drain must also interrupt owned child queues.
        if (n.close) |close| close(n);
    }
    pub fn recordFailure(n: *Node, err: anyerror) void {
        n.counters.errors += 1;
        const done = &n.completion;
        if (done.count < done.failures.len) {
            done.failures[done.count] = err;
            done.count += 1;
        }
    }
    /// Locked. No writer can mutate errors after the release store.
    pub fn finish(n: *Node) void {
        _ = n.drainOffers();
        n.completion.state.store(n.goal, .release);
        n.trace(switch (n.goal) {
            .completed => .completed,
            .faulted => .faulted,
            .canceled => .canceled,
            else => unreachable,
        });
        n.completion.event.set(n.graph.io);
        if (n.graph.diagnostics) |sink| sink.record(sink.context, .snapshot, .{
            .id = n.id,
            .status = n.completion.status(),
            .goal = n.goal,
            .metrics = n.counters,
        });
    }
};
