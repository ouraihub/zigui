const std = @import("std");
const t = std.testing;
const fsm = @import("zigui_stateless");
const S = enum { idle, @"a\"b" };
const E = enum { @"start\\now", tick, stop };
const M = fsm.StateMachine(S, E, usize, .{ .snapshot_version = 258 });
fn allow(_: *const usize, _: *const E) bool {
    return true;
}
fn count(n: *usize, _: *const M.Transition) void {
    n.* += 1;
}
fn configure(d: *M.Definition) M.ConfigError!void {
    try d.permitIf(.idle, .@"start\\now", .@"a\"b", allow);
    try d.onEnter(.@"a\"b", count);
    try d.onExit(.@"a\"b", count);
    try d.internal(.@"a\"b", .tick, count);
    try d.ignore(.idle, .stop);
    try d.substateOf(.@"a\"b", .idle);
}
const def = M.define(.idle, configure);

test "versioned snapshots use names, reject malformed input and never replay callbacks" {
    var n: usize = 0;
    var m = try M.init(&def, &n);
    var buf: [8]u8 = undefined;
    try t.expectError(error.BufferTooSmall, m.snapshot(buf[0..7]));
    const before = try m.snapshot(&buf);
    try t.expectEqualStrings("\x02\x01\x00\x00idle", before);
    _ = try m.fire(.@"start\\now");
    try t.expectError(error.InvalidSnapshot, m.restore(before[0..4]));
    try t.expectError(error.VersionMismatch, m.restore("\x01\x00\x00\x00idle"));
    try t.expectError(error.UnknownState, m.restore("\x02\x01\x00\x00bad"));
    try t.expectEqual(.@"a\"b", m.state());
    try m.restore(before);
    try t.expectEqual(.idle, m.state());
    try t.expectEqual(1, n);
}

test "DOT escapes labels and reports truncated writes" {
    var buf: [1024]u8 = undefined;
    var short = std.Io.Writer.fixed(buf[0..4]);
    try t.expectError(error.WriteFailed, def.writeDot(&short));
    var w = std.Io.Writer.fixed(&buf);
    try def.writeDot(&w);
    for ([_][]const u8{
        "init -> \"idle\"",
        "a\\\"b|entry / Function\\nexit / Function",
        "start\\\\now [Function]",
        "tick [Function]",
        "\"idle\" -> \"idle\" [style=\"solid\", label=\"stop\"]",
        "subgraph \"clusteridle\"",
    }) |fragment| try t.expect(std.mem.find(u8, w.buffered(), fragment) != null);
}
