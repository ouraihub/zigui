//! Headless four-view previews and dimensioned vector drawings.

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const common = @import("common.zig");
const png_encode = @import("png_encode.zig");

const Allocator = std.mem.Allocator;
const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;
pub const Error = common.Error;
const Cam = struct {
    right: Vec3,
    up: Vec3,
    fwd: Vec3,

    fn from(view: Vec3, world_up: Vec3) Cam {
        const fwd = view.normalized();
        const right = fwd.cross(world_up).normalized();
        return .{ .right = right, .up = right.cross(fwd).normalized(), .fwd = fwd };
    }
};

const Point = struct { x: f64, y: f64, z: f64 };
const View = struct { cam: Cam, x: usize, y: usize };

/// Render a square RGB PNG; size must be 128–2048. Caller owns the returned bytes.
pub fn png(gpa: Allocator, mesh: *const Mesh, size: usize) Error![]u8 {
    if (size < 128 or size > 2048) return error.InvalidSize;
    var prepared = try common.prepare(gpa, mesh);
    defer prepared.deinit(gpa);
    const pixels_len = std.math.mul(
        usize,
        std.math.mul(usize, size, size) catch return error.OutOfMemory,
        3,
    ) catch return error.OutOfMemory;
    const pixels = try gpa.alloc(u8, pixels_len);
    defer gpa.free(pixels);
    var depth = try gpa.alloc(f64, size * size);
    defer gpa.free(depth);
    for (0..size) |y| for (0..size) |x| {
        const t = @as(f64, @floatFromInt(y)) / @as(f64, @floatFromInt(size));
        const i = (y * size + x) * 3;
        pixels[i] = @intFromFloat(246.0 - 12.0 * t);
        pixels[i + 1] = @intFromFloat(248.0 - 11.0 * t);
        pixels[i + 2] = @intFromFloat(252.0 - 8.0 * t);
        depth[y * size + x] = std.math.inf(f64);
    };

    const half = size / 2;
    const views = [_]View{
        .{ .cam = Cam.from(.{ .x = 0, .y = 1, .z = 0 }, Vec3.unit_z), .x = 0, .y = 0 },
        .{ .cam = Cam.from(.{ .x = -1, .y = 0, .z = 0 }, Vec3.unit_z), .x = half, .y = 0 },
        .{ .cam = Cam.from(.{ .x = 0, .y = 0, .z = -1 }, Vec3.unit_y), .x = 0, .y = half },
        .{ .cam = Cam.from(.{ .x = -1, .y = 1, .z = -0.78 }, Vec3.unit_z), .x = half, .y = half },
    };
    const center = prepared.bounds.center();
    const diameter = prepared.bounds.size().len();
    if (!center.isFinite() or !std.math.isFinite(diameter)) return error.NonFiniteData;
    const radius = @max(diameter * 0.5, 1e-9);
    if (!std.math.isFinite(radius)) return error.NonFiniteData;
    var triangulator: forma_mesh.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    for (views) |view| {
        const scale = 0.42 * @as(f64, @floatFromInt(half)) / radius;
        if (!std.math.isFinite(scale)) return error.NonFiniteData;
        const key = view.cam.right.scale(0.45).add(view.cam.up.scale(0.65))
            .sub(view.cam.fwd.scale(0.62)).normalized();
        const fill = view.cam.right.scale(-0.6).add(view.cam.up.scale(0.3))
            .sub(view.cam.fwd.scale(0.5)).normalized();
        for (mesh.faces.items, 0..) |face, fi| {
            const base = common.color(mesh, face.mat_id);
            const n = prepared.normals[fi];
            if (n.dot(view.cam.fwd) > 0.05) continue;
            const lum = 0.24 + 0.16 * (0.5 + 0.5 * n.z) + 0.52 * @abs(n.dot(key)) +
                0.18 * @max(n.dot(fill), 0);
            const col = [3]u8{
                @intFromFloat(@min(@max(base[0] * lum * 255.0, 0), 255)),
                @intFromFloat(@min(@max(base[1] * lum * 255.0, 0), 255)),
                @intFromFloat(@min(@max(base[2] * lum * 255.0, 0), 255)),
            };
            for (try triangulator.run(gpa, mesh, fi)) |tri| {
                const a = project(
                    mesh.verts.items[tri[0]],
                    center,
                    view.cam,
                    scale,
                    view.x,
                    view.y,
                    half,
                    radius,
                );
                const b = project(
                    mesh.verts.items[tri[1]],
                    center,
                    view.cam,
                    scale,
                    view.x,
                    view.y,
                    half,
                    radius,
                );
                const c = project(
                    mesh.verts.items[tri[2]],
                    center,
                    view.cam,
                    scale,
                    view.x,
                    view.y,
                    half,
                    radius,
                );
                rasterTriangle(pixels, depth, size, a, b, c, col, view.x, view.y, half);
            }
        }
        for (prepared.edges) |edge| {
            if (!common.edgeSharp(edge, prepared.normals)) continue;
            const a = project(
                mesh.verts.items[edge.a],
                center,
                view.cam,
                scale,
                view.x,
                view.y,
                half,
                radius,
            );
            const b = project(
                mesh.verts.items[edge.b],
                center,
                view.cam,
                scale,
                view.x,
                view.y,
                half,
                radius,
            );
            drawLine(
                pixels,
                depth,
                size,
                a,
                b,
                .{ 32, 42, 58 },
                view.x,
                view.y,
                half,
                scale,
            );
        }
        const label = if (view.y == 0)
            (if (view.x == 0) "F" else "R")
        else
            (if (view.x == 0) "T" else "I");
        drawLabel(
            pixels,
            size,
            view.x + 8,
            view.y + 8,
            label,
        );
    }
    for (0..size) |i| {
        const a = (half * size + i) * 3;
        pixels[a] = 196;
        pixels[a + 1] = 204;
        pixels[a + 2] = 218;
        const b = (i * size + half) * 3;
        pixels[b] = 196;
        pixels[b + 1] = 204;
        pixels[b + 2] = 218;
    }
    return png_encode.encode(gpa, size, pixels);
}

