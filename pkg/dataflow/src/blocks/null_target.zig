//! Attaching this target last explicitly discards unmatched values.
const graph = @import("../runtime/graph.zig");
const Target = @import("../runtime/target.zig").Target;
const c = @import("../contracts/types.zig");

pub fn NullTarget(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const block_name = "NullTarget";
        node: graph.Node,
        input: Target(T) = undefined,
        pub fn init(g: *graph.Graph) c.InitError!*Self {
            const self = try graph.Node.init(Self, g, .{});
            errdefer g.allocator.destroy(self);
            self.node.discard_sink = true;
            self.input = .{ .node = &self.node, .put = discard };
            try g.register(&self.node);
            return self;
        }
        fn discard(port: *Target(T), _: T) c.Offer {
            port.node.counters.dropped += 1;
            return .accepted;
        }
        pub fn advance(n: *graph.Node) bool {
            if (n.active()) return false;
            n.finish();
            return true;
        }
        pub fn destroy(n: *graph.Node) void {
            const self: *Self = @fieldParentPtr("node", n);
            n.graph.allocator.destroy(self);
        }
    };
}
