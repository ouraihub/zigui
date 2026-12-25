//! Pending and in-flight client requests. The session mutex protects every transition.
const std = @import("std");
const base = @import("zigui_base");
const rpc = @import("../protocol/protocol.zig");
const model = @import("model.zig");
const tracing = @import("tracing.zig");
const State = @import("autocode_language_contract").State;
const Request = @import("request.zig").Request;

const Slot = struct {
    pending: ?Request = null,
    latest: ?i64 = null,
    outstanding: ?Request = null,

    fn invalidate(self: *Slot) void {
        self.latest = null;
        Request.finishSlot(&self.pending, .{ .failure = .canceled });
    }

    fn current(self: *const Slot, req: Request, generation: ?u64) bool {
        return self.latest == req.id and generation == req.generation;
    }
};

const definition = 0;
const assistance = 1;
const background = 2;
const slot_count = background + State.background_count;

/// One slot per independent stream, in writer priority order.
pub const Queue = struct {
    slots: [slot_count]Slot = @splat(.{}),
    next_id: i64 = rpc.first_request_id,
    generation: ?u64 = null,

    fn index(target: Request.Target) usize {
        return switch (target) {
            .definition => definition,
            .assistance => |query| if (State.backgroundIndex(query.kind)) |i|
                background + i
            else
                assistance,
        };
    }

    // A change of selection or replacement also discards unread results. Outstanding
    // requests retain their IDs and spans until the writer cancels or a reply arrives.
    fn invalidate(self: *Queue, i: usize, update: *model.Update) void {
        self.slots[i].invalidate();
        if (i == definition) {
            if (update.definition) |*event| event.arena.deinit();
            update.definition = null;
            return;
        }
        const result = if (i == assistance)
            &update.assistance
        else
            &update.background[i - background];
        if (result.*) |*event| event.arena.deinit();
        result.* = null;
    }

    /// Changes the selected generation, invalidating all previous requests and results.
    pub fn select(self: *Queue, generation: ?u64, update: *model.Update) void {
        self.generation = generation;
        for (0..slot_count) |i| self.invalidate(i, update);
        if (update.diagnostics) |*event| event.arena.deinit();
        update.diagnostics = null;
    }

    /// Validates before replacing an existing request. Takes the span only on success.
    pub fn enqueue(
        self: *Queue,
        req: *Request,
        capabilities: ?std.EnumSet(State.AssistKind),
        references_supported: bool,
        update: *model.Update,
    ) !void {
        const target = req.target;
        if (self.generation != req.generation) return error.StaleDocument;
        if (target == .assistance) if (capabilities) |caps| {
            if (!caps.contains(target.assistance.kind)) return error.UnsupportedRequest;
        };
        if (target == .definition and target.definition.references and !references_supported)
            return error.UnsupportedRequest;
        // LSP integers are signed 32-bit; never wrap a live request ID.
        const position = target.position();
        if (position.line > std.math.maxInt(i32) or position.character > std.math.maxInt(i32))
            return error.InvalidPosition;
        if (self.next_id > std.math.maxInt(i32)) return error.RequestLimit;
        req.id = self.next_id;
        const i = index(target);
        self.invalidate(i, update);
        self.slots[i].latest = req.id;
        self.slots[i].pending = req.*;
        self.next_id += 1;
    }

    /// Moves the next pending request into the writer, preserving stream priority.
    pub fn next(self: *Queue) ?Request {
        for (&self.slots) |*slot| if (slot.pending) |req| {
            slot.pending = null;
            return req;
        };
        return null;
    }

    /// Rechecks freshness and transfers the span before the writer releases the lock.
    pub fn dispatch(self: *Queue, req: *Request, stopping: bool, failure: ?anyerror) bool {
        const slot = &self.slots[index(req.target)];
        if (stopping or !slot.current(req.*, self.generation)) {
            req.finish(.{ .failure = .canceled });
            return false;
        }
        if (failure) |err| {
            req.finish(tracing.failure(err, .unavailable));
            return false;
        }
        req.event("app.lsp.request.dispatch");
        slot.outstanding = req.*;
        return true;
    }

    /// Claims a matching response once. Stale requests still need a terminal trace.
    pub fn claim(self: *Queue, id: i64) ?struct { request: Request, current: bool } {
        for (&self.slots) |*slot| {
            const req = slot.outstanding orelse continue;
            if (req.id != id) continue;
            slot.outstanding = null;
            return .{ .request = req, .current = slot.current(req, self.generation) };
        }
        return null;
    }

    /// Removes superseded requests. Send cancellation notifications after unlocking.
    pub fn takeObsolete(self: *Queue) [slot_count]?i64 {
        var cancelled: [slot_count]?i64 = @splat(null);
        for (&self.slots, &cancelled) |*slot, *id| {
            const req = slot.outstanding orelse continue;
            if (req.id == slot.latest) continue;
            id.* = req.id;
            Request.finishSlot(&slot.outstanding, .{ .failure = .canceled });
        }
        return cancelled;
    }

    /// Ends all remaining traces on shutdown or failure, treating stale work as canceled.
    pub fn finish(self: *Queue, outcome: base.log.Outcome) void {
        for (&self.slots) |*slot| Request.finishSlot(&slot.pending, outcome);
        for (&self.slots) |*slot| {
            const req = slot.outstanding orelse continue;
            const current = slot.current(req, self.generation);
            const terminal: base.log.Outcome = if (current) outcome else .{ .failure = .canceled };
            Request.finishSlot(&slot.outstanding, terminal);
        }
    }
};
