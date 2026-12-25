//! Execution policies share admission, cancellation, bounded ordering and shutdown.
const std = @import("std");
const c = @import("../contracts/types.zig");
const Node = @import("graph.zig").Node;
const Graph = @import("graph.zig").Graph;
const Target = @import("target.zig").Target;
const Source = @import("links.zig").Source;
const Executor = @import("executor.zig").Executor;

pub const Mode = enum { action, one, many, producer };

/// Called once after all delegate invocations return, outside the graph lock.
pub const Hooks = struct {
    fault: ?*const fn (*anyopaque, anyerror) void = null,
    close: ?*const fn (*anyopaque) void = null,
};

/// Valid only during the current callback. emit waits for output space and its turn.
pub fn Emitter(comptime T: type) type {
    return struct {
        context: *anyopaque,
        sequence: u64,
        emitted: bool = false,
        publish: *const fn (*anyopaque, u64, T, ?*bool) error{Canceled}!void,

        pub fn emit(self: *@This(), value: T) error{Canceled}!void {
            try self.publish(self.context, self.sequence, value, &self.emitted);
        }
    };
}

pub fn Execution(comptime In: type, comptime Out: type, comptime mode: Mode) type {
    return struct {
        const Self = @This();
        pub const block_name = switch (mode) {
            .action => "ActionBlock",
            .one => "TransformBlock",
            .many => "TransformManyBlock",
            .producer => "CustomSource",
        };
        pub const Callback = switch (mode) {
            .action => *const fn (*anyopaque, *const c.Token, In) anyerror!void,
            .one => *const fn (*anyopaque, *const c.Token, In) anyerror!Out,
            .many => *const fn (*anyopaque, *const c.Token, In, *Emitter(Out)) anyerror!void,
            .producer => *const fn (*anyopaque, *const c.Token, *Emitter(Out)) anyerror!void,
        };
        const Result = if (mode == .one) Out else void;
        pub const Future = std.Io.Future(anyerror!Result);
        /// Return a task created with the graph's Io; the worker owns its await.
        pub const AsyncCallback = if (mode == .producer)
            *const fn (*anyopaque, *const c.Token, *Emitter(Out)) std.Io.ConcurrentError!Future
        else if (mode == .many)
            *const fn (*anyopaque, *const c.Token, In, *Emitter(Out)) std.Io.ConcurrentError!Future
        else
            *const fn (*anyopaque, *const c.Token, In) std.Io.ConcurrentError!Future;
        const Handler = union(enum) { direct: Callback, future: AsyncCallback };
        node: Node,
        input: if (mode == .producer) void else Target(In) = undefined,
        hooks: Hooks = .{},
        output: if (mode == .action) void else Source(Out) = undefined,
        executor: Executor(In) = undefined,
        options: c.Options = undefined,
        user: *anyopaque = undefined,
        callback: Handler = undefined,
        outstanding: usize = 0,
        next: u64 = 0,

        /// Shallow copy of the first input that faulted its worker, not a link fault.
        pub fn failedInput(self: *Self) ?In {
            self.node.graph.lock();
            defer self.node.graph.unlock();
            return if (self.executor.failure) |item| item.value else null;
        }
        /// Allocates stable state and starts the workers. Context is borrowed until completion.
        pub fn init(g: *Graph, opts: c.Options, cb: Callback, ctx: *anyopaque) c.InitError!*Self {
            return create(g, opts, .{ .direct = cb }, ctx, .{});
        }
        pub fn initWithHooks(g: *Graph, opts: c.Options, cb: Callback, ctx: *anyopaque, hooks: Hooks) c.InitError!*Self {
            return create(g, opts, .{ .direct = cb }, ctx, hooks);
        }
        pub fn initAsync(
            g: *Graph,
            opts: c.Options,
            cb: AsyncCallback,
            ctx: *anyopaque,
        ) c.InitError!*Self {
            return create(g, opts, .{ .future = cb }, ctx, .{});
        }
        fn create(g: *Graph, opts: c.Options, cb: Handler, ctx: *anyopaque, hooks: Hooks) c.InitError!*Self {
            if (mode == .producer and opts.max_concurrency != 1) return error.InvalidOptions;
            const self = try Node.init(Self, g, opts);
            errdefer g.allocator.destroy(self);
            self.node.close = close;
            self.node.join = join;
            if (mode != .producer) self.input = .{ .node = &self.node, .put = put, .admit = admit };
            self.hooks = hooks;
            self.options = opts;
            self.user = ctx;
            self.callback = cb;
            if (mode != .action) self.output = try .init(&self.node, opts.capacity);
            if (mode == .one or mode == .many) self.output.removed = removed;
            errdefer if (mode != .action) self.output.deinit();
            try self.executor.start(&self.node, opts, work);
            errdefer {
                close(&self.node);
                join(&self.node);
                self.executor.deinit();
            }
            g.lock();
            defer g.unlock();
            try g.registerLocked(&self.node);
            g.pump();
            if (hooks.close != null or hooks.fault != null) self.executor.cleanup = cleanup;
            if (mode == .producer and !self.node.aborting()) {
                // A single activation; no callback can run before registration succeeds.
                self.executor.submit({});
                self.node.counters.accepted = 1;
                self.node.stop(.completed, null);
            }
            return self;
        }
        fn cleanup(n: *Node, failure: ?anyerror) void {
            const self = owner(n);
            if (failure) |err| if (self.hooks.fault) |fault| fault(self.user, err);
            if (self.hooks.close) |end| end(self.user);
        }
        fn owner(n: *Node) *Self {
            return @fieldParentPtr("node", n);
        }
        fn removed(n: *Node, _: Out) void {
            owner(n).outstanding -= 1;
        }
        fn admit(port: *Target(In)) c.Offer {
            const self = owner(port.node);
            const m = &port.node.counters;
            const used = if (mode == .one or mode == .many) self.outstanding else m.queued + m.running;
            return if (used >= self.options.capacity) .declined else .accepted;
        }
        fn put(port: *Target(In), value: In) c.Offer {
            const self = owner(port.node);
            if (mode == .one or mode == .many) self.outstanding += 1;
            self.executor.submit(value);
            return .accepted;
        }
        fn invoke(self: *Self, args: anytype) anyerror!Result {
            switch (self.callback) {
                .direct => |cb| return @call(.auto, cb, args),
                .future => |cb| {
                    var future = try @call(.auto, cb, args);
                    return future.await(self.node.graph.io);
                },
            }
        }
        fn work(n: *Node, seq: u64, value: In) anyerror!void {
            const self = owner(n);
            switch (mode) {
                .action => self.invoke(.{ self.user, &n.token, value }) catch |err| {
                    if (err != error.Canceled) return err;
                },
                .one => {
                    if (self.invoke(.{ self.user, &n.token, value })) |result| {
                        try publish(self, seq, result, null);
                    } else |err| {
                        if (err != error.Canceled) return err;
                        n.graph.lock();
                        self.outstanding -= 1;
                        n.graph.unlock();
                    }
                },
                .many, .producer => {
                    var sink: Emitter(Out) = .{
                        .context = self,
                        .sequence = seq,
                        .publish = publish,
                    };
                    const result = if (mode == .producer)
                        self.invoke(.{ self.user, &n.token, &sink })
                    else
                        self.invoke(.{ self.user, &n.token, value, &sink });
                    result catch |err| {
                        if (err != error.Canceled) return err;
                    };
                    if (mode == .many and !sink.emitted) {
                        n.graph.lock();
                        self.outstanding -= 1;
                        n.graph.unlock();
                    }
                },
            }
            if (mode != .action and self.options.ensure_ordered) {
                const g = n.graph;
                g.lock();
                defer g.unlock();
                // Empty expansions and canceled items both own a turn.
                if (n.aborting()) return error.Canceled;
                try self.waitTurn(seq);
                self.next += 1;
                g.changed.broadcast(g.io);
            }
        }
        fn waitTurn(self: *Self, seq: u64) error{Canceled}!void {
            const g = self.node.graph;
            while (!self.node.aborting()) {
                if (!self.options.ensure_ordered or seq == self.next) return;
                g.changed.waitUncancelable(g.io, &g.mutex);
            }
            return error.Canceled;
        }
        fn publish(ctx: *anyopaque, seq: u64, value: Out, emitted: ?*bool) error{Canceled}!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const g = self.node.graph;
            g.lock();
            defer g.unlock();
            try self.waitTurn(seq);
            while (self.output.ring.full()) {
                if (self.node.aborting()) return error.Canceled;
                g.changed.waitUncancelable(g.io, &g.mutex);
            }
            if (self.node.aborting()) return error.Canceled;
            // The first output takes over its input credit. Every further
            // output holds another credit until it leaves the FIFO.
            if (mode == .many) {
                if (emitted.?.*) self.outstanding += 1;
                emitted.?.* = true;
            }
            self.output.push(value);
            g.pump();
        }
        fn close(n: *Node) void {
            owner(n).executor.inbox.close();
        }
        fn join(n: *Node) void {
            owner(n).executor.supervisor.join();
        }
        pub fn advance(n: *Node) bool {
            const self = owner(n);
            var moved = false;
            if (mode != .action and !n.aborting()) moved = self.output.route();
            if (!self.executor.joined) return moved;
            if (mode != .action) return self.output.finish() or moved;
            n.finish();
            return true;
        }
        pub fn destroy(n: *Node) void {
            const self = owner(n);
            self.executor.deinit();
            if (mode != .action) self.output.deinit();
            n.graph.allocator.destroy(self);
        }
    };
}
