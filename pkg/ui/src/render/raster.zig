//! The renderer on the CPU: the instances the GPU draws, drawn to the same pixels in memory.
//! Tests and snapshots render with it, and windows fall back to it without Direct3D. Each
//! kind's coverage at a pixel center is a pure function below; the HLSL shader mirrors them
//! line for line, and a test compares the two renderers.
//!
//! Blending is premultiplied src-over on sRGB-encoded values, as Direct3D blends a
//! B8G8R8A8_UNORM target: dst = src·cov + dst·(1 − src.a·cov).
const std = @import("std");
const inst = @import("instance.zig");
const text_mod = @import("../text/system.zig");
const Pixmap = @import("png.zig").Pixmap;
const Instance = inst.Instance;

pub const Target = struct {
    pixmap: *Pixmap,
    atlas: *const text_mod.Atlas,
    images: []const @import("image.zig").Image = &.{},
    /// The caller guarantees an opaque destination (e.g. cleared to alpha = 1).
    opaque_target: bool = false,
};

pub fn draw(t: Target, instances: []const Instance) void {
    for (instances) |*i| drawOne(t, i);
}

fn drawOne(t: Target, i: *const Instance) void {
    const image = if (i.kind == .image) blk: {
        const pos = i.extra[0];
        if (!(pos >= 0 and pos < @as(f32, @floatFromInt(t.images.len)))) return;
        const img = t.images[@intFromFloat(pos)];
        if (!img.valid()) return;
        break :blk img;
    } else null;
    const pm = t.pixmap;
    // Pixels whose centers can be touched: the instance's rect within its clip and the target.
    const x0 = @max(0, @floor(@max(i.rect[0], i.clip[0])));
    const y0 = @max(0, @floor(@max(i.rect[1], i.clip[1])));
    const x1 = @min(@as(f32, @floatFromInt(pm.w)), @ceil(@min(i.rect[0] + i.rect[2], i.clip[2])));
    const y1 = @min(@as(f32, @floatFromInt(pm.h)), @ceil(@min(i.rect[1] + i.rect[3], i.clip[3])));
    if (x1 <= x0 or y1 <= y0) return;
    const ix0: u32 = @intFromFloat(x0);
    const iy0: u32 = @intFromFloat(y0);
    const ix1: u32 = @intFromFloat(x1);
    const iy1: u32 = @intFromFloat(y1);
    var y = iy0;
    while (y < iy1) : (y += 1) {
        const row = pm.data[@as(usize, y) * pm.w ..][0..pm.w];
        var x = ix0;
        while (x < ix1) : (x += 1) {
            const fx: f32 = @floatFromInt(x);
            const fy: f32 = @floatFromInt(y);
            const p: [2]f32 = .{ fx + 0.5, fy + 0.5 };
            const clip_cov = clipCoverage(i, p);
            if (clip_cov <= 0) continue;
            if (i.kind == .glyph_subpixel and t.opaque_target) {
                row[x] = blendSubpixel(row[x], i.color, subpixelCoverage(t.atlas, i, x, y), clip_cov);
                continue;
            }
            const src = if (image) |img| sampleImage(img, i, p) else shade(t.atlas, i, p, x, y);
            if (src[3] <= 0) continue;
            row[x] = blend(row[x], src, clip_cov);
        }
    }
}

/// The premultiplied color an instance puts on the pixel centered at `p`, coverage applied.
pub fn shade(atlas: *const text_mod.Atlas, i: *const Instance, p: [2]f32, x: u32, y: u32) [4]f32 {
    return switch (i.kind) {
        .quad => quad(i, p),
        .glyph => scale4(i.color, glyphCoverage(atlas, i, x, y)),
        .glyph_subpixel => blk: {
            const rgb = subpixelCoverage(atlas, i, x, y);
            break :blk scale4(i.color, (rgb[0] + rgb[1] + rgb[2]) / 3);
        },
        .shadow => scale4(i.color, shadowCoverage(i, p)),
        .segment => scale4(i.color, segmentCoverage(i, p)),
        .triangle => scale4(i.color, triangleCoverage(i, p)),
        .image => .{ 0, 0, 0, 0 }, // Needs the frame's image pixels; handled by drawOne.
    };
}

fn sampleImage(img: @import("image.zig").Image, i: *const Instance, p: [2]f32) [4]f32 {
    const u = (p[0] - i.rect[0]) / i.rect[2];
    const v = (p[1] - i.rect[1]) / i.rect[3];
    if (!(u >= 0 and u < 1 and v >= 0 and v < 1)) return @splat(0);
    const x = @min(img.w - 1, @as(u32, @intFromFloat(u * @as(f32, @floatFromInt(img.w)))));
    const y = @min(img.h - 1, @as(u32, @intFromFloat(v * @as(f32, @floatFromInt(img.h)))));
    const pixel = img.pixels[@as(usize, y) * img.w + x];
    const rgba: @Vector(4, f32) = @floatFromInt(@as(@Vector(4, u32), @splat(pixel)) >>
        @as(@Vector(4, u5), .{ 16, 8, 0, 24 }) & @as(@Vector(4, u32), @splat(255)));
    return rgba * @as(@Vector(4, f32), @splat(1.0 / 255.0));
}

