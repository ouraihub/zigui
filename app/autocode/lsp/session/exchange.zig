//! Shared protocol state for producers, the single writer and the stdout reader.
//! Session lifecycle transitions use the same mutex; never write or wake while locked.
const std = @import("std");
const fsm = @import("zigui_stateless");
const rpc = @import("../protocol/protocol.zig");
const model = @import("model.zig");
const tracing = @import("tracing.zig");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Request = @import("request.zig").Request;
const Writer = @import("request.zig").Writer;
const Queue = @import("queue.zig").Queue;
const response = @import("response.zig");

const LifecycleState = enum { starting, ready, failed, stopping, closed };
const LifecycleEvent = union(enum) { ready, fault: anyerror, stop, close };
const LifecycleContext = struct {};
const Lifecycle = fsm.StateMachine(
    LifecycleState,
    LifecycleEvent,
    LifecycleContext,
    .{ .firing_mode = .immediate },
);

fn configureLifecycle(d: *Lifecycle.Definition) Lifecycle.ConfigError!void {
    try d.permit(.starting, .ready, .ready);
    try d.permit(.starting, .fault, .failed);
    try d.permit(.starting, .stop, .stopping);
    try d.permit(.ready, .fault, .failed);
    try d.permit(.ready, .stop, .stopping);
    try d.permit(.failed, .stop, .stopping);
    try d.permit(.stopping, .close, .closed);
    try d.ignore(.closed, .close);
}

const lifecycle_definition = Lifecycle.define(.starting, configureLifecycle);

const Action = union(enum) {
    stop,
    reply: rpc.Reply,
    select: ?model.OwnedDocument,
    request: Request,
};

