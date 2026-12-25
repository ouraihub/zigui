//! Batch ownership is by value: output never references a reused accumulator.
const c = @import("../contracts/types.zig");
const graph = @import("../runtime/graph.zig");
const Node = graph.Node;
const Target = @import("../runtime/target.zig").Target;
const Source = @import("../runtime/links.zig").Source;

pub fn Batch(comptime T: type, comptime size: usize) type {
    return struct {
        items: [size]T = undefined,
        len: usize = 0,
        pub fn slice(self: *const @This()) []const T {
            return self.items[0..self.len];
        }
        pub fn add(self: *@This(), value: T) void {
            self.items[self.len] = value;
            self.len += 1;
        }
    };
}

pub fn BatchBlock(comptime T: type, comptime size: usize) type {
    if (size == 0) @compileError("empty batch");
    return struct {
        const Self = @This();
        pub const block_name = "BatchBlock";
        pub const Output = Batch(T, size);
        node: Node,
        input: Target(T) = undefined,
        output: Source(Output) = undefined,
        current: Output = .{},
        opts: c.Options = undefined,
        groups: usize = 0,

        pub fn init(g: *graph.Graph, opts: c.Options) c.InitError!*Self {
            if (opts.capacity < size) return error.InvalidOptions;
            const self = try Node.init(Self, g, opts);
            errdefer g.allocator.destroy(self);
            self.opts = opts;
            self.input = .{ .node = &self.node, .put = put, .admit = admit };
            // Reserve one group per possible TriggerBatch, not just full batches.
            self.output = try .init(&self.node, opts.capacity);
            errdefer self.output.deinit();
            self.output.removed = removed;
            try g.register(&self.node);
            return self;
        }
        fn removed(n: *Node, batch: Output) void {
            n.counters.queued -= batch.len;
        }
        fn admit(port: *Target(T)) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            if (!self.opts.greedy) return .postponed;
            return if (port.node.counters.queued == self.opts.capacity) .declined else .accepted;
        }
        fn put(port: *Target(T), value: T) c.Offer {
            const self: *Self = @fieldParentPtr("node", port.node);
            self.current.add(value);
            port.node.counters.queued += 1;
            if (self.current.len == size) self.emit();
            return .accepted;
        }
        fn emit(self: *Self) void {
            self.output.push(self.current);
            self.current.len = 0;
            self.groups += 1;
            if (self.groups == self.opts.max_groups) self.node.stop(.completed, null);
        }
        /// Delay consumption until an entire set of distinct heads is available.
        fn collect(self: *Self, partial: bool) bool {
            const room = @min(size, self.opts.capacity - self.node.counters.queued);
            var held: [size]*Target(T).Pending = undefined;
            var n: usize = 0;
            var it = self.input.first;
            next: while (it) |p| : (it = p.next) {
                if (p.canceled()) continue;
                if (n == room) break;
                if (p.source) |src| {
                    if (src.node.aborting()) continue;
                    for (held[0..n]) |other| if (other.source == src) continue :next;
                }
                held[n] = p;
                n += 1;
            }
            if (n == 0 or (!partial and n != size)) return false;
            // Reserve every external participant before consuming any native head.
            defer for (held[0..n]) |p| p.releaseExternal(&self.node);
            for (held[0..n]) |p| if (!p.reserveExternal(&self.node)) return true;
            for (held[0..n]) |p| if (!p.consumeExternal(&self.node)) return true;
            for (held[0..n]) |p| self.current.add(self.input.consume(p));
            self.node.counters.queued += n;
            self.emit();
            return true;
        }
        /// Seal an available partial group without closing input.
        pub fn triggerBatch(self: *Self) void {
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            if (!self.node.active()) return;
            if (!self.opts.greedy) {
                _ = self.collect(true);
            } else if (self.current.len != 0) self.emit();
            g.pump();
        }
        pub fn advance(n: *Node) bool {
            const self: *Self = @fieldParentPtr("node", n);
            if (n.aborting()) {
                n.counters.dropped += n.counters.queued - self.output.ring.len;
                n.counters.queued = 0;
                return self.output.finish();
            }
            if (self.output.route()) return true;
            if (n.active()) return !self.opts.greedy and self.collect(false);
            if (self.current.len != 0) {
                if (self.opts.partial == .emit) {
                    self.emit();
                    return true;
                }
                n.counters.dropped += self.current.len;
                n.counters.queued -= self.current.len;
                self.current.len = 0;
            }
            return self.output.finish();
        }
        pub fn destroy(n: *Node) void {
            const self: *Self = @fieldParentPtr("node", n);
            self.output.deinit();
            n.graph.allocator.destroy(self);
        }
    };
}