fn scale4(c: [4]f32, k: f32) [4]f32 {
    return .{ c[0] * k, c[1] * k, c[2] * k, c[3] * k };
}

fn sat(v: f32) f32 {
    return std.math.clamp(v, 0, 1);
}

/// Signed distance from `p` to a rectangle (x, y, w, h) with corner radii (tl, tr, br, bl);
/// negative inside. After Inigo Quilez's rounded box, y pointing down.
pub fn roundRectDistance(r: [4]f32, radii: [4]f32, p: [2]f32) f32 {
    const hw = r[2] / 2;
    const hh = r[3] / 2;
    const px = p[0] - (r[0] + hw);
    const py = p[1] - (r[1] + hh);
    const right = px > 0;
    const below = py > 0;
    const corner = if (right)
        (if (below) radii[2] else radii[1])
    else
        (if (below) radii[3] else radii[0]);
    const rad = @min(corner, @min(hw, hh));
    const qx = @abs(px) - hw + rad;
    const qy = @abs(py) - hh + rad;
    const outside = std.math.hypot(@max(qx, 0), @max(qy, 0));
    return @min(@max(qx, qy), 0) + outside - rad;
}

fn clipCoverage(i: *const Instance, p: [2]f32) f32 {
    const c = i.clip;
    const r: [4]f32 = .{ c[0], c[1], c[2] - c[0], c[3] - c[1] };
    return sat(0.5 - roundRectDistance(r, @splat(i.clip_radius), p));
}

/// Fill inside the border, border between the outer edge and the inset one.
fn quad(i: *const Instance, p: [2]f32) [4]f32 {
    const outer = sat(0.5 - roundRectDistance(i.rect, i.radii, p));
    if (outer <= 0) return .{ 0, 0, 0, 0 };
    const bw = i.border_width;
    if (bw <= 0) return scale4(i.color, outer);
    const r = i.rect;
    const inset: [4]f32 = .{ r[0] + bw, r[1] + bw, @max(0, r[2] - 2 * bw), @max(0, r[3] - 2 * bw) };
    var radii: [4]f32 = undefined;
    for (&radii, i.radii) |*d, s| d.* = @max(0, s - bw);
    const inner = if (inset[2] > 0 and inset[3] > 0)
        sat(0.5 - roundRectDistance(inset, radii, p))
    else
        0;
    const fill = scale4(i.color, inner);
    const border = scale4(i.border_color, outer - inner);
    return .{ fill[0] + border[0], fill[1] + border[1], fill[2] + border[2], fill[3] + border[3] };
}

fn glyphTexel(i: *const Instance, x: u32, y: u32, channels: usize) ?[2]usize {
    const dx = @as(f32, @floatFromInt(x)) - i.rect[0];
    const dy = @as(f32, @floatFromInt(y)) - i.rect[1];
    if (dx < 0 or dy < 0 or dx >= i.uv[2] or dy >= i.uv[3]) return null;
    return .{
        @intFromFloat(i.uv[0] + dx * @as(f32, @floatFromInt(channels))),
        @intFromFloat(i.uv[1] + dy),
    };
}

fn coverageByte(atlas: *const text_mod.Atlas, x: usize, y: usize) f32 {
    return @as(f32, @floatFromInt(atlas.at(x, y))) / 255;
}

fn glyphCoverage(atlas: *const text_mod.Atlas, i: *const Instance, x: u32, y: u32) f32 {
    const texel = glyphTexel(i, x, y, 1) orelse return 0;
    const tx = texel[0];
    const ty = texel[1];
    return coverageByte(atlas, tx, ty);
}

fn subpixelCoverage(atlas: *const text_mod.Atlas, i: *const Instance, x: u32, y: u32) [3]f32 {
    const texel = glyphTexel(i, x, y, 3) orelse return @splat(0);
    const tx = texel[0];
    const ty = texel[1];
    return .{ coverageByte(atlas, tx, ty), coverageByte(atlas, tx + 1, ty), coverageByte(atlas, tx + 2, ty) };
}

/// A line's capsule, `extra[0]` wide; dashes cut along its length.
fn segmentCoverage(i: *const Instance, p: [2]f32) f32 {
    const ax = i.uv[0];
    const ay = i.uv[1];
    const dx = i.uv[2] - ax;
    const dy = i.uv[3] - ay;
    const len2 = dx * dx + dy * dy;
    const t = if (len2 > 0) sat(((p[0] - ax) * dx + (p[1] - ay) * dy) / len2) else 0;
    const cx = ax + dx * t - p[0];
    const cy = ay + dy * t - p[1];
    const dist = @sqrt(cx * cx + cy * cy) - i.extra[0] / 2;
    const cov = sat(0.5 - dist);
    const dash = i.extra[1];
    if (dash <= 0 or cov <= 0) return cov;
    const period = dash + i.extra[2];
    const along = t * @sqrt(len2) + i.extra[3];
    const local = along - @floor(along / period) * period;
    // Anti-aliased dash ends: distance into the dash from its nearer end.
    return cov * sat(@min(local, dash - local) + 0.5);
}