/// Session-owned channel. The writer clears the borrowed wire URI before freeing its
/// active document. The diagnostic identifier is immutable after initialization.
pub const Exchange = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    phase: LifecycleState = .starting,
    capabilities: ?std.EnumSet(State.AssistKind) = null,
    legend: @import("../document/features.zig").Legend = .{},
    diagnostic_identifier: ?[]const u8 = null,
    references_supported: bool = false,
    pending_select: bool = false,
    next_document: ?model.OwnedDocument = null,
    wire: ?model.WireDocument = null,
    queue: Queue = .{},
    replies: [8]rpc.Reply = undefined,
    reply_head: usize = 0,
    reply_count: usize = 0,
    update: model.Update = .{},

    pub fn stopping(self: *const Exchange) bool {
        return self.phase == .stopping or self.phase == .closed;
    }

    /// Call under the channel mutex. Keep the last user-visible status during shutdown.
    pub fn transitionLocked(self: *Exchange, event: LifecycleEvent) bool {
        var ctx: LifecycleContext = .{};
        var machine = Lifecycle.initExternal(&lifecycle_definition, &ctx, &self.phase) catch unreachable;
        if ((machine.tryFire(event) catch unreachable) != .ok) return false;
        switch (event) {
            .ready => self.update.status = .ready,
            .fault => |err| {
                self.update.deinit();
                self.update.status = .failed;
                self.update.failure = err;
            },
            .stop, .close => {},
        }
        return true;
    }

    /// Release unread work after all producers and consumers have stopped.
    pub fn deinit(self: *Exchange) void {
        if (self.next_document) |*doc| doc.arena.deinit();
        while (self.popReply()) |item| {
            var reply = item;
            reply.arena.deinit();
        }
        self.update.deinit();
    }

    /// Swaps in a new selection. The caller releases any displaced document.
    pub fn select(self: *Exchange, owned: *?model.OwnedDocument) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.requireRunning();
        const generation = if (owned.*) |doc| doc.view.generation else null;
        if (generation == self.queue.generation) return;
        std.mem.swap(?model.OwnedDocument, owned, &self.next_document);
        self.pending_select = true;
        self.queue.select(generation, &self.update);
        self.changed.broadcast(self.io);
    }

    /// Moves the request into the queue on success, otherwise leaves its trace to caller.
    pub fn enqueue(self: *Exchange, req: *Request) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.requireRunning();
        try self.queue.enqueue(req, self.capabilities, self.references_supported, &self.update);
        self.changed.broadcast(self.io);
    }

    fn requireRunning(self: *Exchange) !void {
        if (self.stopping() or self.phase == .failed) return error.SessionStopped;
    }

    /// Moves the latest results into the returned value. The caller owns `Update.deinit()`.
    pub fn take(self: *Exchange) model.Update {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const update = self.update;
        self.update.diagnostics = null;
        self.update.diagnostic_refresh = false;
        self.update.definition = null;
        self.update.assistance = null;
        self.update.background = @splat(null);
        return update;
    }

    /// Writer thread only. Process queued work until the session stops or fails.
    pub fn dispatch(
        self: *Exchange,
        gpa: Allocator,
        tx: Writer,
        options: model.Options,
        sync: rpc.Sync,
    ) !void {
        var active: ?model.OwnedDocument = null;
        defer {
            self.setWire(null);
            if (active) |*doc| doc.arena.deinit();
        }
        var version: i32 = 0;
        // After 64 distinct URIs, drop ambiguous unversioned reports for new
        // URIs too rather than forgetting a URI and treating a late report as fresh.
        var history_arena = std.heap.ArenaAllocator.init(gpa);
        defer history_arena.deinit();
        var opened: std.StringHashMapUnmanaged(void) = .empty;
        while (true) {
            const action = self.nextAction();
            switch (action) {
                .stop => break,
                .reply => |item| {
                    var reply = item;
                    defer reply.arena.deinit();
                    try reply.send(
                        tx.pipe,
                        tx.scratch,
                        options.configuration,
                        options.settings_key,
                    );
                },
                .select => |item| {
                    var incoming = item;
                    defer if (incoming) |*doc| doc.arena.deinit();
                    try self.cancelObsolete(tx);
                    self.setWire(null);
                    const replace = sync == .full and active != null and incoming != null and
                        std.mem.eql(u8, active.?.view.uri, incoming.?.view.uri) and
                        std.mem.eql(u8, active.?.view.language_id, incoming.?.view.language_id);
                    if (!replace) if (active) |doc|
                        try rpc.closeDocument(tx.pipe, tx.scratch, doc.view.uri);
                    std.mem.swap(?model.OwnedDocument, &incoming, &active);
                    if (active) |doc| {
                        if (version == std.math.maxInt(i32)) return error.DocumentVersionLimit;
                        version += 1;
                        const view = doc.view;
                        const first = opened.count() < 64 and !opened.contains(view.uri);
                        if (first) {
                            const a = history_arena.allocator();
                            try opened.put(a, try a.dupe(u8, view.uri), {});
                        }
                        self.setWire(.{
                            .generation = view.generation,
                            .uri = view.uri,
                            .version = version,
                            .unversioned = first,
                        });
                        try rpc.publishDocument(
                            tx.pipe,
                            tx.scratch,
                            replace,
                            view.uri,
                            view.language_id,
                            version,
                            view.text,
                        );
                    }
                },
                .request => |request| {
                    var req = request;
                    self.cancelObsolete(tx) catch |err| {
                        req.finish(tracing.failure(err, .unavailable));
                        return err;
                    };
                    const doc = active orelse {
                        req.finish(.{ .failure = .canceled });
                        continue;
                    };
                    if (doc.view.generation != req.generation) {
                        req.finish(.{ .failure = .canceled });
                        continue;
                    }
                    try self.sendRequest(tx, doc.view.uri, req);
                },
            }
        }
    }

    /// Writer thread only. Register the outstanding request before any bytes are sent.
    pub fn sendRequest(self: *Exchange, tx: Writer, uri: []const u8, request: Request) !void {
        var req = request;
        const guard = tracing.trace(req.span).associatePanic();
        defer guard.restore();
        self.mutex.lockUncancelable(self.io);
        const send = self.queue.dispatch(&req, self.stopping(), self.update.failure);
        self.mutex.unlock(self.io);
        // The outstanding slot owns the span, including if writing the request fails.
        if (send) try req.write(tx, uri, self.diagnostic_identifier);
    }

    /// Writer thread only. Retire stale spans before sending cancellations off-lock.
    pub fn cancelObsolete(self: *Exchange, tx: Writer) !void {
        self.mutex.lockUncancelable(self.io);
        const cancelled = self.queue.takeObsolete();
        self.mutex.unlock(self.io);
        for (cancelled) |obsolete| if (obsolete) |id|
            try rpc.notify(tx.pipe, tx.scratch, "$/cancelRequest", .{ .id = id });
    }

    fn setWire(self: *Exchange, wire: ?model.WireDocument) void {
        self.mutex.lockUncancelable(self.io);
        self.wire = wire;
        self.mutex.unlock(self.io);
    }

    /// Takes a queued server reply with the mutex held or after joining workers.
    pub fn popReply(self: *Exchange) ?rpc.Reply {
        if (self.reply_count == 0) return null;
        const reply = self.replies[self.reply_head];
        self.reply_head = (self.reply_head + 1) % self.replies.len;
        self.reply_count -= 1;
        return reply;
    }

    /// Waits for writer work and transfers ownership in protocol order.
    pub fn nextAction(self: *Exchange) Action {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.stopping() or self.phase == .failed) return .stop;
            if (self.popReply()) |reply| return .{ .reply = reply };
            if (self.pending_select) {
                const doc = self.next_document;
                self.pending_select = false;
                self.next_document = null;
                return .{ .select = doc };
            }
            if (self.queue.next()) |request| return .{ .request = request };
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }

    /// Handles server requests and notifications, or completes a client request.
    /// Caller holds the mutex and must defer any requested wake until after unlock.
    pub fn receiveLocked(self: *Exchange, gpa: Allocator, msg: rpc.Value) !bool {
        const id = rpc.get(msg, "id");
        const params = rpc.get(msg, "params");
        if (rpc.get(msg, "method")) |field| {
            const method = rpc.string(field) orelse return error.InvalidJsonRpc;
            if (id) |request_id| {
                if (self.reply_count == self.replies.len) return error.ServerRequestQueueFull;
                const reply = try rpc.Reply.init(gpa, request_id, method, params);
                self.replies[(self.reply_head + self.reply_count) % self.replies.len] = reply;
                self.reply_count += 1;
                self.changed.broadcast(self.io);
                if (reply.acknowledged) {
                    self.update.diagnostic_refresh = true;
                    return true;
                }
                return false;
            }
            if (!std.mem.eql(u8, method, "textDocument/publishDiagnostics")) return false;
            const wire = self.wire orelse return false;
            const payload = params orelse return false;
            const uri = rpc.string(rpc.get(payload, "uri")) orelse return false;
            if (!wire.accepts(uri, rpc.get(payload, "version"), self.queue.generation))
                return false;
            const list = rpc.get(payload, "diagnostics") orelse return false;
            if (list != .array) return false;
            const event = try model.copyDiagnostics(gpa, wire.generation, list.array.items);
            if (self.update.diagnostics) |*old| old.arena.deinit();
            self.update.diagnostics = event;
            return true;
        }
        const response_id = rpc.integer(id) orelse return false;
        return response.receive(
            gpa,
            &self.queue,
            &self.update,
            self.wire,
            &self.legend,
            response_id,
            rpc.get(msg, "error"),
            rpc.get(msg, "result"),
        );
    }
};

