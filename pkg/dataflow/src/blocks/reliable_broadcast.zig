//! One FIFO per subscription. A write commits to all live queues or none.
const c = @import("../contracts/types.zig");
const graph = @import("../runtime/graph.zig");
const Node = graph.Node;
const Target = @import("../runtime/target.zig").Target;
const Source = @import("../runtime/links.zig").Source;

pub fn ReliableBroadcastBlock(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const block_name = "ReliableBroadcastBlock";
        node: Node,
        capacity: usize = undefined,
        input: Target(T) = undefined,
        first: ?*Subscriber = null,
        /// Observables propagate a failing observer to all peers; dedicated
        /// equipment branches instead isolate a failed destination.
        observable_source: ?*Source(T) = null,

        /// Stable graph-owned port. Unsubscribe closes it even for concurrent readers.
        pub const Subscriber = struct {
            node: Node,
            output: Source(T) = undefined,
            parent: *Self = undefined,
            bound: ?*Target(T) = null,
            next: ?*Subscriber = null,

            pub fn unsubscribe(self: *Subscriber) void {
                const g = self.node.graph;
                g.lock();
                defer g.unlock();
                self.output.disconnect();
                self.node.stop(.canceled, null);
                g.pump();
            }

            pub fn advance(n: *Node) bool {
                const sub: *Subscriber = @fieldParentPtr("node", n);
                if (sub.bound) |port| {
                    if (!port.open() and (n.active() or sub.output.ring.len > 0)) {
                        if (port.node.goal == .faulted) {
                            const err = port.node.completion.failures[0];
                            if (sub.parent.observable_source != null) sub.parent.node.stop(.faulted, err);
                            n.stop(.faulted, err);
                        } else n.stop(.canceled, null);
                    }
                }
                const moved = !n.aborting() and sub.output.route();
                if (n.goal == .faulted and sub.parent.observable_source != null)
                    sub.parent.node.stop(.faulted, n.completion.failures[0]);
                n.counters.queued = sub.output.ring.len;
                if (n.active() or !sub.output.finish()) return moved;
                n.counters.queued = 0;
                var slot = &sub.parent.first;
                while (slot.* != sub) slot = &slot.*.?.next;
                slot.* = sub.next;
                // Keep the closed port valid for borrowed handles, not its payload storage.
                n.graph.allocator.free(sub.output.ring.data);
                sub.output.ring.data = &.{};
                return true;
            }

            pub fn destroy(n: *Node) void {
                const sub: *Subscriber = @fieldParentPtr("node", n);
                sub.output.deinit();
                n.graph.allocator.destroy(sub);
            }
        };

        pub fn init(g: *graph.Graph, opts: c.Options) c.InitError!*Self {
            const self = try Node.init(Self, g, opts);
            errdefer g.allocator.destroy(self);
            self.capacity = opts.capacity;
            self.input = .{ .node = &self.node, .put = put, .admit = admit };
            self.node.path = reaches;
            self.node.close = close;
            try g.register(&self.node);
            return self;
        }

        pub fn subscribe(self: *Self) c.InitError!*Subscriber {
            return self.attach(null) catch |err| switch (err) {
                error.Cycle, error.DifferentGraph => unreachable,
                else => |e| return e,
            };
        }

        /// A dedicated subscriber. A failed or closed target cannot strand other branches.
        pub fn subscribeTo(self: *Self, dest: *Target(T)) (c.InitError || c.LinkError)!*Subscriber {
            return self.attach(dest);
        }

        fn attach(self: *Self, dest: ?*Target(T)) (c.InitError || c.LinkError)!*Subscriber {
            const g = self.node.graph;
            const sub = try Node.init(Subscriber, g, .{});
            errdefer g.allocator.destroy(sub);
            sub.parent = self;
            sub.output = try .init(&sub.node, self.capacity);
            errdefer sub.output.deinit();
            g.lock();
            defer g.unlock();
            if (!self.node.active() and self.observable_source == null) return error.Closed;
            if (dest) |port| {
                if (port.node.graph != g) return error.DifferentGraph;
                if (!port.open()) return error.Closed;
                if (port.node.reaches(&self.node)) return error.Cycle;
                _ = try sub.output.linkLocked(port, .{ .propagate_completion = true });
                sub.bound = port;
            }
            try g.registerLocked(&sub.node);
            if (sub.bound != null) sub.node.trace(.linked);
            sub.next = self.first;
            self.first = sub;
            if (!self.node.active()) {
                if (self.node.goal == .faulted) {
                    sub.node.stop(.faulted, self.node.completion.failures[0]);
                } else {
                    const upstream = self.observable_source.?;
                    if (upstream.retain and upstream.available()) {
                        sub.output.push(upstream.readLocked());
                        sub.node.counters.accepted += 1;
                    }
                    sub.node.stop(.completed, null);
                }
            }
            g.pump();
            return sub;
        }

        fn reaches(n: *Node, wanted: *Node) bool {
            const self: *Self = @fieldParentPtr("node", n);
            var it = self.first;
            while (it) |s| : (it = s.next) if (s.node.reaches(wanted)) return true;
            return false;
        }

        fn admit(port: *Target(T)) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            var it = self.first;
            var ready = false;
            while (it) |s| : (it = s.next) {
                if (!s.node.active()) continue;
                if (s.output.ring.full()) return .declined;
                ready = true;
            }
            return if (ready) .accepted else .declined;
        }
        fn put(port: *Target(T), value: T) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            var it = self.first;
            while (it) |s| : (it = s.next) {
                if (!s.node.active()) continue;
                s.output.push(value);
                s.node.counters.accepted += 1;
                const m = &s.node.counters;
                m.peak_queued = @max(m.peak_queued, s.output.ring.len);
                s.node.trace(.accepted);
            }
            self.node.counters.delivered += 1;
            return .accepted;
        }

        fn close(n: *Node) void {
            const self: *Self = @fieldParentPtr("node", n);
            const cause: ?anyerror = if (n.goal == .faulted) n.completion.failures[0] else null;
            var it = self.first;
            while (it) |s| : (it = s.next) s.node.stop(n.goal, cause);
        }

        pub fn advance(n: *Node) bool {
            const self: *Self = @fieldParentPtr("node", n);
            if (n.active() or self.first != null) return false;
            n.finish();
            return true;
        }

        pub fn destroy(n: *Node) void {
            const self: *Self = @fieldParentPtr("node", n);
            n.graph.allocator.destroy(self);
        }
    };
}
