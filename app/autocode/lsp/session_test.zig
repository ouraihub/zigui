const std = @import("std");
const rpc = @import("protocol.zig");
const model = @import("model.zig");

pub fn definitionFreshness(comptime Session: type, comptime receive: anytype) !void {
    const t = std.testing;
    var session: Session = .{ .gpa = t.allocator, .io = t.io, .waker = undefined, .launch = undefined };
    defer if (session.next_document) |*doc| doc.arena.deinit();
    defer session.update.deinit();
    try session.select(.{ .generation = 7, .uri = "file:///a.zig", .language_id = "zig", .text = "const a = 0;" });
    const point: rpc.Position = .{ .line = 0, .character = 0 };
    try session.definition(7, point);
    session.outstanding = session.next_definition;
    try session.definition(7, point);
    try t.expectError(error.StaleDocument, session.definition(6, point));
    var parsed = std.heap.ArenaAllocator.init(t.allocator);
    defer parsed.deinit();
    const a = parsed.allocator();
    const stale = try rpc.envelope("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}", a);
    try t.expect(!(try receive(&session, stale)));
    session.outstanding = session.next_definition;
    const current = try rpc.envelope("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}", a);
    try t.expect(try receive(&session, current));
    var result = session.take();
    defer result.deinit();
    try t.expectEqual(@as(u64, 7), result.definition.?.generation);
    try t.expectEqual(null, result.definition.?.location);
}

test {
    _ = model;
    _ = rpc;
}
