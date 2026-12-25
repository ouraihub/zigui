//! Cached observable adapters over a graph source.
//! Each subscription owns a reliable, bounded queue; a slow observer therefore
//! applies backpressure to the source instead of losing values.
const c = @import("../contracts/types.zig");
const Completion = @import("../contracts/completion.zig").Completion;
const Graph = @import("../runtime/graph.zig").Graph;
const Node = @import("../runtime/graph.zig").Node;
const Source = @import("../runtime/links.zig").Source;
const Target = @import("../runtime/target.zig").Target;
const ReliableBroadcastBlock = @import("../blocks/reliable_broadcast.zig").ReliableBroadcastBlock;
const ActionBlock = @import("../blocks/action.zig").ActionBlock;

/// A source adapter is intentionally a graph-owned object: its fanout is linked
/// once and is shared by every subscriber. Source.asObservable caches this value.
pub fn Observable(comptime T: type) type {
    return struct {
        const Self = @This();
        const Fanout = ReliableBroadcastBlock(T);
        const Action = ActionBlock(T);
        const Subscriber = Fanout.Subscriber;

        /// Matches ActionBlock's typed callback convention.
        pub const Callback = Action.Callback;
        pub const Observer = struct {
            callback: Callback,
            context: *anyopaque,
        };

        pub const Subscription = struct {
            subscriber: *Subscriber,
            action: *Action,

            /// Idempotent. The callback target is canceled as well as the
            /// reliable branch, so no callback can be stranded after removal.
            pub fn unsubscribe(self: *Subscription) void {
                self.subscriber.unsubscribe();
                self.action.node.cancel();
            }

            pub fn completion(self: *const Subscription) *Completion {
                return &self.action.node.completion;
            }

            pub fn node(self: *const Subscription) *Node {
                return &self.action.node;
            }
        };

        source: *Source(T),
        fanout: *Fanout,

        /// Build one adapter for a source. Callers should use Source.asObservable
        /// so repeated calls return the same pointer.
        pub fn init(source: *Source(T)) c.InitError!*Self {
            const g: *Graph = source.node.graph;
            source.observable_mutex.lockUncancelable(g.io);
            defer source.observable_mutex.unlock(g.io);
            if (source.observable) |cached| return cached;
            const self = try g.allocator.create(Self);
            errdefer g.allocator.destroy(self);
            self.source = source;
            self.fanout = try Fanout.init(g, .{ .capacity = 1 });
            errdefer self.fanout.node.cancel();
            g.lock();
            defer g.unlock();
            self.fanout.observable_source = source;
            _ = source.linkLocked(&self.fanout.input, .{ .propagate_completion = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable, // fresh, empty fanout on the same graph
            };
            source.observable = self;
            g.pump();
            return self;
        }

        /// User callbacks run on a serialized worker, never inside the graph lock.
        pub fn subscribe(self: *Self, callback: Callback, context: *anyopaque) c.InitError!Subscription {
            const action = try Action.init(self.source.node.graph, .{ .capacity = 1 }, callback, context);
            errdefer action.node.cancel();
            const subscriber = self.fanout.subscribeTo(&action.input) catch |err| switch (err) {
                error.Cycle, error.DifferentGraph => unreachable,
                else => |e| return e,
            };
            return .{ .subscriber = subscriber, .action = action };
        }

        pub fn subscribeObserver(self: *Self, observer: Observer) c.InitError!Subscription {
            return self.subscribe(observer.callback, observer.context);
        }

        /// Attach an existing typed target without introducing a callback block.
        pub fn subscribeTo(self: *Self, destination: *Target(T)) (c.InitError || c.LinkError)!*Subscriber {
            return self.fanout.subscribeTo(destination);
        }

        /// Attach a raw reliable branch for callers that want to pull values.
        pub fn subscribeRaw(self: *Self) c.InitError!*Subscriber {
            return self.fanout.subscribe();
        }
    };
}