test "lifecycle rejects late ready after stop" {
    const t = std.testing;
    var exchange: Exchange = .{ .io = t.io };
    defer exchange.deinit();

    try t.expect(exchange.transitionLocked(.ready));
    try t.expectEqual(.ready, exchange.phase);
    try t.expect(exchange.transitionLocked(.stop));
    try t.expect(!exchange.transitionLocked(.ready));
    try t.expectEqual(.stopping, exchange.phase);
    try t.expect(exchange.transitionLocked(.close));
    try t.expectEqual(.closed, exchange.phase);
}

test "lifecycle fault prevents ready and permits stop" {
    const t = std.testing;
    var exchange: Exchange = .{ .io = t.io };
    defer exchange.deinit();

    try t.expect(exchange.transitionLocked(.{ .fault = error.TestFault }));
    try t.expectEqual(.failed, exchange.phase);
    try t.expect(!exchange.transitionLocked(.{ .fault = error.LateFailure }));
    try t.expectEqual(error.TestFault, exchange.update.failure.?);
    try t.expectError(error.SessionStopped, exchange.requireRunning());
    try t.expect(!exchange.transitionLocked(.ready));
    try t.expect(exchange.transitionLocked(.stop));
    try t.expect(exchange.transitionLocked(.close));
    try t.expectEqual(.closed, exchange.phase);
}
