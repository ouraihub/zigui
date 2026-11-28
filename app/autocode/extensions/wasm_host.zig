//! Offline ABI v1 for reviewed, build-generated guests only. Not an extension installer.
const std = @import("std");
const wasm = @import("zigui_wasm");
const sdk = @import("autocode_ext_sdk");
const Allocator = std.mem.Allocator;

pub const Error = wasm.ParseError || wasm.Trap || error{
    Unlinkable,
    ResourceLimit,
    InvalidAbi,
    InvalidRequest,
    GuestRejected,
    InvalidResponse,
};

/// Returns an allocator-owned candidate from the supplied request, or null. Never launches it.
/// Bytecode must come from the reviewed build; this adapter is not a security certification.
pub fn selectZls(gpa: Allocator, bytes: []const u8, request: sdk.Request) Error!?[]u8 {
    for ([_]?[]const u8{ request.configured_path, request.discovered_path }) |candidate| {
        if (candidate) |path| {
            if (path.len > sdk.capacity or !std.unicode.utf8ValidateSlice(path) or
                std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidRequest;
        }
    }
    var input: [sdk.capacity]u8 = undefined;
    var writer = std.Io.Writer.fixed(&input);
    std.json.Stringify.value(request, .{}, &writer) catch return error.InvalidRequest;
    return exchange(gpa, bytes, writer.buffered(), request);
}

fn exchange(
    gpa: Allocator,
    bytes: []const u8,
    input: []const u8,
    request: sdk.Request,
) Error!?[]u8 {
    if (bytes.len > 256 * 1024) return error.ResourceLimit;
    var module = try wasm.parse(gpa, bytes);
    defer module.deinit();
    if (module.start != null or module.imports.len != 0) return error.InvalidAbi;
    const memory_export = module.findExport("memory") orelse return error.InvalidAbi;
    if (memory_export.kind != .memory) return error.InvalidAbi;
    var store = try wasm.Store.init(gpa, .{
        .max_memory_pages = 16,
        .max_table_elems = 1024,
        .stack_slots = 16 * 1024,
        .max_frames = 256,
    });
    defer store.deinit();
    store.fuel = 1_000_000;
    const instance = try store.instantiate(&module, .{ .ctx = null, .resolve = noImport });
    const memory = instance.memory orelse return error.InvalidAbi;
    const version = try exportFunction(instance, "autocode_abi_version", &.{});
    const buffer = try exportFunction(instance, "autocode_buffer", &.{});
    const dispatch = try exportFunction(instance, "autocode_call", &.{.i32});
    var result: [1]u64 = undefined;
    try store.call(version, &.{}, &result);
    if (result[0] != sdk.version) return error.InvalidAbi;
    try store.call(buffer, &.{}, &result);
    const offset = result[0];
    const dest = memory.slice(offset, sdk.capacity) orelse return error.InvalidAbi;
    @memcpy(dest[0..input.len], input);
    try store.call(dispatch, &.{input.len}, &result);
    const len: i32 = @bitCast(@as(u32, @truncate(result[0])));
    if (len < 0) return error.GuestRejected;
    if (len == 0) return null;
    if (len > sdk.capacity) return error.InvalidResponse;
    const output = memory.slice(offset, @intCast(len)) orelse return error.InvalidResponse;
    if (!std.unicode.utf8ValidateSlice(output)) return error.InvalidResponse;
    const parsed = std.json.parseFromSlice(sdk.Response, gpa, output, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse;
    defer parsed.deinit();
    const path = parsed.value.path;
    if (path.len == 0) return error.InvalidResponse;
    for ([_]?[]const u8{ request.configured_path, request.discovered_path }) |candidate| {
        if (candidate) |allowed| {
            if (std.mem.eql(u8, path, allowed)) return try gpa.dupe(u8, path);
        }
    }
    return error.InvalidResponse;
}

fn exportFunction(
    instance: *const wasm.Instance,
    name: []const u8,
    params: []const wasm.ValType,
) Error!*const wasm.Func {
    const function = instance.func(name) orelse return error.InvalidAbi;
    if (!function.type.eql(.{ .params = params, .results = &.{.i32} }))
        return error.InvalidAbi;
    return function;
}

fn noImport(_: ?*anyopaque, _: []const u8, _: []const u8) ?wasm.Extern {
    return null;
}

test "guest rejects malformed UTF-8 JSON request" {
    const request: sdk.Request = .{ .configured_path = null, .discovered_path = null };
    try std.testing.expectError(error.GuestRejected, exchange(
        std.testing.allocator,
        @embedFile("zls_wasm"),
        "{",
        request,
    ));
    try std.testing.expectError(error.GuestRejected, exchange(
        std.testing.allocator,
        @embedFile("zls_wasm"),
        "{\"configured_path\":\"\xff\",\"discovered_path\":null}",
        request,
    ));
}

test "zls candidate selection preserves configured path, then tries discovery" {
    const t = std.testing;
    const bytes = @embedFile("zls_wasm");
    const configured = "C:\\我的工具\\zls.exe";
    const discovered = "C:\\bin\\zls.exe";
    const first = (try selectZls(t.allocator, bytes, .{
        .configured_path = configured,
        .discovered_path = discovered,
    })).?;
    defer t.allocator.free(first);
    try t.expectEqualStrings(configured, first);
    const second = (try selectZls(t.allocator, bytes, .{
        .configured_path = null,
        .discovered_path = discovered,
    })).?;
    defer t.allocator.free(second);
    try t.expectEqualStrings(discovered, second);
    try t.expectEqual(null, try selectZls(t.allocator, bytes, .{
        .configured_path = null,
        .discovered_path = null,
    }));
    try t.expectError(error.InvalidAbi, selectZls(t.allocator, @embedFile("guest_wasm"), .{
        .configured_path = null,
        .discovered_path = null,
    }));
}

test "host rejects invalid input and bounds module size before decoding" {
    const t = std.testing;
    try t.expectError(error.InvalidRequest, selectZls(t.allocator, @embedFile("zls_wasm"), .{
        .configured_path = "zls\x00.exe",
        .discovered_path = null,
    }));
    const oversized = try t.allocator.alloc(u8, 256 * 1024 + 1);
    defer t.allocator.free(oversized);
    try t.expectError(error.ResourceLimit, selectZls(t.allocator, oversized, .{
        .configured_path = null,
        .discovered_path = null,
    }));
}

test "host rejects incompatible ABI version, signature and buffer offset" {
    const t = std.testing;
    const request: sdk.Request = .{ .configured_path = null, .discovered_path = null };
    inline for (.{ "abi_version", "abi_signature", "abi_offset" }) |fixture| {
        try t.expectError(error.InvalidAbi, selectZls(t.allocator, @embedFile(fixture), request));
    }
}

test "host rejects oversized, malformed and non-candidate responses" {
    const t = std.testing;
    const request: sdk.Request = .{ .configured_path = "zls", .discovered_path = null };
    inline for (.{ "abi_oversized", "abi_json", "abi_candidate" }) |fixture| {
        try t.expectError(
            error.InvalidResponse,
            selectZls(t.allocator, @embedFile(fixture), request),
        );
    }
}
