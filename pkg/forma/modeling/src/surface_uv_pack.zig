const std = @import("std");
const UV = @import("surface_uv.zig").UV;
const Allocator = std.mem.Allocator;

pub const Chart = struct {
    size: UV,
    origin: UV = undefined,
    rotated: bool = false,

    pub fn map(self: Chart, uv: UV, scale: f64) UV {
        const p = if (self.rotated) UV{ uv[1], self.size[0] - uv[0] } else uv;
        return self.origin + p * @as(UV, @splat(scale));
    }
};

const Rect = struct {
    min: UV,
    max: UV,

    fn contains(a: Rect, b: Rect) bool {
        return @reduce(.And, a.min <= b.min) and @reduce(.And, a.max >= b.max);
    }
};

fn less(charts: []const Chart, a: usize, b: usize) bool {
    const wa = charts[a].size;
    const wb = charts[b].size;
    const la = @reduce(.Max, wa);
    const lb = @reduce(.Max, wb);
    if (la != lb) return la > lb;
    const sa = @reduce(.Min, wa);
    const sb = @reduce(.Min, wb);
    return if (sa != sb) sa > sb else a < b;
}

const Packer = struct {
    free: std.ArrayList(Rect) = .empty,
    next: std.ArrayList(Rect) = .empty,

    fn place(self: *Packer, gpa: Allocator, charts: []const Chart, order: []const usize, scale: f64, padding: f64, placed: []Chart) Allocator.Error!bool {
        self.free.clearRetainingCapacity();
        try self.free.append(gpa, .{ .min = @splat(0), .max = @splat(1) });
        for (order, 1..) |id, count| {
            const span = charts[id].size * @as(UV, @splat(scale)) + @as(UV, @splat(padding));
            var best: Rect = undefined;
            var short = std.math.inf(f64);
            var long = std.math.inf(f64);
            var rotated = false;
            for (self.free.items) |r| {
                for ([_]UV{ span, .{ span[1], span[0] } }, 0..) |size, rotation| {
                    const end = r.min + size;
                    const gap = r.max - end;
                    if (@reduce(.Min, gap) < 0) continue;
                    const s = @reduce(.Min, gap);
                    const l = @reduce(.Max, gap);
                    if (s < short or (s == short and l < long)) {
                        short = s;
                        long = l;
                        best = .{ .min = r.min, .max = end };
                        rotated = rotation != 0;
                    }
                }
            }
            if (!std.math.isFinite(short)) return false;
            placed[id] = .{ .size = charts[id].size, .origin = best.min + @as(UV, @splat(padding * 0.5)), .rotated = rotated };
            if (count == order.len) break;

            // MaxRects: cut every intersected free rectangle, then discard contained fragments.
            self.next.clearRetainingCapacity();
            for (self.free.items) |r| {
                if (@reduce(.Or, best.min >= r.max) or @reduce(.Or, best.max <= r.min)) {
                    try self.next.append(gpa, r);
                    continue;
                }
                inline for (0..2) |axis| {
                    if (best.max[axis] < r.max[axis]) {
                        var fragment = r;
                        fragment.min[axis] = best.max[axis];
                        try self.next.append(gpa, fragment);
                    }
                    if (best.min[axis] > r.min[axis]) {
                        var fragment = r;
                        fragment.max[axis] = best.min[axis];
                        try self.next.append(gpa, fragment);
                    }
                }
            }
            var i: usize = 0;
            while (i < self.next.items.len) {
                const r = self.next.items[i];
                for (self.next.items, 0..) |other, j| {
                    if (i != j and other.contains(r)) {
                        _ = self.next.swapRemove(i);
                        break;
                    }
                } else i += 1;
            }
            std.mem.swap(std.ArrayList(Rect), &self.free, &self.next);
        }
        return true;
    }
};

// ponytail: use one ordering and heuristic; try alternate orders if they improve atlas occupancy.
/// MaxRects best short side fit in a unit bin, searching for a shared island scale.
pub fn pack(gpa: Allocator, charts: []Chart, margin: f64) (Allocator.Error || error{InvalidSurface})!f64 {
    const order = try gpa.alloc(usize, charts.len);
    defer gpa.free(order);
    for (order, 0..) |*idx, i| idx.* = i;
    std.sort.pdq(usize, order, @as([]const Chart, charts), less);
    // Even very crowded atlases need room left over after padding. Keep a tiny
    // gap for zero margin so rounding the UVs to f32 cannot join separate islands.
    const cell = 1 / @ceil(@sqrt(@as(f64, @floatFromInt(charts.len))));
    const padding = std.math.clamp(margin, 2e-7, @min(0.05, cell * 0.5));
    const longest = @reduce(.Max, charts[order[0]].size);
    const trial = try gpa.alloc(Chart, charts.len);
    defer gpa.free(trial);
    var packer: Packer = .{};
    defer packer.free.deinit(gpa);
    defer packer.next.deinit(gpa);

    // Normalize the sizes during the search so the range is independent of mesh units.
    var hi: f64 = 1 - padding;
    var lo: f64 = 0;
    var attempt: usize = 0;
    // Allow extra bisections if a crowded atlas has not fit within the usual budget.
    while (attempt < 17 or (lo == 0 and attempt < 32)) : (attempt += 1) {
        const scale = if (attempt == 0) hi else lo + (hi - lo) * 0.5;
        if (try packer.place(gpa, charts, order, scale / longest, padding, trial)) {
            for (charts, trial) |*dst, src| {
                dst.origin = src.origin;
                dst.rotated = src.rotated;
            }
            lo = scale;
            if (attempt == 0) break;
        } else hi = scale;
    }
    if (lo == 0) return error.InvalidSurface;
    return lo / longest;
}
