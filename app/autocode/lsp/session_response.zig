//! Claims each client response once under the session lock and copies accepted results.
//! The message arena is short-lived; only owned data may escape into an update.
const std = @import("std");
const base = @import("zigui_base");
const rpc = @import("protocol.zig");
const model = @import("model.zig");
const tracing = @import("tracing.zig");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const Request = @import("session_request.zig").Request;
const Queue = @import("session_queue.zig").Queue;
const Legend = @import("document_features.zig").Legend;

/// Processes a reply to a document request. Returns whether the UI needs waking.
pub fn receive(
    gpa: Allocator,
    queue: *Queue,
    update: *model.Update,
    wire: ?model.WireDocument,
    legend: *const Legend,
    id: i64,
    rpc_error: ?rpc.Value,
    result: ?rpc.Value,
) !bool {
    const match = queue.claim(id) orelse return false;
    var req = match.request;
    const guard = tracing.trace(req.span).associatePanic();
    defer guard.restore();
    req.event("app.lsp.request.response");
    var outcome: base.log.Outcome = .{ .failure = .canceled };
    defer req.finish(outcome);
    if (!match.current) return false;
    outcome = tracing.responseOutcome(rpc_error, result != null);
    const payload: rpc.Value = if (rpc_error != null) .null else result orelse .null;
    return apply(gpa, update, wire, legend, &req, payload, &outcome) catch |err| {
        outcome = tracing.failure(err, .unavailable);
        return err;
    };
}

fn apply(
    gpa: Allocator,
    update: *model.Update,
    wire: ?model.WireDocument,
    legend: *const Legend,
    req: *const Request,
    payload: rpc.Value,
    outcome: *base.log.Outcome,
) !bool {
    if (req.target == .definition) {
        const query = req.target.definition;
        const event = try model.copyDefinition(
            gpa,
            req.generation,
            query.point,
            query.references,
            outcome.* == .success,
            payload,
        );
        if (update.definition) |*old| old.arena.deinit();
        update.definition = event;
        return true;
    }
    const query = req.target.assistance;
    if (query.kind == .pull) {
        if (outcome.* != .success) return false;
        const kind = rpc.string(rpc.get(payload, "kind")) orelse {
            outcome.* = .{ .failure = .invalid_input };
            return false;
        };
        if (std.mem.eql(u8, kind, "unchanged")) return false;
        const items = rpc.get(payload, "items") orelse .null;
        if (!std.mem.eql(u8, kind, "full") or items != .array) {
            outcome.* = .{ .failure = .invalid_input };
            return false;
        }
        const event = try model.copyDiagnostics(gpa, req.generation, items.array.items);
        if (update.diagnostics) |*old| old.arena.deinit();
        update.diagnostics = event;
        return true;
    }
    var event = try model.copyAssistance(gpa, req.generation, query, payload, legend);
    errdefer event.arena.deinit();
    if (query.kind == .actions) {
        const actions = try event.arena.allocator().alloc(
            State.CodeAction,
            event.result.actions.len,
        );
        var count: usize = 0;
        for (event.result.actions) |action| {
            const document = wire orelse break;
            if (document.generation != req.generation or
                !model.sameDocumentUri(action.uri, document.uri)) continue;
            actions[count] = action;
            count += 1;
        }
        event.result.actions = actions[0..count];
    }
    const output = if (State.backgroundIndex(query.kind)) |i|
        &update.background[i]
    else
        &update.assistance;
    if (output.*) |*old| old.arena.deinit();
    output.* = event;
    return true;
}
