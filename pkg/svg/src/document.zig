//! Walks an SVG document and composites its shapes into premultiplied pixels.
const std = @import("std");
const xml = @import("xml.zig");
const values = @import("values.zig");
const gradient = @import("gradient.zig");
const path = @import("path.zig");
const raster = @import("raster.zig");
const Allocator = std.mem.Allocator;
const Color = values.Color;
const Paint = values.Paint;
const Matrix = values.Matrix;

pub const Error = Allocator.Error || values.Error || error{TooLarge};

/// Premultiplied BGRA8 in row-major 0xAARRGGBB words, as `zigui_ui.Image` borrows them.
pub const Image = struct {
    w: u32,
    h: u32,
    pixels: []u32,
    /// Masks or clip paths were drawn unclipped.
    approximate: bool = false,

    pub fn deinit(self: Image, gpa: Allocator) void {
        gpa.free(self.pixels);
    }
};

pub const max_side = 1024;
pub const max_source_bytes = 256 << 10;
const max_depth = 32;

const Style = struct {
    fill: Paint = .{ .color = Color.black },
    stroke: Paint = .none,
    stroke_width: f32 = 1,
    cap: raster.Cap = .butt,
    join: raster.Join = .miter,
    miter_limit: f32 = 4,
    rule: raster.FillRule = .nonzero,
    opacity: f32 = 1,
    fill_opacity: f32 = 1,
    stroke_opacity: f32 = 1,
    color: ?Color = null,
    matrix: Matrix = .identity,
};

/// Renders `source` to a w×h image; `current` resolves `currentColor` when the document does
/// not set `color`. Elements outside the supported subset return `error.UnsupportedSvg`.
pub fn render(gpa: Allocator, source: []const u8, w: u32, h: u32, current: Color) Error!Image {
    if (source.len > max_source_bytes) return error.TooLarge;
    if (w == 0 or h == 0 or w > max_side or h > max_side) return error.TooLarge;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const accum = try arena.alloc([4]f32, @as(usize, w) * h);
    @memset(accum, .{ 0, 0, 0, 0 });
    const cover = try arena.alloc(f32, @as(usize, w) * h);

    var r: Renderer = .{
        .gpa = gpa,
        .arena = arena,
        .w = w,
        .h = h,
        .accum = accum,
        .cover = cover,
        .current = current,
        .gradients = try gradient.collect(arena, source),
    };
    var t: xml.Tokenizer = .{ .src = source };
    var stack: [max_depth]Frame = undefined;
    var depth: usize = 0;
    var saw_root = false;
    while (try t.next(arena)) |token| switch (token) {
        .close => |name| {
            if (depth == 0 or !std.mem.eql(u8, stack[depth - 1].name, name)) return error.InvalidSvg;
            depth -= 1;
        },
        .open => |tag| {
            const parent: Style = if (depth == 0) .{} else stack[depth - 1].style;
            const skipping = depth > 0 and stack[depth - 1].skip;
            var frame: Frame = .{ .name = tag.name, .style = parent, .skip = skipping };
            if (!skipping) {
                if (!saw_root) {
                    if (!std.mem.eql(u8, tag.name, "svg")) return error.InvalidSvg;
                    saw_root = true;
                    frame.style.matrix = try viewport(tag.attributes, w, h);
                } else frame.skip = try r.element(tag.name, tag.attributes, &frame.style);
                if (!frame.skip) try apply(tag.attributes, &frame.style, &r.approximate);
                if (!frame.skip) try r.draw(tag.name, tag.attributes, frame.style);
            }
            if (!tag.empty) {
                if (depth == max_depth) return error.UnsupportedSvg;
                stack[depth] = frame;
                depth += 1;
            }
        },
    };
    if (!saw_root or depth != 0) return error.InvalidSvg;
    const pixels = try gpa.alloc(u32, @as(usize, w) * h);
    for (accum, pixels) |px, *out| out.* = pack(px);
    return .{ .w = w, .h = h, .pixels = pixels, .approximate = r.approximate };
}