fn project(
    p: Vec3,
    center: Vec3,
    cam: Cam,
    scale: f64,
    vx: usize,
    vy: usize,
    half: usize,
    radius: f64,
) Point {
    const d = p.sub(center);
    return .{
        .x = @as(f64, @floatFromInt(vx)) +
            @as(f64, @floatFromInt(half)) * 0.5 + d.dot(cam.right) * scale,
        .y = @as(f64, @floatFromInt(vy)) +
            @as(f64, @floatFromInt(half)) * 0.5 - d.dot(cam.up) * scale,
        .z = d.dot(cam.fwd) / radius,
    };
}

fn rasterTriangle(
    pixels: []u8,
    depth: []f64,
    width: usize,
    a: Point,
    b: Point,
    c: Point,
    col: [3]u8,
    vx: usize,
    vy: usize,
    half: usize,
) void {
    const area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y);
    if (@abs(area) < 1e-9) return;
    const min_x = @max(
        @as(i32, @intCast(vx)),
        @as(i32, @intFromFloat(@floor(@min(a.x, @min(b.x, c.x))))),
    );
    const max_x = @min(
        @as(i32, @intCast(vx + half - 1)),
        @as(i32, @intFromFloat(@ceil(@max(a.x, @max(b.x, c.x))))),
    );
    const min_y = @max(
        @as(i32, @intCast(vy)),
        @as(i32, @intFromFloat(@floor(@min(a.y, @min(b.y, c.y))))),
    );
    const max_y = @min(
        @as(i32, @intCast(vy + half - 1)),
        @as(i32, @intFromFloat(@ceil(@max(a.y, @max(b.y, c.y))))),
    );
    if (min_x > max_x or min_y > max_y) return;
    const sign = if (area > 0) @as(f64, 1) else @as(f64, -1);
    const x0: usize = @intCast(min_x);
    const x1: usize = @intCast(max_x + 1);
    const y0: usize = @intCast(min_y);
    const y1: usize = @intCast(max_y + 1);
    for (y0..y1) |y| for (x0..x1) |x| {
        const px = @as(f64, @floatFromInt(x)) + 0.5;
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        const w0 = ((b.x - px) * (c.y - py) - (c.x - px) * (b.y - py)) * sign;
        const w1 = ((c.x - px) * (a.y - py) - (a.x - px) * (c.y - py)) * sign;
        const w2 = ((a.x - px) * (b.y - py) - (b.x - px) * (a.y - py)) * sign;
        if (w0 < 0 or w1 < 0 or w2 < 0) continue;
        const z = a.z + (w1 / @abs(area)) * (b.z - a.z) + (w2 / @abs(area)) * (c.z - a.z);
        const pi = y * width + x;
        if (z < depth[pi]) {
            depth[pi] = z;
            @memcpy(pixels[pi * 3 .. pi * 3 + 3], &col);
        }
    };
}

