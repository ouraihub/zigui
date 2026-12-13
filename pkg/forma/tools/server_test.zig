//! In-memory HTTP requests covering the server's public routes and asset isolation.

const std = @import("std");
const formats = @import("zigui_forma_formats");
const http = @import("server_http.zig");
const Response = @import("ServerResponse.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;

fn testRequest(
    scratch: Allocator,
    method: []const u8,
    path: []const u8,
    payload: []const u8,
) !Response {
    const wire = try std.fmt.allocPrint(
        scratch,
        "{s} {s} HTTP/1.1\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ method, path, payload.len, payload },
    );
    var in: Io.Reader = .fixed(wire);
    var out: Io.Writer.Discarding = .init(&.{});
    return (try http.handleConnection(
        scratch,
        std.testing.allocator,
        std.testing.io,
        3,
        &in,
        &out.writer,
        null,
    )) orelse error.NoResponse;
}

test "HTTP evaluates, isolates uploaded assets, and processes geometry" {
    const expect = std.testing.expect;
    const expectEqual = std.testing.expectEqual;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source = "v 1 2 3\nv 2 2 3\nv 1 4 3\nv 1 2 6\nf 1 3 2\nf 1 2 4\nf 1 4 3\nf 2 3 4\n";
    const encoder = std.base64.standard.Encoder;
    var b64: [encoder.calcSize(source.len)]u8 = undefined;
    const asset = encoder.encode(&b64, source);
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .code = "piece=load(\"item.obj\")",
        .assets = .{ .@"item.obj" = asset },
    }, .{});
    const reply = try testRequest(a, "POST", "/v1/eval", payload);
    try expectEqual(.ok, reply.status);
    const body = try std.json.parseFromSliceLeaky(Value, a, reply.body, .{});
    try expectEqual(true, body.object.get("ok").?.bool);
    const part = body.object.get("parts").?.object.get("piece").?;
    try expectEqual(@as(i64, 4), part.object.get("faces").?.integer);
    try expect(part.object.get("tags").? == .object);
    try expect(reply.elapsed_ms != null);

    const denied = try testRequest(
        a,
        "POST",
        "/v1/eval",
        "{\"code\":\"piece=load(\\\"item.obj\\\")\"}",
    );
    try expectEqual(.unprocessable_entity, denied.status);
    try expect(std.mem.indexOf(u8, denied.body, "FilesystemImportDisabled") != null);
    const blend = try testRequest(
        a,
        "POST",
        "/v1/eval",
        "{\"code\":\"piece=box(1,1,1)\",\"format\":\".BLEND\"}",
    );
    try expectEqual(.bad_request, blend.status);

    const request = try std.json.Stringify.valueAlloc(a, .{
        .asset_base64 = asset,
        .input_format = ".OBJ",
        .output_format = "obj",
        .scale = [3]f64{ 2, 3, 4 },
        .center_z0 = true,
    }, .{});
    const processed = try testRequest(a, "POST", "/v1/process", request);
    defer processed.deinit();
    try expectEqual(.ok, processed.status);
    var mesh = try formats.decode(std.testing.allocator, processed.body, .obj, .{}, 1);
    defer mesh.deinit(std.testing.allocator);
    try expectEqual([3]f64{ -1, -3, 0 }, mesh.aabb().min.toArray());
    try expectEqual([3]f64{ 1, 3, 12 }, mesh.aabb().max.toArray());
    var response_buf: Io.Writer.Allocating = .init(a);
    try processed.send(&response_buf.writer);
    try expect(std.mem.indexOf(u8, response_buf.written(), "X-Forma-Watertight: true\r\n") != null);
    try expect(std.mem.indexOf(u8, response_buf.written(), "X-Forma-Faces: 4\r\n") != null);

    const stl = try testRequest(
        a,
        "POST",
        "/v1/eval",
        "{\"code\":\"ball=sphere(1,segs=20)\",\"format\":\"stl\"}",
    );
    defer stl.deinit();
    try expectEqual(.ok, stl.status);
    const unpadded = std.base64.url_safe_no_pad.Encoder;
    const stl_b64 = try a.alloc(u8, unpadded.calcSize(stl.body.len));
    const simplify = try std.json.Stringify.valueAlloc(a, .{
        .asset_base64 = unpadded.encode(stl_b64, stl.body),
        .input_format = "stl",
        .decimate = 1,
        .target_faces = 120,
    }, .{});
    const simplified = try testRequest(a, "POST", "/v1/process", simplify);
    defer simplified.deinit();
    try expectEqual(.ok, simplified.status);
    try expect(std.mem.startsWith(u8, simplified.body, "glTF"));
    try expect(simplified.mesh.?.watertight);
    try expect(stl.mesh.?.faces > simplified.mesh.?.faces);
    try expectEqual(@as(usize, 120), simplified.mesh.?.faces);
}

test "HTTP negotiates grammar and rejects oversized or malformed input" {
    const expectEqual = std.testing.expectEqual;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const health = try testRequest(a, "GET", "/health", "");
    try expectEqual(.ok, health.status);
    const state = try std.json.parseFromSliceLeaky(Value, a, health.body, .{});
    try expectEqual(@as(i64, 3), state.object.get("workers").?.integer);
    const spec = try testRequest(a, "GET", "/spec?dialect=compact&gbnf=1", "");
    try expectEqual(.ok, spec.status);
    try std.testing.expectEqualStrings(Response.text_type, spec.mime);
    try std.testing.expect(std.mem.startsWith(u8, spec.body, "root ::="));
    const compact = try testRequest(
        a,
        "POST",
        "/v1/eval",
        "{\"dialect\":\"FORMA-DSL\",\"code\":\"box piece 1 2 3\"}",
    );
    try expectEqual(.ok, compact.status);
    const unknown = try testRequest(a, "GET", "/specification", "");
    try expectEqual(.not_found, unknown.status);
    const invalid = try testRequest(a, "POST", "/v1/process", "{\"asset_base64\":\"?\"}");
    try expectEqual(.bad_request, invalid.status);

    var in: Io.Reader = .fixed("POST /v1/eval HTTP/1.1\r\nContent-Length: 16777217\r\n\r\n");
    var out: Io.Writer.Discarding = .init(&.{});
    const oversized = (try http.handleConnection(
        a,
        std.testing.allocator,
        std.testing.io,
        1,
        &in,
        &out.writer,
        null,
    )).?;
    try expectEqual(.payload_too_large, oversized.status);
}