/// Renders at 16×16 and discards the pixels: confirms a file is a usable icon.
pub fn check(gpa: Allocator, source: []const u8) Error!void {
    const image = try render(gpa, source, 16, 16, Color.black);
    image.deinit(gpa);
}

const Frame = struct { name: []const u8, style: Style, skip: bool };

const Renderer = struct {
    gpa: Allocator,
    arena: Allocator,
    w: u32,
    h: u32,
    accum: [][4]f32,
    cover: []f32,
    current: Color,
    approximate: bool = false,
    gradients: gradient.Table,

    /// Returns true when the element and its children produce no direct output.
    fn element(r: *Renderer, name: []const u8, attrs: []const xml.Attribute, style: *Style) Error!bool {
        _ = style;
        _ = attrs;
        const drawn = [_][]const u8{ "g", "path", "rect", "circle", "ellipse", "line", "polyline", "polygon", "svg" };
        for (drawn) |n| if (std.mem.eql(u8, name, n)) return false;
        // Definitions are read in the first pass or ignored; editor metadata draws nothing.
        const definitions = [_][]const u8{ "defs", "mask", "clipPath", "title", "desc", "metadata", "linearGradient", "radialGradient", "stop", "style", "pattern", "filter" };
        for (definitions) |n| if (std.mem.eql(u8, name, n)) {
            if (std.mem.eql(u8, name, "mask") or std.mem.eql(u8, name, "clipPath") or
                std.mem.eql(u8, name, "style")) r.approximate = true;
            return true;
        };
        if (std.mem.indexOfScalar(u8, name, ':') != null) return true; // sodipodi:, inkscape:
        // Scripts, images, text, foreign objects and filters are not drawn.
        return error.UnsupportedSvg;
    }

    fn draw(r: *Renderer, name: []const u8, attrs: []const xml.Attribute, style: Style) Error!void {
        var b: path.Builder = .{ .arena = r.arena, .matrix = style.matrix };
        if (std.mem.eql(u8, name, "path")) {
            try path.data(&b, attr(attrs, "d") orelse return);
        } else if (std.mem.eql(u8, name, "rect")) {
            const rx = try optional(attrs, "rx");
            const ry = try optional(attrs, "ry");
            try path.rect(&b, try number(attrs, "x"), try number(attrs, "y"), try number(attrs, "width"), try number(attrs, "height"), rx orelse ry orelse 0, ry orelse rx orelse 0);
        } else if (std.mem.eql(u8, name, "circle")) {
            const radius = try number(attrs, "r");
            try path.ellipse(&b, try number(attrs, "cx"), try number(attrs, "cy"), radius, radius);
        } else if (std.mem.eql(u8, name, "ellipse")) {
            try path.ellipse(&b, try number(attrs, "cx"), try number(attrs, "cy"), try number(attrs, "rx"), try number(attrs, "ry"));
        } else if (std.mem.eql(u8, name, "line")) {
            try b.moveTo(try number(attrs, "x1"), try number(attrs, "y1"));
            try b.lineTo(try number(attrs, "x2"), try number(attrs, "y2"));
        } else if (std.mem.eql(u8, name, "polyline") or std.mem.eql(u8, name, "polygon")) {
            try path.points(&b, attr(attrs, "points") orelse return, name[4] == 'g');
        } else return;
        const contours = try b.finish();
        if (contours.len == 0) return;
        // Bounding box in user space, for `objectBoundingBox` gradients.
        const bbox = userBox(style.matrix, contours);
        if (try r.resolve(style.fill, style, bbox)) |p| {
            try raster.fill(r.gpa, contours, style.rule, r.w, r.h, r.cover);
            r.composite(p, style.opacity * style.fill_opacity);
        }
        if (try r.resolve(style.stroke, style, bbox)) |p| {
            const width = style.stroke_width * style.matrix.scale();
            const outline = try raster.stroke(r.arena, contours, .{
                .width = width,
                .cap = style.cap,
                .join = style.join,
                .miter_limit = style.miter_limit,
            });
            try raster.fill(r.gpa, outline, .nonzero, r.w, r.h, r.cover);
            r.composite(p, style.opacity * style.stroke_opacity);
        }
    }

    /// A solid color, or a gradient with the matrix that maps device pixels into its space.
    const Source = union(enum) {
        solid: Color,
        gradient: struct { g: gradient.Gradient, to_gradient: Matrix },
    };

    fn resolve(r: *const Renderer, p: Paint, style: Style, bbox: [4]f32) Error!?Source {
        return switch (p) {
            .none => null,
            .color => |c| .{ .solid = c },
            .current => .{ .solid = style.color orelse r.current },
            .url => |id| {
                const g = r.gradients.get(id) orelse return error.UnsupportedSvg; // pattern, filter
                if (g.stops.len == 0) return null;
                if (g.stops.len == 1) return .{ .solid = g.stops[0].color };
                // Gradient space → (bounding box) → user space → device.
                var to_device = g.transform;
                if (g.bounding_box) {
                    if (bbox[2] <= 0 or bbox[3] <= 0) return .{ .solid = g.stops[g.stops.len - 1].color };
                    to_device = to_device.then(.{ .a = bbox[2], .d = bbox[3], .e = bbox[0], .f = bbox[1] });
                }
                to_device = to_device.then(style.matrix);
                return .{ .gradient = .{ .g = g, .to_gradient = gradient.invert(to_device) } };
            },
        };
    }

    fn composite(r: *Renderer, source: Source, opacity: f32) void {
        for (r.accum, r.cover, 0..) |*dst, cov, i| {
            if (cov <= 0) continue;
            const color = switch (source) {
                .solid => |c| c,
                .gradient => |s| s.g.sample(
                    s.to_gradient,
                    @as(f32, @floatFromInt(i % r.w)) + 0.5,
                    @as(f32, @floatFromInt(i / r.w)) + 0.5,
                ),
            };
            const sa = color.a * opacity * @min(1, cov);
            if (sa <= 0) continue;
            const keep = 1 - sa;
            dst.* = .{
                color.r * sa + dst[0] * keep,
                color.g * sa + dst[1] * keep,
                color.b * sa + dst[2] * keep,
                sa + dst[3] * keep,
            };
        }
    }
};

