//! Fixed worker cohort. A supervisor joins it even when no owner is waiting yet.
const std = @import("std");
const c = @import("../contracts/types.zig");
const Queue = @import("queue.zig").Queue;
const Node = @import("graph.zig").Node;

pub fn Executor(comptime T: type) type {
    return struct {
        const Self = @This();
        const Item = struct { sequence: u64, value: T };
        const Work = *const fn (*Node, u64, T) anyerror!void;
        node: *Node,
        inbox: Queue(Item),
        threads: []std.Thread,
        supervisor: std.Thread,
        joined: bool = false,
        work: Work,
        quantum: ?usize,
        cleanup: ?*const fn (*Node, ?anyerror) void = null,
        failure: ?Item = null,

        /// Workers can only receive work after the owner publishes the node.
        pub fn start(self: *Self, node: *Node, opts: c.Options, work: Work) c.InitError!void {
            const g = node.graph;
            const threads = try g.allocator.alloc(std.Thread, opts.max_concurrency);
            errdefer g.allocator.free(threads);
            self.* = .{
                .node = node,
                .inbox = try .init(g.allocator, g.io, opts.capacity),
                .threads = threads,
                .supervisor = undefined,
                .work = work,
                .quantum = opts.max_messages_per_task,
            };
            errdefer self.inbox.deinit();
            var started: usize = 0;
            errdefer {
                self.inbox.close();
                for (threads[0..started]) |thread| thread.join();
            }
            for (threads) |*thread| {
                thread.* = if (opts.scheduler) |backend|
                    try backend.spawn(backend.context, worker, self)
                else
                    try std.Thread.spawn(.{}, worker, .{@as(*anyopaque, self)});
                started += 1;
            }
            self.supervisor = try std.Thread.spawn(.{}, supervise, .{self});
        }
        fn supervise(self: *Self) void {
            for (self.threads) |thread| thread.join();
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            if (self.cleanup) |end| {
                const cause: ?anyerror = if (self.node.goal == .faulted) self.node.completion.failures[0] else null;
                g.unlock();
                end(self.node, cause);
                g.lock();
            }
            self.joined = true;
            g.pump();
        }
        fn worker(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const n = self.node;
            const g = n.graph;
            var remaining = self.quantum orelse 0;
            while (self.inbox.take()) |item| {
                g.lock();
                const m = &n.counters;
                m.queued -= 1;
                if (n.aborting()) {
                    m.dropped += 1;
                    g.unlock();
                    continue;
                }
                m.running += 1;
                m.peak_running = @max(m.peak_running, m.running);
                n.trace(.started);
                g.unlock();
                const begin = std.Io.Timestamp.now(g.io, .awake);
                const result = self.work(n, item.sequence, item.value);
                const end = std.Io.Timestamp.now(g.io, .awake);
                g.lock();
                m.processing_ns += begin.durationTo(end).nanoseconds;
                m.running -= 1;
                n.trace(.returned);
                if (result) |_| {} else |err| {
                    if (!n.aborting()) {
                        self.failure = item;
                        n.stop(.faulted, err);
                    } else if (n.goal == .faulted and err != error.Canceled) {
                        n.recordFailure(err);
                    }
                }
                const yield_now = remaining == 1;
                if (yield_now) {
                    remaining = self.quantum.?;
                    m.worker_yields += 1;
                } else if (remaining != 0) remaining -= 1;
                g.pump();
                g.unlock();
                if (yield_now) std.Thread.yield() catch |err| n.fault(err);
            }
        }
        /// Caller holds the graph lock and has counted running and retained outputs.
        pub fn submit(self: *Self, v: T) void {
            const m = &self.node.counters;
            self.inbox.post(.{ .sequence = m.accepted, .value = v }) catch unreachable;
            m.queued += 1;
            m.peak_queued = @max(m.peak_queued, m.queued);
        }
        pub fn deinit(self: *Self) void {
            self.inbox.deinit();
            self.node.graph.allocator.free(self.threads);
        }
    };
}
