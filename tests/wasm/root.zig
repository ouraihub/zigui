//! Checks the public runtime against a Zig-compiled freestanding guest.
const std = @import("std");
const wasm = @import("zigui_wasm");
const t = std.testing;
const guest = @embedFile("guest_wasm");

fn double(_: ?*anyopaque, caller: wasm.Caller, args: []const u64, out: []u64) wasm.Trap!void {
    if (caller.memory() == null) return error.HostFailure;
    out[0] = @as(u32, @truncate(args[0])) *% 2;
}

fn resolve(ctx: ?*anyopaque, namespace: []const u8, name: []const u8) ?wasm.Extern {
    if (!std.mem.eql(u8, namespace, "autocode") or !std.mem.eql(u8, name, "double")) return null;
    return .{ .func = @ptrCast(@alignCast(ctx orelse return null)) };
}

test "guest links a host function, traps within budget, and remains callable" {
    var module = try wasm.parse(t.allocator, guest);
    defer module.deinit();
    var store = try wasm.Store.init(t.allocator, .{ .max_memory_pages = 4 });
    defer store.deinit();
    const callback = try store.hostFunc(.{ .params = &.{.i32}, .results = &.{.i32} }, null, double);
    const instance = try store.instantiate(&module, .{ .ctx = callback, .resolve = resolve });
    const answer = instance.func("answer") orelse return error.MissingExport;
    const fail = instance.func("fail") orelse return error.MissingExport;
    const spin = instance.func("spin") orelse return error.MissingExport;
    const grow = instance.func("grow") orelse return error.MissingExport;
    var result: [1]u64 = undefined;
    store.fuel = 1000;
    try store.call(answer, &.{20}, &result);
    try t.expectEqual(@as(u64, 42), result[0]);
    try t.expectError(error.Unreachable, store.call(fail, &.{}, &.{}));
    try t.expectError(error.OutOfFuel, store.call(spin, &.{}, &.{}));
    try t.expectEqual(@as(?u64, 0), store.fuel);
    store.fuel = 1000;
    const memory = instance.memory orelse return error.MissingExport;
    const initial = memory.pages();
    try t.expect(initial < 4);
    try store.call(grow, &.{4 - initial}, &result);
    try t.expectEqual(@as(u64, initial), result[0]);
    try store.call(grow, &.{1}, &result);
    try t.expectEqual(@as(u64, 0xffff_ffff), result[0]);
    try t.expectEqual(@as(u32, 4), memory.pages());
    try store.call(answer, &.{7}, &result);
    try t.expectEqual(@as(u64, 16), result[0]);
}

test "instantiation enforces initial memory and import allowlist" {
    var module = try wasm.parse(t.allocator, guest);
    defer module.deinit();
    var store = try wasm.Store.init(t.allocator, .{ .max_memory_pages = 0 });
    defer store.deinit();
    try t.expectError(error.Unlinkable, store.instantiate(&module, .{
        .ctx = null,
        .resolve = resolve,
    }));
    const callback = try store.hostFunc(.{ .params = &.{.i32}, .results = &.{.i32} }, null, double);
    try t.expectError(error.ResourceLimit, store.instantiate(&module, .{
        .ctx = callback,
        .resolve = resolve,
    }));
}
