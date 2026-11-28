//! Linear and radial gradients collected from a document's definitions, sampled per pixel.
const std = @import("std");
const xml = @import("xml.zig");
const values = @import("values.zig");
const Allocator = std.mem.Allocator;
const Color = values.Color;
const Matrix = values.Matrix;

pub const Error = Allocator.Error || values.Error;

pub const Stop = struct { offset: f32, color: Color };

pub const Gradient = struct {
    kind: enum { linear, radial },
    /// Linear: x1 y1 x2 y2. Radial: cx cy r fx fy.
    geometry: [5]f32,
    /// True for `objectBoundingBox`, the SVG default: geometry is relative to the shape.
    bounding_box: bool = true,
    transform: Matrix = .identity,
    spread: enum { pad, reflect, repeat } = .pad,
    stops: []const Stop = &.{},
    /// `href` to inherit stops from, resolved after all definitions are read.
    href: ?[]const u8 = null,

    /// Color at device point (x, y). `to_user` maps device points to the gradient's space.
    pub fn sample(g: Gradient, to_user: Matrix, x: f32, y: f32) Color {
        const p = to_user.apply(x, y);
        const t: f32 = switch (g.kind) {
            .linear => blk: {
                const dx = g.geometry[2] - g.geometry[0];
                const dy = g.geometry[3] - g.geometry[1];
                const len2 = dx * dx + dy * dy;
                if (len2 == 0) break :blk 1;
                break :blk ((p[0] - g.geometry[0]) * dx + (p[1] - g.geometry[1]) * dy) / len2;
            },
            .radial => blk: {
                // Focal point ignored: centered radial gradient.
                const r = g.geometry[2];
                if (r <= 0) break :blk 1;
                break :blk std.math.hypot(p[0] - g.geometry[0], p[1] - g.geometry[1]) / r;
            },
        };
        return colorAt(g, spread(g, t));
    }
};

fn spread(g: Gradient, t: f32) f32 {
    return switch (g.spread) {
        .pad => std.math.clamp(t, 0, 1),
        .repeat => t - @floor(t),
        .reflect => blk: {
            const m = @mod(t, 2);
            break :blk if (m > 1) 2 - m else m;
        },
    };
}

