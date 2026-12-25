//! Pair one value per port, or collect a total number across heterogeneous ports.
const c = @import("../contracts/types.zig");
const graph = @import("../runtime/graph.zig");
const Node = graph.Node;
const Target = @import("../runtime/target.zig").Target;
const Source = @import("../runtime/links.zig").Source;
const Ring = @import("../runtime/queue.zig").Ring;
const Batch = @import("batch.zig").Batch;

pub fn JoinBlock(comptime A: type, comptime B: type) type {
    return Group(&.{ A, B }, 0);
}
pub fn JoinBlock3(comptime A: type, comptime B: type, comptime C: type) type {
    return Group(&.{ A, B, C }, 0);
}
pub fn BatchedJoinBlock(comptime A: type, comptime B: type, comptime size: usize) type {
    if (size == 0) @compileError("empty batch");
    return Group(&.{ A, B }, size);
}
pub fn BatchedJoinBlock3(
    comptime A: type,
    comptime B: type,
    comptime C: type,
    comptime size: usize,
) type {
    if (size == 0) @compileError("empty batch");
    return Group(&.{ A, B, C }, size);
}

fn Group(comptime types: []const type, comptime size: usize) type {
    const batched = size != 0;
    const Ports = comptime blk: {
        var fields: [types.len]type = undefined;
        for (types, 0..) |T, i| fields[i] = Target(T);
        break :blk @Tuple(&fields);
    };
    const Queues = comptime blk: {
        var fields: [types.len]type = undefined;
        for (types, 0..) |T, i| fields[i] = Ring(T);
        break :blk @Tuple(&fields);
    };
    const Result = comptime blk: {
        var fields: [types.len]type = undefined;
        for (types, 0..) |T, i| fields[i] = if (batched) Batch(T, size) else T;
        break :blk @Tuple(&fields);
    };
    return struct {
        const Self = @This();
        pub const block_name = if (batched) "BatchedJoinBlock" else "JoinBlock";
        pub const Output = Result;
        node: Node,
        inputs: Ports = undefined,
        output: Source(Output) = undefined,
        queues: Queues = undefined,
        partial: if (batched) Output else void = undefined,
        count: usize = 0,
        groups: usize = 0,
        opts: c.Options = undefined,

        pub fn init(g: *graph.Graph, opts: c.Options) c.InitError!*Self {
            if (batched and (!opts.greedy or opts.capacity < size)) return error.InvalidOptions;
            const self = try Node.init(Self, g, opts);
            errdefer g.allocator.destroy(self);
            self.opts = opts;
            self.output = try .init(&self.node, if (batched)
                (opts.capacity - 1) / size + 1
            else
                opts.capacity);
            errdefer self.output.deinit();
            self.output.removed = removed;
            var allocated: usize = 0;
            errdefer inline for (types, 0..) |_, i| {
                if (i < allocated) g.allocator.free(self.queues[i].data);
            };
            inline for (types, 0..) |T, i| {
                self.inputs[i] = .{
                    .node = &self.node,
                    .admit = struct {
                        fn admit(port: *Target(T)) c.Offer {
                            const block: *Self = @fieldParentPtr("node", port.node);
                            return block.admission(i);
                        }
                    }.admit,
                    .put = struct {
                        fn put(port: *Target(T), value: T) c.Offer {
                            const block: *Self = @fieldParentPtr("node", port.node);
                            return block.accept(i, value);
                        }
                    }.put,
                    .close = struct {
                        fn close(port: *Target(T)) void {
                            const block: *Self = @fieldParentPtr("node", port.node);
                            block.checkEnd();
                        }
                    }.close,
                };
                if (batched) {
                    self.partial[i] = .{};
                } else if (opts.greedy) {
                    self.queues[i] = try .init(g.allocator, opts.capacity);
                    allocated += 1;
                }
            }
            try g.register(&self.node);
            return self;
        }
        fn admission(self: *Self, comptime i: usize) c.Offer {
            if (!self.opts.greedy) return .postponed;
            const used = if (batched) self.node.counters.queued else self.queues[i].len + self.output.ring.len;
            return if (used == self.opts.capacity) .declined else .accepted;
        }
        fn accept(self: *Self, comptime i: usize, value: types[i]) c.Offer {
            if (batched) {
                self.partial[i].add(value);
                self.count += 1;
                if (self.count == size) self.emitPartial();
            } else {
                self.queues[i].append(value);
            }
            self.node.counters.queued += 1;
            return .accepted;
        }
        fn removed(n: *Node, group: Output) void {
            if (batched) {
                inline for (group) |part| n.counters.queued -= part.len;
            } else n.counters.queued -= types.len;
        }
        fn emit(self: *Self, tuple: Output) void {
            self.output.push(tuple);
            self.groups += 1;
            if (self.groups == self.opts.max_groups) self.node.stop(.completed, null);
        }
        fn emitPartial(self: *Self) void {
            self.emit(self.partial);
            self.count = 0;
            inline for (&self.partial) |*part| part.len = 0;
        }
        fn checkEnd(self: *Self) void {
            if (batched) {
                inline for (&self.inputs) |*port| if (!port.closed) return;
            } else {
                inline for (&self.inputs, 0..) |*port, i| {
                    if (port.closed and (!self.opts.greedy or self.queues[i].len == 0))
                        return self.node.stop(.completed, null);
                }
                return;
            }
            self.node.stop(.completed, null);
        }
        // A source can feed multiple ports. Backtrack rather than strand a valid
        // pair when the first candidate is the only option for a later port.
        fn reserve(
            self: *Self,
            comptime i: usize,
            held: *[types.len]*anyopaque,
            ids: *[types.len]?*Node,
        ) bool {
            if (i == types.len) return true;
            var it = self.inputs[i].first;
            next: while (it) |p| : (it = p.next) {
                if (p.canceled()) continue;
                if (p.source) |source| {
                    if (source.node.aborting()) continue;
                    for (ids[0..i]) |id| if (id == source.node) continue :next;
                    ids[i] = source.node;
                } else ids[i] = null;
                held[i] = p;
                if (self.reserve(i + 1, held, ids)) return true;
            }
            return false;
        }
        /// Reserve distinct heads under one lock before consuming any of them.
        fn pair(self: *Self) bool {
            if (self.output.ring.full()) return false;
            var tuple: Output = undefined;
            if (self.opts.greedy) {
                inline for (&self.queues) |*q| if (q.len == 0) return false;
                inline for (&self.queues, 0..) |*q, i| tuple[i] = q.pop();
            } else {
                var held: [types.len]*anyopaque = undefined;
                var ids: [types.len]?*Node = undefined;
                if (!self.reserve(0, &held, &ids)) return false;
                defer inline for (types, 0..) |T, i| {
                    const p: *Target(T).Pending = @ptrCast(@alignCast(held[i]));
                    p.releaseExternal(&self.node);
                };
                inline for (types, 0..) |T, i| {
                    const p: *Target(T).Pending = @ptrCast(@alignCast(held[i]));
                    if (!p.reserveExternal(&self.node)) return true;
                }
                inline for (types, 0..) |T, i| {
                    const p: *Target(T).Pending = @ptrCast(@alignCast(held[i]));
                    if (!p.consumeExternal(&self.node)) return true;
                }
                inline for (&self.inputs, 0..) |*p, i| {
                    tuple[i] = p.consume(@ptrCast(@alignCast(held[i])));
                }
                self.node.counters.queued += types.len;
            }
            self.emit(tuple);
            self.checkEnd();
            return true;
        }
        pub fn advance(n: *Node) bool {
            const self: *Self = @fieldParentPtr("node", n);
            if (!n.aborting() and self.output.route()) return true;
            if (n.active()) return !batched and self.pair();
            if (batched and self.count != 0 and !n.aborting() and self.opts.partial == .emit) {
                self.emitPartial();
                return true;
            }
            const buffered = self.output.ring.len;
            if (!self.output.finish()) return false;
            n.counters.dropped += n.counters.queued - buffered;
            n.counters.queued = 0;
            return true;
        }
        pub fn destroy(n: *Node) void {
            const self: *Self = @fieldParentPtr("node", n);
            if (!batched and self.opts.greedy) {
                inline for (&self.queues) |*q| n.graph.allocator.free(q.data);
            }
            self.output.deinit();
            n.graph.allocator.destroy(self);
        }
    };
}