/// The contours' bounds mapped back to user space: x, y, width, height.
fn userBox(m: Matrix, contours: []const path.Contour) [4]f32 {
    const inv = gradient.invert(m);
    var lo: [2]f32 = .{ std.math.inf(f32), std.math.inf(f32) };
    var hi: [2]f32 = .{ -std.math.inf(f32), -std.math.inf(f32) };
    for (contours) |c| for (c.points) |p| {
        const u = inv.apply(p.x, p.y);
        lo = .{ @min(lo[0], u[0]), @min(lo[1], u[1]) };
        hi = .{ @max(hi[0], u[0]), @max(hi[1], u[1]) };
    };
    return .{ lo[0], lo[1], hi[0] - lo[0], hi[1] - lo[1] };
}

/// Like render, but derive the raster size from the document and cap the longer side.
pub fn renderFitted(gpa: Allocator, source: []const u8, current: Color) Error!Image {
    if (source.len > max_source_bytes) return error.TooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var tokens: xml.Tokenizer = .{ .src = source };
    const root = try tokens.next(scratch.allocator()) orelse return error.InvalidSvg;
    if (root != .open or !std.mem.eql(u8, root.open.name, "svg")) return error.InvalidSvg;
    const box = try viewBox(root.open.attributes);
    const scale = @min(1, @as(f32, max_side) / @max(box[2], box[3]));
    const w: u32 = @intFromFloat(@max(1, @round(box[2] * scale)));
    const h: u32 = @intFromFloat(@max(1, @round(box[3] * scale)));
    return render(gpa, source, w, h, current);
}

fn viewBox(attrs: []const xml.Attribute) Error![4]f32 {
    var vx: f32 = 0;
    var vy: f32 = 0;
    var vw: f32 = (try optional(attrs, "width")) orelse 16;
    var vh: f32 = (try optional(attrs, "height")) orelse 16;
    if (attr(attrs, "viewBox")) |box| {
        var s: values.Scanner = .{ .src = box };
        vx = try s.number();
        vy = try s.number();
        vw = try s.number();
        vh = try s.number();
    }
    if (vw <= 0 or vh <= 0) return error.InvalidSvg;
    return .{ vx, vy, vw, vh };
}

