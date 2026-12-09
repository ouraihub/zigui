const std = @import("std");
const Mesh = @import("Mesh.zig");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Allocator = std.mem.Allocator;
const none: u32 = std.math.maxInt(u32);

const Corner = struct {
    face: u32,
    next: u32,
    prev: u32,
    incident: u32,
    normal: Vec3,
    angle: f64,
    area: f64,
    boundary: bool = false,
    across: u32 = none,
    continuation: u32 = none,
    predecessor: bool = false,
};

pub fn compute(mesh: *const Mesh, gpa: Allocator) Allocator.Error!?[]Vec3 {
    for (mesh.faces.items) |face| {
        if (face.smooth != null) break;
    } else return null;

    const ids = mesh.corners.items;
    const heads = try gpa.alloc(u32, mesh.verts.items.len);
    defer gpa.free(heads);
    @memset(heads, none);
    const links = try gpa.alloc(Corner, ids.len);
    defer gpa.free(links);
    for (mesh.faces.items, 0..) |face, fi| {
        const a = mesh.faceAreaVector(fi);
        const area = a.len();
        const n = if (area > 0 and std.math.isFinite(area)) a.div(area) else Vec3.zero;
        for (mesh.faceCorners(fi), 0..) |v, i| {
            const j: u32 = @intCast(i);
            const c = face.start + j;
            links[c] = .{
                .face = @intCast(fi),
                .next = face.start + (j + 1) % face.len,
                .prev = if (j == 0) face.start + face.len - 1 else c - 1,
                .incident = heads[v],
                .normal = n,
                .angle = mesh.cornerAngle(fi, i, n),
                .area = area,
            };
            heads[v] = c;
        }
    }
    const out = try gpa.alloc(Vec3, ids.len);
    const work: Work = .{ .mesh = mesh, .ids = ids, .heads = heads, .links = links };
    for (out, 0..) |*normal, c| normal.* = work.at(c);
    work.interpolate(out);
    return out;
}

const Work = struct {
    mesh: *const Mesh,
    ids: []const u32,
    heads: []const u32,
    links: []Corner,

    fn smooth(self: Work, c: usize) ?Mesh.Smooth {
        return self.mesh.faces.items[self.links[c].face].smooth;
    }

    fn at(self: Work, c: usize) Vec3 {
        const n = self.links[c].normal;
        const sm = self.smooth(c) orelse return n;
        const threshold = minDot(sm);
        var sum = Vec3.zero;
        var j = self.heads[self.ids[c]];
        while (j != none) : (j = self.links[j].incident) {
            const other = self.links[j];
            if (n.dot(other.normal) < threshold or other.normal.eql(.zero)) continue;
            sum = sum.add(other.normal.scale(other.angle * if (sm.weighted) other.area else 1));
        }
        const len = sum.len();
        return if (len > 0 and std.math.isFinite(len)) sum.div(len) else n;
    }

    fn minDot(sm: Mesh.Smooth) f64 {
        return @cos(math.degToRad(std.math.clamp(sm.angle_deg, 0, 180))) - 1e-12;
    }

    fn coplanar(a: Vec3, b: Vec3) bool {
        return a.dot(b) >= 1 - 1e-12;
    }

    fn direction(self: Work, c: usize) Vec3 {
        return self.point(self.links[c].next).sub(self.point(c));
    }

    fn point(self: Work, c: usize) Vec3 {
        return self.mesh.verts.items[self.ids[c]];
    }

    // Internal cuts between coplanar polygons are not boundaries of the shading surface.
    fn markBoundary(self: Work, c: usize) void {
        const sm = self.smooth(c) orelse return;
        if (sm.angle_deg <= 0 or self.links[c].normal.eql(.zero)) return;
        const u = self.ids[c];
        const v = self.ids[self.links[c].next];
        if (u == v) return;
        var across = none;
        var j = self.heads[u];
        while (j != none) : (j = self.links[j].incident) {
            if (c == j) continue;
            const other = self.links[j];
            if (self.ids[other.next] == v) return; // Inconsistent winding or non-manifold edge.
            if (self.ids[other.prev] != v) continue;
            if (across != none) return;
            across = j;
        }
        if (across != none and coplanar(self.links[c].normal, self.links[across].normal) and
            std.meta.eql(self.smooth(across), self.smooth(c))) return;
        self.links[c].across = across;
        self.links[c].boundary = true;
    }

    fn continuation(self: Work, c: usize) u32 {
        const a = self.links[c];
        const direction_a = self.direction(c).normalized();
        var candidate = none;
        var j = self.heads[self.ids[a.next]];
        while (j != none) : (j = self.links[j].incident) {
            const b = self.links[j];
            if (!b.boundary or !coplanar(a.normal, b.normal) or !std.meta.eql(self.smooth(c), self.smooth(j))) continue;
            if (direction_a.dot(self.direction(j).normalized()) < 1 - 1e-10) continue;
            if ((a.across == none) != (b.across == none)) continue;
            if (a.across != none and !coplanar(self.links[a.across].normal, self.links[b.across].normal)) continue;
            if (candidate != none) return none;
            candidate = j;
        }
        if (candidate == none) return none;

        // A third contributing plane is a real junction, not just a split in the edge.
        const threshold = minDot(self.smooth(c).?);
        j = self.heads[self.ids[a.next]];
        while (j != none) : (j = self.links[j].incident) {
            const n = self.links[j].normal;
            if (n.dot(a.normal) < threshold or n.eql(.zero) or coplanar(n, a.normal)) continue;
            if (a.across == none or !coplanar(n, self.links[a.across].normal)) return none;
        }
        return candidate;
    }

    // Interpolate once over each maximal unambiguous straight chain. Read its
    // endpoints from the original angle-weighted field, not a previously edited chain.
    fn interpolate(self: Work, out: []Vec3) void {
        for (self.links, 0..) |_, c| self.markBoundary(c);
        for (self.links, 0..) |a, c| {
            if (!a.boundary) continue;
            const next = self.continuation(c);
            if (next == none or self.links[next].predecessor) continue;
            self.links[c].continuation = next;
            self.links[next].predecessor = true;
        }
        for (self.links, 0..) |a, c| {
            if (a.predecessor or a.continuation == none) continue;
            var end = a.continuation;
            while (self.links[end].continuation != none) end = self.links[end].continuation;
            const end_corner = self.links[end].next;
            const origin = self.point(c);
            const edge = self.point(end_corner).sub(origin);
            const length_sq = edge.lenSq();
            if (!(length_sq > 0) or !std.math.isFinite(length_sq)) continue;
            const first = self.at(c);
            const last = self.at(end_corner);
            const sm = self.smooth(c);
            var split = a.continuation;
            while (split != none) : (split = self.links[split].continuation) {
                const t = std.math.clamp(self.point(split).sub(origin).dot(edge) / length_sq, 0, 1);
                const n = first.lerp(last, t).normalized();
                if (n.eql(.zero)) continue;
                var j = self.heads[self.ids[split]];
                while (j != none) : (j = self.links[j].incident) {
                    if (coplanar(a.normal, self.links[j].normal) and std.meta.eql(sm, self.smooth(j))) out[j] = n;
                }
            }
        }
    }
};
