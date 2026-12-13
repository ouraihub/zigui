//! Format negotiation and binary export shared by evaluation and processing.

const std = @import("std");
const geo = @import("zigui_forma_mesh");
const formats = @import("zigui_forma_formats");
const render = @import("zigui_forma_render");
const Response = @import("ServerResponse.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const failure = Response.failure;

/// Measure request execution on the same awake clock as the HTTP handler.
pub fn elapsed(io: Io, start: Io.Timestamp) f64 {
    const ns = start.durationTo(Io.Clock.awake.now(io)).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Match an import or export format case-insensitively without allocating.
pub fn extensionEnum(comptime T: type, s: []const u8) ?T {
    inline for (@typeInfo(T).@"enum".field_names) |name| {
        if (std.ascii.eqlIgnoreCase(s, name)) return @field(T, name);
    }
    return null;
}

const Export = enum {
    glb,
    obj,
    stl,
    @"3mf",
    step,
    stp,
    png,
    svg,

    fn mime(self: Export) []const u8 {
        return switch (self) {
            .glb => "model/gltf-binary",
            .obj => Response.text_type,
            .stl => "model/stl",
            .@"3mf" => "model/3mf",
            .step, .stp => "application/step",
            .png => "image/png",
            .svg => "image/svg+xml",
        };
    }

    fn encode(
        self: Export,
        gpa: Allocator,
        mesh: *const geo.Mesh,
        pixels: usize,
        title: []const u8,
    ) ![]u8 {
        return switch (self) {
            .glb => formats.encode(gpa, mesh, .glb),
            .obj => formats.encode(gpa, mesh, .obj),
            .stl => formats.encode(gpa, mesh, .stl),
            .@"3mf" => formats.encode(gpa, mesh, .three_mf),
            .step, .stp => formats.encode(gpa, mesh, .step),
            .png => render.png(gpa, mesh, pixels),
            .svg => render.svg(gpa, mesh, title),
        };
    }
};

/// Encode a borrowed mesh. The response owns the encoded bytes until deinit.
pub fn exportMesh(
    scratch: Allocator,
    gpa: Allocator,
    io: Io,
    start: Io.Timestamp,
    mesh: *const geo.Mesh,
    fmt: []const u8,
    pixels: usize,
    title: []const u8,
) Allocator.Error!Response {
    const kind = extensionEnum(Export, fmt) orelse return failure(
        scratch,
        .bad_request,
        try std.fmt.allocPrint(scratch, "unsupported output format '{s}'", .{fmt}),
    );
    const bytes = kind.encode(gpa, mesh, pixels, title) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return failure(scratch, .bad_request, @errorName(err));
    };
    errdefer gpa.free(bytes);
    var inv = try geo.Invariants.compute(gpa, mesh);
    defer inv.deinit(gpa);
    return .{
        .mime = kind.mime(),
        .body = bytes,
        .body_allocator = gpa,
        .elapsed_ms = elapsed(io, start),
        .mesh = .{
            .watertight = inv.watertight,
            .non_manifold_edges = inv.non_manifold_edges,
            .verts = inv.verts,
            .faces = inv.faces,
        },
    };
}
