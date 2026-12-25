//! Device producers and composite public ports. Sinks use ActionBlock.initWithHooks.
const Execution = @import("../runtime/execution.zig").Execution;
const Target = @import("../runtime/target.zig").Target;
const Source = @import("../runtime/links.zig").Source;
const Completion = @import("../contracts/completion.zig").Completion;

/// Runs one producer callback, with no artificial input port or caller-owned thread.
pub fn CustomSource(comptime T: type) type {
    return Execution(void, T, .producer);
}

/// Synchronous, nonblocking acceptance into an external queue. Runs under the
/// graph lock. Unlike a later action failure, an offer error faults the sender.
pub fn CustomTarget(comptime T: type) type {
    const graph = @import("../runtime/graph.zig");
    const c = @import("../contracts/types.zig");
    return struct {
        const Self = @This();
        pub const block_name = "CustomTarget";
        pub const Accept = *const fn (*anyopaque, T) anyerror!void;
        pub const Ready = *const fn (*anyopaque) bool;
        ready: ?Ready = null,
        node: graph.Node,
        input: Target(T) = undefined,
        callback: Accept = undefined,
        context: *anyopaque = undefined,

        pub fn init(g: *graph.Graph, callback: Accept, ctx: *anyopaque) c.InitError!*Self {
            return initWithReady(g, callback, ctx, null);
        }
        pub fn initWithReady(g: *graph.Graph, callback: Accept, ctx: *anyopaque, ready: ?Ready) c.InitError!*Self {
            const self = try graph.Node.init(Self, g, .{});
            errdefer g.allocator.destroy(self);
            self.input = .{ .node = &self.node, .put = put, .admit = admit };
            self.ready = ready;
            self.context = ctx;
            self.callback = callback;
            try g.register(&self.node);
            return self;
        }
        fn admit(port: *Target(T)) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            if (self.ready) |check| if (!check(self.context)) return .declined;
            return .accepted;
        }
        fn put(port: *Target(T), value: T) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            self.callback(self.context, value) catch |err| {
                port.offer_failure = err;
                port.node.stop(.faulted, err);
                return .permanently_declined;
            };
            return .accepted;
        }
        /// Call after the external queue has space again.
        pub fn notifyReady(self: *Self) void {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            g.pump();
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

/// Publish just the boundaries of a subgraph. Internal links control completion.
pub fn Propagator(comptime In: type, comptime Out: type) type {
    return struct {
        input: *Target(In),
        output: *Source(Out),
        completion: *Completion,

        pub fn complete(self: @This()) void {
            self.input.complete();
        }
        pub fn fault(self: @This(), cause: anyerror) void {
            self.input.node.fault(cause);
        }
        pub fn init(input: *Target(In), output: *Source(Out)) error{DifferentGraph}!@This() {
            if (input.node.graph != output.node.graph) return error.DifferentGraph;
            return .{ .input = input, .output = output, .completion = &output.node.completion };
        }
    };
}
