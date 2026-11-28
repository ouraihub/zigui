//! Anti-aliased polygon fill by accumulated signed area (one cell per pixel, exact horizontal
//! coverage) and stroke expansion into fillable polygons.
const std = @import("std");
const path = @import("path.zig");
const Allocator = std.mem.Allocator;
const Point = path.Point;
const Contour = path.Contour;

pub const FillRule = enum { nonzero, evenodd };

/// Per-pixel coverage in 0..1 for `contours` (closed implicitly) inside a w×h grid.
/// `cover` must hold w*h values; it is overwritten.
pub fn fill(
    gpa: Allocator,
    contours: []const Contour,
    rule: FillRule,
    w: u32,
    h: u32,
    cover: []f32,
) Allocator.Error!void {
    std.debug.assert(cover.len == @as(usize, w) * h);
    @memset(cover, 0);
    if (w == 0 or h == 0) return;
    // Winding per subsample row: 4 rows per pixel, sampled at 1/8, 3/8, 5/8, 7/8.
    const rows = h * samples;
    const cells = try gpa.alloc(f32, w + 1);
    defer gpa.free(cells);
    for (0..rows) |row| {
        const y = (@as(f32, @floatFromInt(row)) + 0.5) / samples;
        @memset(cells, 0);
        const line = cells[0 .. w + 1];
        var crossings: usize = 0;
        for (contours) |contour| {
            const pts = contour.points;
            if (pts.len < 2) continue;
            for (pts, 0..) |a, i| {
                const b = pts[(i + 1) % pts.len];
                if (a.y == b.y) continue;
                const down = a.y < b.y;
                const top = if (down) a else b;
                const bottom = if (down) b else a;
                if (y < top.y or y >= bottom.y) continue;
                const t = (y - top.y) / (bottom.y - top.y);
                const x = top.x + t * (bottom.x - top.x);
                const dir: f32 = if (down) 1 else -1;
                deposit(line, w, x, dir);
                crossings += 1;
            }
        }
        if (crossings == 0) continue;
        // Integrate along the row: winding at each pixel, with fractional edge pixels.
        var winding: f32 = 0;
        const out_row = (row / samples) * w;
        for (0..w) |x| {
            winding += line[x];
            const covered = switch (rule) {
                .nonzero => @min(1, @abs(winding)),
                .evenodd => blk: {
                    const m = @mod(@abs(winding), 2);
                    break :blk if (m > 1) 2 - m else m;
                },
            };
            cover[out_row + x] += covered / samples;
        }
    }
}

const samples = 4;

/// Adds a crossing at `x` to a row, splitting it between the two pixels it falls in so the
/// integrated winding ramps across the edge pixel.
fn deposit(line: []f32, w: u32, x: f32, dir: f32) void {
    const fw: f32 = @floatFromInt(w);
    if (x <= 0) {
        line[0] += dir;
        return;
    }
    if (x >= fw) return;
    const cell: usize = @intFromFloat(@floor(x));
    const frac = x - @floor(x);
    line[cell] += dir * (1 - frac);
    line[cell + 1] += dir * frac;
}

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

pub const StrokeStyle = struct {
    width: f32,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = 4,
};

/// Expands each contour into closed polygons covering the stroke, filled nonzero.
pub fn stroke(
    arena: Allocator,
    contours: []const Contour,
    style: StrokeStyle,
) Allocator.Error![]const Contour {
    var out: std.ArrayList(Contour) = .empty;
    const r = style.width / 2;
    if (r <= 0) return out.items;
    for (contours) |contour| {
        const pts = contour.points;
        if (pts.len == 0) continue;
        const n = pts.len;
        const segs = if (contour.closed) n else n - 1;
        if (segs == 0) {
            // A zero-length subpath draws only round or square caps.
            if (style.cap != .butt) try cap(
                arena,
                &out,
                pts[0],
                .{ .x = 1, .y = 0 },
                r,
                style.cap,
                true,
            );
            continue;
        }
        for (0..segs) |i| {
            const a = pts[i];
            const b = pts[(i + 1) % n];
            const d = unitVector(a, b) orelse continue;
            const nx = -d.y * r;
            const ny = d.x * r;
            try quad(arena, &out, .{
                .{ .x = a.x + nx, .y = a.y + ny }, .{ .x = b.x + nx, .y = b.y + ny },
                .{ .x = b.x - nx, .y = b.y - ny }, .{ .x = a.x - nx, .y = a.y - ny },
            });
        }
        // Joins at interior vertices (and at the start of a closed contour).
        const first_join: usize = if (contour.closed) 0 else 1;
        const last_join: usize = if (contour.closed) n else n - 1;
        var i = first_join;
        while (i < last_join) : (i += 1) {
            const prev = pts[(i + n - 1) % n];
            const here = pts[i];
            const next = pts[(i + 1) % n];
            const d0 = unitVector(prev, here) orelse continue;
            const d1 = unitVector(here, next) orelse continue;
            try join(arena, &out, here, d0, d1, r, style);
        }
        if (!contour.closed and style.cap != .butt) {
            if (unitVector(pts[1], pts[0])) |d| try cap(
                arena,
                &out,
                pts[0],
                d,
                r,
                style.cap,
                false,
            );
            if (unitVector(pts[n - 2], pts[n - 1])) |d| try cap(
                arena,
                &out,
                pts[n - 1],
                d,
                r,
                style.cap,
                false,
            );
        }
    }
    return out.items;
}