fn colorAt(g: Gradient, t: f32) Color {
    const stops = g.stops;
    if (stops.len == 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    if (t <= stops[0].offset) return stops[0].color;
    for (stops[1..], 0..) |b, i| {
        const a = stops[i];
        if (t <= b.offset) {
            const span = b.offset - a.offset;
            const k = if (span <= 0) 1 else (t - a.offset) / span;
            return .{
                .r = a.color.r + (b.color.r - a.color.r) * k,
                .g = a.color.g + (b.color.g - a.color.g) * k,
                .b = a.color.b + (b.color.b - a.color.b) * k,
                .a = a.color.a + (b.color.a - a.color.a) * k,
            };
        }
    }
    return stops[stops.len - 1].color;
}

pub const Table = std.StringHashMapUnmanaged(Gradient);

/// First pass: reads every `linearGradient` and `radialGradient` with an id.
pub fn collect(arena: Allocator, source: []const u8) Error!Table {
    var table: Table = .empty;
    var t: xml.Tokenizer = .{ .src = source };
    var current: ?struct { id: []const u8, g: Gradient, stops: std.ArrayList(Stop) } = null;
    while (t.next(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSvg => return error.InvalidSvg,
    }) |token| switch (token) {
        .open => |tag| {
            const linear = std.mem.eql(u8, tag.name, "linearGradient");
            if (linear or std.mem.eql(u8, tag.name, "radialGradient")) {
                const id = attr(tag.attributes, "id") orelse continue;
                var g: Gradient = .{
                    .kind = if (linear) .linear else .radial,
                    .geometry = if (linear) .{ 0, 0, 1, 0, 0 } else .{ 0.5, 0.5, 0.5, 0.5, 0.5 },
                };
                try geometry(&g, tag.attributes);
                const entry: @TypeOf(current.?) = .{ .id = id, .g = g, .stops = .empty };
                if (tag.empty) {
                    try table.put(arena, id, entry.g);
                } else current = entry;
            } else if (std.mem.eql(u8, tag.name, "stop")) {
                const c = &(current orelse continue);
                try c.stops.append(arena, try stop(tag.attributes, if (c.stops.items.len > 0) c.stops.items[c.stops.items.len - 1].offset else 0));
            }
        },
        .close => |name| {
            if (current) |*c| if (std.mem.eql(u8, name, "linearGradient") or std.mem.eql(u8, name, "radialGradient")) {
                c.g.stops = c.stops.items;
                try table.put(arena, c.id, c.g);
                current = null;
            };
        },
    };
    // Inherit stops through `href`, at most a few levels deep.
    var it = table.valueIterator();
    while (it.next()) |g| {
        var depth: usize = 0;
        var ref = g.href;
        while (g.stops.len == 0 and depth < 4) : (depth += 1) {
            const target = table.get(ref orelse break) orelse break;
            g.stops = target.stops;
            ref = target.href;
        }
    }
    return table;
}

fn geometry(g: *Gradient, attrs: []const xml.Attribute) Error!void {
    const names: []const []const u8 = if (g.kind == .linear)
        &.{ "x1", "y1", "x2", "y2" }
    else
        &.{ "cx", "cy", "r", "fx", "fy" };
    for (names, 0..) |name, i| {
        if (attr(attrs, name)) |v| g.geometry[i] = try coordinate(v);
    }
    if (attr(attrs, "gradientUnits")) |u| g.bounding_box = !std.mem.eql(u8, u, "userSpaceOnUse");
    if (attr(attrs, "gradientTransform")) |m| g.transform = try values.transform(m);
    if (attr(attrs, "spreadMethod")) |s| g.spread = std.meta.stringToEnum(@TypeOf(g.spread), s) orelse .pad;
    if (attr(attrs, "href") orelse attr(attrs, "xlink:href")) |h| {
        if (h.len > 1 and h[0] == '#') g.href = h[1..];
    }
}

/// A number, or a percentage expressed as a fraction.
fn coordinate(text: []const u8) Error!f32 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.endsWith(u8, t, "%")) return (try values.length(t[0 .. t.len - 1])) / 100;
    return values.length(t);
}

fn stop(attrs: []const xml.Attribute, previous: f32) Error!Stop {
    var color: Color = Color.black;
    var opacity: f32 = 1;
    if (attr(attrs, "stop-color")) |c| color = try values.color(c);
    if (attr(attrs, "stop-opacity")) |o| opacity = try values.unit(o);
    if (attr(attrs, "style")) |css| {
        var decls = std.mem.splitScalar(u8, css, ';');
        while (decls.next()) |decl| {
            const colon = std.mem.indexOfScalar(u8, decl, ':') orelse continue;
            const key = std.mem.trim(u8, decl[0..colon], " \t\r\n");
            const value = std.mem.trim(u8, decl[colon + 1 ..], " \t\r\n");
            if (std.mem.eql(u8, key, "stop-color")) color = try values.color(value);
            if (std.mem.eql(u8, key, "stop-opacity")) opacity = try values.unit(value);
        }
    }
    color.a *= opacity;
    const offset = if (attr(attrs, "offset")) |o| std.math.clamp(try coordinate(o), 0, 1) else 0;
    // Offsets never decrease (SVG 1.1 §13.2.4).
    return .{ .offset = @max(offset, previous), .color = color };
}

fn attr(attrs: []const xml.Attribute, name: []const u8) ?[]const u8 {
    for (attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
    return null;
}

/// Inverse of an affine matrix; identity when it is singular.
pub fn invert(m: Matrix) Matrix {
    const det = m.a * m.d - m.b * m.c;
    if (@abs(det) < 1e-12) return .identity;
    const inv = 1 / det;
    return .{
        .a = m.d * inv,
        .b = -m.b * inv,
        .c = -m.c * inv,
        .d = m.a * inv,
        .e = (m.c * m.f - m.d * m.e) * inv,
        .f = (m.b * m.e - m.a * m.f) * inv,
    };
}
