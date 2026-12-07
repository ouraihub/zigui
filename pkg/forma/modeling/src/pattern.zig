//! Repeat a solid without changing its source mesh.

const std = @import("std");
const mesh_mod = @import("zigui_forma_mesh");
const boolean = @import("boolean.zig");
const placement = @import("placement.zig");

const Allocator = std.mem.Allocator;
const Mesh = mesh_mod.Mesh;
const Vec3 = mesh_mod.Vec3;
const Aabb = mesh_mod.Aabb;

/// Invalid array dimensions, exhausted work budget, or a failed solid union.
pub const Error = Mesh.Error || boolean.Error || error{ InvalidPattern, PatternLimit };

const max_instances = 256;
const max_unions = 64;
const max_faces = 200_000;

const Pattern = union(enum) {
    linear: Vec3,
    radial: struct { radius: f64, axis: placement.Axis },

    fn place(self: Pattern, instance: *Mesh, i: usize, count: usize) void {
        const index: f64 = @floatFromInt(i);
        switch (self) {
            .linear => |step| instance.translate(step.scale(index)),
            .radial => |ring| {
                instance.translate(switch (ring.axis) {
                    .x => .init(0, ring.radius, 0),
                    .y, .z => .init(ring.radius, 0, 0),
                });
                const angle = 360 * index / @as(f64, @floatFromInt(count));
                switch (ring.axis) {
                    .x => instance.rotateDeg(angle, 0, 0),
                    .y => instance.rotateDeg(0, angle, 0),
                    .z => instance.rotateDeg(0, 0, angle),
                }
            },
        }
    }
};

/// Repeat `mesh` at multiples of `step` (meters). Caller frees the resulting mesh.
pub fn linear(
    gpa: Allocator,
    mesh: *const Mesh,
    count: usize,
    step: Vec3,
    union_all: bool,
    op_id: u32,
) Error!Mesh {
    if (!step.isFinite()) return error.InvalidPattern;
    return repeat(gpa, mesh, count, .{ .linear = step }, union_all, op_id);
}

/// Offset by `radius` meters, then rotate evenly about `axis`. Caller frees the result.
pub fn radial(
    gpa: Allocator,
    mesh: *const Mesh,
    count: usize,
    radius: f64,
    axis: placement.Axis,
    union_all: bool,
    op_id: u32,
) Error!Mesh {
    if (!std.math.isFinite(radius)) return error.InvalidPattern;
    return repeat(gpa, mesh, count, .{ .radial = .{ .radius = radius, .axis = axis } }, union_all,
        op_id);
}

fn repeat(
    gpa: Allocator,
    mesh: *const Mesh,
    count: usize,
    pattern: Pattern,
    union_all: bool,
    op_id: u32,
) Error!Mesh {
    if (count == 0 or mesh.faces.items.len == 0) return error.InvalidPattern;
    if (count > max_instances or mesh.faces.items.len > max_faces) return error.PatternLimit;
    var out = try mesh.clone(gpa);
    errdefer out.deinit(gpa);
    pattern.place(&out, 0, count);
    var boxes: [max_instances]Aabb = undefined;
    boxes[0] = try finiteBounds(&out);
    var unions: usize = 0;
    if (count == 1) return out;

    var instance = try mesh.clone(gpa);
    defer instance.deinit(gpa);
    for (1..count) |i| {
        @memcpy(instance.verts.items, mesh.verts.items);
        pattern.place(&instance, i, count);
        const bounds = try finiteBounds(&instance);
        const overlaps = union_all and for (boxes[0..i]) |box| {
            if (box.overlaps(bounds, 0)) break true;
        } else false;
        if (overlaps) {
            if (unions == max_unions) return error.PatternLimit;
            unions += 1;
            const next = try boolean.apply(gpa, &out, &instance, .add, op_id);
            out.deinit(gpa);
            out = next;
        } else {
            if (instance.faces.items.len > max_faces - out.faces.items.len)
                return error.PatternLimit;
            try out.appendMesh(gpa, &instance);
        }
        if (out.faces.items.len > max_faces) return error.PatternLimit;
        boxes[i] = bounds;
    }
    return out;
}

fn finiteBounds(mesh: *const Mesh) Error!Aabb {
    var bounds: Aabb = .empty();
    for (mesh.verts.items) |p| {
        if (!p.isFinite()) return error.InvalidPattern;
        bounds.include(p);
    }
    return bounds;
}