fn drawLine(
    pixels: []u8,
    depth: []f64,
    width: usize,
    a: Point,
    b: Point,
    col: [3]u8,
    vx: usize,
    vy: usize,
    half: usize,
    scale: f64,
) void {
    const steps_f = @ceil(@max(@abs(b.x - a.x), @abs(b.y - a.y)));
    if (steps_f <= 0 or steps_f > 4096) return;
    const steps: usize = @intFromFloat(steps_f);
    for (0..steps + 1) |i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
        const x: i32 = @intFromFloat(@round(a.x + (b.x - a.x) * t));
        const y: i32 = @intFromFloat(@round(a.y + (b.y - a.y) * t));
        if (x < @as(i32, @intCast(vx)) or y < @as(i32, @intCast(vy)) or
            x >= @as(i32, @intCast(vx + half)) or y >= @as(i32, @intCast(vy + half)))
            continue;
        const pi = @as(usize, @intCast(y)) * width + @as(usize, @intCast(x));
        const tol = 0.002 / @max(scale, 1e-9);
        if (a.z + (b.z - a.z) * t - 5.0 * tol <= depth[pi] + tol) {
            const off = pi * 3;
            for (0..3) |k| {
                pixels[off + k] = @intCast(
                    (@as(u16, pixels[off + k]) * 3 + @as(u16, col[k]) * 5) / 8,
                );
            }
        }
    }
}

fn drawLabel(pixels: []u8, width: usize, x0: usize, y: usize, text: []const u8) void {
    var x = x0;
    for (text) |ch| {
        const glyph: [5]u8 = switch (ch) {
            'F' => .{ 7, 4, 6, 4, 4 },
            'R' => .{ 6, 5, 6, 5, 5 },
            'T' => .{ 7, 2, 2, 2, 2 },
            'I' => .{ 7, 2, 2, 2, 7 },
            else => .{ 0, 0, 0, 0, 0 },
        };
        for (glyph, 0..) |bits, row| {
            for (0..3) |col| {
                if ((bits & (@as(u8, 1) << @intCast(2 - col))) == 0) continue;
                for (0..2) |dy| for (0..2) |dx| {
                    const px = x + col * 2 + dx;
                    const py = y + row * 2 + dy;
                    if (px < width and py < width) {
                        @memcpy(pixels[(py * width + px) * 3 ..][0..3], &[_]u8{ 70, 82, 102 });
                    }
                };
            }
        }
        x += 8;
    }
}

