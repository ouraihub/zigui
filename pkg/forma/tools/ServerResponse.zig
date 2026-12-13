//! One HTTP response: bodies borrow request storage unless body_allocator is set.

const std = @import("std");
const geo = @import("zigui_forma_mesh");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Response = @This();

const json_type = "application/json; charset=utf-8";
/// MIME for the grammar and OBJ text.
pub const text_type = "text/plain; charset=utf-8";

/// Allocation-free fallback if the request cannot be served.
pub const internal_error: Response = .{
    .status = .internal_server_error,
    .body = "{\"ok\":false,\"error\":\"internal server error\"}",
};

status: std.http.Status = .ok,
mime: []const u8 = json_type,
body: []const u8,
elapsed_ms: ?f64 = null,
mesh: ?MeshHeaders = null,
body_allocator: ?Allocator = null,

const MeshHeaders = struct {
    watertight: bool,
    non_manifold_edges: usize,
    verts: usize,
    faces: usize,
};

/// Release an owned export body after sending, including on write failure.
pub fn deinit(self: Response) void {
    if (self.body_allocator) |gpa| gpa.free(self.body);
}

/// Write the headers and body to a single-use connection and flush it.
pub fn send(self: Response, out: *Io.Writer) Io.Writer.Error!void {
    try out.print(
        "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\n" ++
            "Content-Length: {d}\r\nConnection: close\r\n",
        .{ @backingInt(self.status), self.status.phrase().?, self.mime, self.body.len },
    );
    if (self.elapsed_ms) |ms|
        try out.print("X-Forma-Exec-Ms: {f}\r\n", .{geo.decimal.fixed(ms, 2)});
    if (self.mesh) |inv| try out.print(
        "X-Forma-Watertight: {}\r\nX-Forma-NonManifold: {d}\r\n" ++
            "X-Forma-Verts: {d}\r\nX-Forma-Faces: {d}\r\n",
        .{ inv.watertight, inv.non_manifold_edges, inv.verts, inv.faces },
    );
    try out.writeAll("\r\n");
    try out.writeAll(self.body);
    try out.flush();
}

/// Serialize data into the request arena; the response borrows its bytes.
pub fn json(gpa: Allocator, status: std.http.Status, data: anytype) Allocator.Error!Response {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(gpa, data, .{}) };
}

/// Return a JSON failure envelope backed by the request arena.
pub fn failure(
    gpa: Allocator,
    status: std.http.Status,
    message: []const u8,
) Allocator.Error!Response {
    return json(gpa, status, .{ .ok = false, .@"error" = message });
}