/// Inside all three edges; edges in the smoothing mask fade over a pixel, others are hard.
fn triangleCoverage(i: *const Instance, p: [2]f32) f32 {
    const v: [3][2]f32 = .{
        .{ i.uv[0], i.uv[1] },
        .{ i.uv[2], i.uv[3] },
        .{ i.extra[0], i.extra[1] },
    };
    const mask: u32 = @intFromFloat(i.extra[2]);
    // Orientation, so "inside" is the same side of every edge.
    const area = (v[1][0] - v[0][0]) * (v[2][1] - v[0][1]) -
        (v[1][1] - v[0][1]) * (v[2][0] - v[0][0]);
    if (area == 0) return 0;
    const sign: f32 = if (area > 0) 1 else -1;
    var cov: f32 = 1;
    for (0..3) |e| {
        const a = v[e];
        const b = v[(e + 1) % 3];
        const ex = b[0] - a[0];
        const ey = b[1] - a[1];
        const len = @sqrt(ex * ex + ey * ey);
        if (len == 0) return 0;
        // Signed distance, positive inside.
        const d = sign * (ex * (p[1] - a[1]) - ey * (p[0] - a[0])) / len;
        const smooth = mask & (@as(u32, 1) << @intCast(e)) != 0;
        cov = @min(cov, if (smooth) sat(d + 0.5) else @as(f32, if (d >= 0) 1 else 0));
    }
    return cov;
}

/// A Gaussian-blurred rounded box, after Evan Wallace's closed form: erf across x, four
/// samples down y. The box is `uv` (x, y, w, h), sigma `extra[0]`, corner `radii[0]`.
fn shadowCoverage(i: *const Instance, p: [2]f32) f32 {
    const sigma = @max(0.25, i.extra[0]);
    const hw = i.uv[2] / 2;
    const hh = i.uv[3] / 2;
    const corner = @min(i.radii[0], @min(hw, hh));
    const px = p[0] - (i.uv[0] + hw);
    const py = p[1] - (i.uv[1] + hh);
    const low = py - hh;
    const high = py + hh;
    const start = std.math.clamp(-3 * sigma, low, high);
    const end = std.math.clamp(3 * sigma, low, high);
    const step = (end - start) / 4;
    var y = start + step / 2;
    var value: f32 = 0;
    for (0..4) |_| {
        value += shadowX(px, py - y, sigma, corner, hw, hh) * gaussian(y, sigma) * step;
        y += step;
    }
    return sat(value);
}

fn shadowX(x: f32, y: f32, sigma: f32, corner: f32, hw: f32, hh: f32) f32 {
    const delta = @min(hh - corner - @abs(y), 0);
    const curved = hw - corner + @sqrt(@max(0, corner * corner - delta * delta));
    const k = @sqrt(0.5) / sigma;
    return 0.5 * (erf((x + curved) * k) - erf((x - curved) * k));
}

fn gaussian(x: f32, sigma: f32) f32 {
    return @exp(-(x * x) / (2 * sigma * sigma)) / (@sqrt(2 * std.math.pi) * sigma);
}

/// Abramowitz–Stegun style approximation, error < 5e-4.
fn erf(x: f32) f32 {
    const s: f32 = if (x < 0) -1 else 1;
    const a = @abs(x);
    var t = 1 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    t *= t;
    return s - s / (t * t);
}

fn blendSubpixel(dst: u32, src: [4]f32, rgb: [3]f32, k: f32) u32 {
    var pixel: u32 = 0xff000000;
    inline for ([_]u5{ 16, 8, 0 }, 0..) |shift, channel| {
        const d: f32 = @floatFromInt((dst >> shift) & 255);
        const mask = rgb[channel] * k;
        pixel |= quantize(src[channel], d, mask, 1 - src[3] * mask) << shift;
    }
    return pixel;
}

fn quantize(src: f32, dst: f32, coverage: f32, keep: f32) u32 {
    return @intFromFloat(@round(std.math.clamp(src * coverage * 255 + dst * keep, 0, 255)));
}

/// `src` (premultiplied, coverage applied) over the pixel `dst`, scaled by `k`.
pub fn blend(dst: u32, src: [4]f32, k: f32) u32 {
    const sa = src[3] * k;
    const keep = 1 - sa;
    const d: [4]f32 = .{
        @floatFromInt((dst >> 16) & 0xff),
        @floatFromInt((dst >> 8) & 0xff),
        @floatFromInt(dst & 0xff),
        @floatFromInt(dst >> 24),
    };
    return quantize(sa, d[3], 1, keep) << 24 | quantize(src[0], d[0], k, keep) << 16 |
        quantize(src[1], d[1], k, keep) << 8 | quantize(src[2], d[2], k, keep);
}