fn unitVector(a: Point, b: Point) ?Point {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = std.math.hypot(dx, dy);
    if (len < 1e-6) return null;
    return .{ .x = dx / len, .y = dy / len };
}

fn quad(arena: Allocator, out: *std.ArrayList(Contour), q: [4]Point) Allocator.Error!void {
    // Each piece winds the same way so overlapping pieces never cancel under nonzero.
    const area = (q[1].x - q[0].x) * (q[2].y - q[0].y) - (q[2].x - q[0].x) * (q[1].y - q[0].y);
    const pts = try arena.alloc(Point, 4);
    if (area >= 0) pts[0..4].* = q else pts[0..4].* = .{ q[3], q[2], q[1], q[0] };
    try out.append(arena, .{ .points = pts, .closed = true });
}

fn polygon(arena: Allocator, out: *std.ArrayList(Contour), list: []Point) Allocator.Error!void {
    var area: f32 = 0;
    for (list, 0..) |p, i| {
        const q = list[(i + 1) % list.len];
        area += p.x * q.y - q.x * p.y;
    }
    if (area < 0) std.mem.reverse(Point, list);
    try out.append(arena, .{ .points = list, .closed = true });
}

fn join(
    arena: Allocator,
    out: *std.ArrayList(Contour),
    p: Point,
    d0: Point,
    d1: Point,
    r: f32,
    style: StrokeStyle,
) Allocator.Error!void {
    const cross = d0.x * d1.y - d0.y * d1.x;
    if (@abs(cross) < 1e-6 and d0.x * d1.x + d0.y * d1.y > 0) return;
    // The outer side is where the turn opens.
    const s: f32 = if (cross > 0) -1 else 1;
    const a: Point = .{ .x = p.x - d0.y * r * s, .y = p.y + d0.x * r * s };
    const b: Point = .{ .x = p.x - d1.y * r * s, .y = p.y + d1.x * r * s };
    switch (style.join) {
        .bevel => {
            const tri = try arena.alloc(Point, 3);
            tri[0..3].* = .{ p, a, b };
            try polygon(arena, out, tri);
        },
        .round => try disc(arena, out, p, r),
        .miter => {
            const cos_theta = -(d0.x * d1.x + d0.y * d1.y);
            const ratio = 1 / @sqrt(@max(1e-6, (1 - cos_theta) / 2));
            if (ratio > style.miter_limit) {
                const tri = try arena.alloc(Point, 3);
                tri[0..3].* = .{ p, a, b };
                return polygon(arena, out, tri);
            }
            const bx = a.x + b.x - 2 * p.x;
            const by = a.y + b.y - 2 * p.y;
            const blen = std.math.hypot(bx, by);
            if (blen < 1e-6) return;
            const tip: Point = .{
                .x = p.x + bx / blen * r * ratio,
                .y = p.y + by / blen * r * ratio,
            };
            const four = try arena.alloc(Point, 4);
            four[0..4].* = .{ p, a, tip, b };
            try polygon(arena, out, four);
        },
    }
}

fn cap(
    arena: Allocator,
    out: *std.ArrayList(Contour),
    p: Point,
    d: Point,
    r: f32,
    kind: Cap,
    both: bool,
) Allocator.Error!void {
    switch (kind) {
        .butt => {},
        .round => try disc(arena, out, p, r),
        .square => {
            const back: f32 = if (both) r else 0;
            const nx = -d.y * r;
            const ny = d.x * r;
            const b0: Point = .{ .x = p.x - d.x * back, .y = p.y - d.y * back };
            const f: Point = .{ .x = p.x + d.x * r, .y = p.y + d.y * r };
            try quad(arena, out, .{
                .{ .x = b0.x + nx, .y = b0.y + ny }, .{ .x = f.x + nx, .y = f.y + ny },
                .{ .x = f.x - nx, .y = f.y - ny },   .{ .x = b0.x - nx, .y = b0.y - ny },
            });
        },
    }
}

fn disc(arena: Allocator, out: *std.ArrayList(Contour), p: Point, r: f32) Allocator.Error!void {
    const n: usize = @intFromFloat(std.math.clamp(@ceil(r * 4), 8, 64));
    const pts = try arena.alloc(Point, n);
    for (pts, 0..) |*q, i| {
        const t = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        q.* = .{ .x = p.x + r * @cos(t), .y = p.y + r * @sin(t) };
    }
    try out.append(arena, .{ .points = pts, .closed = true });
}