/// Draw four vector views with envelope dimensions in meters. Caller owns the SVG bytes.
pub fn svg(gpa: Allocator, mesh: *const Mesh, title: []const u8) Error![]u8 {
    const utf8 = std.unicode.Utf8View.init(title) catch return error.InvalidTitle;
    var codepoints = utf8.iterator();
    while (codepoints.nextCodepoint()) |cp| switch (cp) {
        0x9, 0xa, 0xd, 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff => {},
        else => return error.InvalidTitle,
    };
    var prepared = try common.prepare(gpa, mesh);
    defer prepared.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(
        gpa,
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 1200 900\"" ++
            " width=\"1200\" height=\"900\">\n" ++
            "<rect width=\"1200\" height=\"900\" fill=\"#f8fafc\"/>\n" ++
            "<rect x=\"20\" y=\"20\" width=\"1160\" height=\"860\"" ++
            " fill=\"none\" stroke=\"#1e293b\"/>\n",
    );
    const center = prepared.bounds.center();
    const radius = @max(prepared.bounds.size().len() * 0.5, 1e-9);
    const dims = prepared.bounds.size();
    const views = [_]struct {
        label: []const u8,
        cam: Cam,
        x: f64,
        y: f64,
        w: f64,
        h: f64,
        dh: f64,
        dv: f64,
    }{
        .{
            .label = "FRONT (X-Z)",
            .cam = Cam.from(.{ .x = 0, .y = 1, .z = 0 }, Vec3.unit_z),
            .x = 20,
            .y = 20,
            .w = 580,
            .h = 430,
            .dh = dims.x,
            .dv = dims.z,
        },
        .{
            .label = "RIGHT (Y-Z)",
            .cam = Cam.from(.{ .x = -1, .y = 0, .z = 0 }, Vec3.unit_z),
            .x = 600,
            .y = 20,
            .w = 580,
            .h = 430,
            .dh = dims.y,
            .dv = dims.z,
        },
        .{
            .label = "TOP (X-Y)",
            .cam = Cam.from(.{ .x = 0, .y = 0, .z = -1 }, Vec3.unit_y),
            .x = 20,
            .y = 450,
            .w = 580,
            .h = 430,
            .dh = dims.x,
            .dv = dims.y,
        },
        .{
            .label = "ISOMETRIC 3/4",
            .cam = Cam.from(.{ .x = -1, .y = 1, .z = -0.78 }, Vec3.unit_z),
            .x = 600,
            .y = 450,
            .w = 580,
            .h = 340,
            .dh = 0,
            .dv = 0,
        },
    };
    for (views) |view| {
        const scale = 0.34 * @min(view.w, view.h) / radius;
        const cx = view.x + view.w * 0.5;
        const cy = view.y + view.h * 0.5;
        try out.print(
            gpa,
            "<text x=\"{d:.1}\" y=\"{d:.1}\" font-family=\"monospace\" font-size=\"13\"" ++
                " fill=\"#475569\">{s}</text>\n<g stroke=\"#0f172a\" stroke-width=\"1.35\">",
            .{ view.x + 16, view.y + 26, view.label },
        );
        var drew_edge = false;
        for (prepared.edges) |edge| {
            const silhouette = if (edge.second) |other|
                (prepared.normals[edge.first].dot(view.cam.fwd) < -1e-9) !=
                    (prepared.normals[other].dot(view.cam.fwd) < -1e-9)
            else
                true;
            if (!silhouette and !common.edgeSharp(edge, prepared.normals)) continue;
            const pa = projectSvg(mesh.verts.items[edge.a], center, view.cam, scale, cx, cy);
            const pb = projectSvg(mesh.verts.items[edge.b], center, view.cam, scale, cx, cy);
            drew_edge = true;
            try out.print(
                gpa,
                "<line x1=\"{d:.2}\" y1=\"{d:.2}\" x2=\"{d:.2}\" y2=\"{d:.2}\"/>\n",
                .{ pa.x, pa.y, pb.x, pb.y },
            );
        }
        try out.appendSlice(gpa, "</g>\n");
        if (view.dh > 0 and drew_edge) {
            const lo = projectSvg(prepared.bounds.min, center, view.cam, scale, cx, cy);
            const hi = projectSvg(prepared.bounds.max, center, view.cam, scale, cx, cy);
            const min_x, const max_x = .{ @min(lo.x, hi.x), @max(lo.x, hi.x) };
            const min_y, const max_y = .{ @min(lo.y, hi.y), @max(lo.y, hi.y) };
            const dy = max_y + 24;
            const dx = max_x + 24;
            try out.print(
                gpa,
                "<g fill=\"#2563eb\" font-family=\"monospace\" font-size=\"12\">" ++
                    "<path fill=\"none\" stroke=\"#2563eb\" d=\"M{d:.1},{d:.1} V{d:.1} H{d:.1}" ++
                    " V{d:.1} M{d:.1},{d:.1} H{d:.1} V{d:.1} H{d:.1}\"/>" ++
                    "<text x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\">{d:.6} m</text>" ++
                    "<text x=\"{d:.1}\" y=\"{d:.1}\" transform=\"rotate(-90 {d:.1} {d:.1})\"" ++
                    " text-anchor=\"middle\">{d:.6} m</text></g>\n",
                .{
                    min_x,
                    max_y + 3,
                    dy,
                    max_x,
                    max_y + 3,
                    max_x + 3,
                    min_y,
                    dx,
                    max_y,
                    max_x + 3,
                    (min_x + max_x) * 0.5,
                    dy + 16,
                    view.dh,
                    dx + 15,
                    (min_y + max_y) * 0.5,
                    dx + 15,
                    (min_y + max_y) * 0.5,
                    view.dv,
                },
            );
        }
    }
    try out.appendSlice(
        gpa,
        "<rect x=\"615\" y=\"795\" width=\"555\" height=\"75\"" ++
            " fill=\"white\" stroke=\"#1e293b\"/>" ++
            "<text x=\"628\" y=\"815\" font-family=\"monospace\" font-weight=\"700\">PART: ",
    );
    try xmlEscape(&out, gpa, title);
    try out.print(
        gpa,
        "</text><text x=\"628\" y=\"844\" font-family=\"monospace\">" ++
            "SIZE: {d:.3} x {d:.3} x {d:.3} m</text></svg>\n",
        .{ dims.x, dims.y, dims.z },
    );
    return out.toOwnedSlice(gpa);
}

fn projectSvg(p: Vec3, center: Vec3, cam: Cam, scale: f64, cx: f64, cy: f64) Point {
    const d = p.sub(center);
    return .{
        .x = cx + d.dot(cam.right) * scale,
        .y = cy - d.dot(cam.up) * scale,
        .z = d.dot(cam.fwd),
    };
}

fn xmlEscape(out: *std.ArrayList(u8), gpa: Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(gpa, "&amp;"),
        '<' => try out.appendSlice(gpa, "&lt;"),
        '>' => try out.appendSlice(gpa, "&gt;"),
        '"' => try out.appendSlice(gpa, "&quot;"),
        '\'' => try out.appendSlice(gpa, "&apos;"),
        else => try out.append(gpa, c),
    };
}

test "render rejects invalid input" {
    try std.testing.expectError(error.InvalidSize, png(std.testing.allocator, &Mesh.empty, 64));
    try std.testing.expectError(error.EmptyMesh, svg(std.testing.allocator, &Mesh.empty, "x"));
}
