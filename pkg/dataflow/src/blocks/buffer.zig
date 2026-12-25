//! FIFO sources retain declined items. Retaining sources use one non-consuming slot.
const c = @import("../contracts/types.zig");
const graph = @import("../runtime/graph.zig");
const Node = graph.Node;
const Target = @import("../runtime/target.zig").Target;
const Source = @import("../runtime/links.zig").Source;

pub fn BufferBlock(comptime T: type) type {
    return Storage(T, .fifo);
}

pub fn Storage(comptime T: type, comptime policy: enum { fifo, latest, once }) type {
    return struct {
        const Self = @This();
        pub const block_name = switch (policy) {
            .fifo => "BufferBlock",
            .latest => "BroadcastBlock",
            .once => "WriteOnceBlock",
        };
        node: Node,
        input: Target(T) = undefined,
        output: Source(T) = undefined,

        pub fn init(g: *graph.Graph, opts: c.Options) c.InitError!*Self {
            return initClone(g, opts, null);
        }
        /// Clone is a pure, nonblocking value projection, not a resource allocator.
        pub fn initClone(
            g: *graph.Graph,
            opts: c.Options,
            clone: ?*const fn (T) T,
        ) c.InitError!*Self {
            if (policy == .fifo and clone != null) return error.InvalidOptions;
            const self = try Node.init(Self, g, opts);
            errdefer g.allocator.destroy(self);
            self.input = .{ .node = &self.node, .put = put, .admit = admit };
            self.output = try .init(&self.node, if (policy == .fifo) opts.capacity else 1);
            errdefer self.output.deinit();
            self.output.retain = policy != .fifo;
            self.output.clone = clone;
            try g.register(&self.node);
            return self;
        }
        fn admit(port: *Target(T)) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            return if (policy == .fifo and self.output.ring.full()) .declined else .accepted;
        }
        fn put(port: *Target(T), value: T) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            self.output.push(value);
            port.node.counters.queued = self.output.ring.len;
            if (policy == .once) self.node.stop(.completed, null);
            return .accepted;
        }
        pub fn advance(n: *Node) bool {
            const self: *Self = @fieldParentPtr("node", n);
            const moved = !n.aborting() and self.output.route();
            n.counters.queued = self.output.ring.len;
            if (!n.active() and self.output.finish()) {
                n.counters.queued = self.output.ring.len;
                return true;
            }
            return moved;
        }
        pub fn destroy(n: *Node) void {
            const self: *Self = @fieldParentPtr("node", n);
            self.output.deinit();
            n.graph.allocator.destroy(self);
        }
    };
}