/// Maps the root's viewBox (or width/height) onto the output, centered, aspect preserved.
fn viewport(attrs: []const xml.Attribute, w: u32, h: u32) Error!Matrix {
    const vx, const vy, const vw, const vh = try viewBox(attrs);
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    const k = @min(fw / vw, fh / vh);
    return .{ .a = k, .d = k, .e = (fw - vw * k) / 2 - vx * k, .f = (fh - vh * k) / 2 - vy * k };
}

/// Presentation attributes and `style` declarations; `style` wins, as in CSS.
fn apply(attrs: []const xml.Attribute, style: *Style, approximate: *bool) Error!void {
    for (attrs) |a| try property(a.name, a.value, style, approximate);
    if (attr(attrs, "style")) |css| {
        var decls = std.mem.splitScalar(u8, css, ';');
        while (decls.next()) |decl| {
            const colon = std.mem.indexOfScalar(u8, decl, ':') orelse continue;
            const key = std.mem.trim(u8, decl[0..colon], " \t\r\n");
            const value = std.mem.trim(u8, decl[colon + 1 ..], " \t\r\n");
            try property(key, value, style, approximate);
        }
    }
}

fn property(name: []const u8, value: []const u8, style: *Style, approximate: *bool) Error!void {
    const eql = std.mem.eql;
    if (eql(u8, name, "fill")) {
        style.fill = try values.paint(value);
    } else if (eql(u8, name, "stroke")) {
        style.stroke = try values.paint(value);
    } else if (eql(u8, name, "stroke-width")) {
        style.stroke_width = @max(0, try values.length(value));
    } else if (eql(u8, name, "stroke-linecap")) {
        style.cap = std.meta.stringToEnum(raster.Cap, value) orelse return error.InvalidSvg;
    } else if (eql(u8, name, "stroke-linejoin")) {
        style.join = if (eql(u8, value, "miter-clip") or eql(u8, value, "arcs"))
            .miter
        else
            std.meta.stringToEnum(raster.Join, value) orelse return error.InvalidSvg;
    } else if (eql(u8, name, "stroke-miterlimit")) {
        style.miter_limit = @max(1, try values.length(value));
    } else if (eql(u8, name, "fill-rule")) {
        style.rule = std.meta.stringToEnum(raster.FillRule, value) orelse return error.InvalidSvg;
    } else if (eql(u8, name, "opacity")) {
        // Group opacity is approximated by multiplying into each descendant's paint.
        style.opacity *= try values.unit(value);
    } else if (eql(u8, name, "fill-opacity")) {
        style.fill_opacity = try values.unit(value);
    } else if (eql(u8, name, "stroke-opacity")) {
        style.stroke_opacity = try values.unit(value);
    } else if (eql(u8, name, "color")) {
        style.color = try values.color(value);
    } else if (eql(u8, name, "transform")) {
        style.matrix = (try values.transform(value)).then(style.matrix);
    } else if (eql(u8, name, "mask") or eql(u8, name, "clip-path") or eql(u8, name, "filter")) {
        if (!eql(u8, value, "none")) approximate.* = true;
    } else if (eql(u8, name, "stroke-dasharray")) {
        if (!eql(u8, value, "none")) return error.UnsupportedSvg;
    }
}

fn attr(attrs: []const xml.Attribute, name: []const u8) ?[]const u8 {
    for (attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
    return null;
}

fn optional(attrs: []const xml.Attribute, name: []const u8) Error!?f32 {
    return if (attr(attrs, name)) |v| try values.length(v) else null;
}

fn number(attrs: []const xml.Attribute, name: []const u8) Error!f32 {
    return (try optional(attrs, name)) orelse 0;
}

fn pack(px: [4]f32) u32 {
    const a = std.math.clamp(px[3], 0, 1);
    const ch = struct {
        fn byte(v: f32) u32 {
            return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        }
    }.byte;
    return ch(a) << 24 | ch(@min(px[0], a)) << 16 | ch(@min(px[1], a)) << 8 | ch(@min(px[2], a));
}
