//! End-to-end checks for solid operations exposed through Forma-Pipe.

const std = @import("std");
const mesh_mod = @import("zigui_forma_mesh");
const scene_mod = @import("zigui_forma_scene");
const lang = @import("root.zig");
const gpa = std.testing.allocator;

fn run(scene: *scene_mod.Scene, code: []const u8) !void {
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(gpa);
    lang.run(gpa, scene, code, &diag) catch |err| {
        std.debug.print("Forma test: {s}\n", .{diag.message});
        return err;
    };
}

fn expectPart(
    scene: *const scene_mod.Scene,
    name: []const u8,
    volume: f64,
    components: usize,
    genus: i64,
) !void {
    const mesh = scene.getPart(name) orelse return error.MissingPart;
    var inv = try mesh_mod.Invariants.compute(gpa, mesh);
    defer inv.deinit(gpa);
    try std.testing.expect(inv.isValidSolid());
    try std.testing.expectEqual(components, inv.components);
    try std.testing.expectEqual(genus, inv.genus);
    try std.testing.expectApproxEqAbs(volume, inv.signed_volume, 1e-7);
}

test "CSG handles coplanar overlapping boxes and batched through-holes" {
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene,
        \\a = box(2)
        \\b = box(2, at=(1,0,0))
        \\joined = a | add(b)
        \\overlap = intersect(a, b)
        \\notched = a | cut(b)
        \\flange = box(4,2,0.4) | cut(cyl(0.5,1,segs=24))
        \\  | cut(cyl(0.25,1,segs=24), at=[(-1.4,-0.5,0),(-1.4,0.5,0),
        \\    (1.4,-0.5,0),(1.4,0.5,0)])
    );
    try expectPart(&scene, "joined", 12, 1, 0);
    try expectPart(&scene, "overlap", 4, 1, 0);
    try expectPart(&scene, "notched", 4, 1, 0);
    const disk_factor = 12 * @sin(std.math.pi / 12.0);
    try expectPart(&scene, "flange", 0.4 * (8 - disk_factor * 0.5), 1, 5);
}

test "open and closed shell preserve the box envelope and remove the expected volume" {
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene,
        \\closed = box(2) | shell(0.25, open_top=false)
        \\tray = box(2) | shell(thickness=0.25)
    );
    try expectPart(&scene, "closed", 8 - 1.5 * 1.5 * 1.5, 2, 0);
    try expectPart(&scene, "tray", 8 - 1.5 * 1.5 * 1.75, 1, 0);
}

test "segmented vertical bevel remains a valid solid" {
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene,
        \\rounded = box(3,2,1) | bevel(vertical,0.2,segs=3)
        \\tray = rounded | shell(0.15)
    );
    const rounded = scene.getPart("rounded") orelse return error.MissingPart;
    var inv = try mesh_mod.Invariants.compute(gpa, rounded);
    defer inv.deinit(gpa);
    try std.testing.expect(inv.isValidSolid());
    try std.testing.expect(inv.signed_volume < 6 and inv.signed_volume > 5.8);
    const tray = scene.getPart("tray") orelse return error.MissingPart;
    var tray_inv = try mesh_mod.Invariants.compute(gpa, tray);
    defer tray_inv.deinit(gpa);
    try std.testing.expect(tray_inv.isValidSolid());
    try std.testing.expect(tray_inv.signed_volume < inv.signed_volume and tray_inv.components == 1);
    try run(&scene, "angled = box(3,2,1) | bevel(\"dihedral>45\",0.1); alias = box(3,2,1) | bevel(vert,0.1)");
    var angled_inv = try mesh_mod.Invariants.compute(gpa, scene.getPart("angled").?);
    defer angled_inv.deinit(gpa);
    var alias_inv = try mesh_mod.Invariants.compute(gpa, scene.getPart("alias").?);
    defer alias_inv.deinit(gpa);
    try std.testing.expect(angled_inv.isValidSolid() and alias_inv.isValidSolid());
    try std.testing.expect(angled_inv.signed_volume < alias_inv.signed_volume and alias_inv.signed_volume < 6);
}

test "arrays separate or fuse instances and support a non-Z radial axis" {
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene,
        \\separate = box(1) | array(n=3,step=(2,0,0),union=false)
        \\fused = box(1) | pattern_linear(3,step=(0.5,0,0))
        \\ring = radial(box(1),4,r=3,axis=x,union=false)
        \\placed = box(1, at=[(0,0,0),(0.5,0,0)])
    );
    try expectPart(&scene, "separate", 3, 3, 0);
    try expectPart(&scene, "fused", 2, 1, 0);
    try expectPart(&scene, "ring", 4, 4, 0);
    try expectPart(&scene, "placed", 1.5, 1, 0);
    const ring = scene.getPart("ring") orelse return error.MissingPart;
    try std.testing.expectApproxEqAbs(@as(f64, 1), ring.aabb().size().x, 1e-8);
}

test "an overlapping non-unioned array aborts the whole script" {
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(gpa);
    try run(&scene, "a = box(1)");
    try std.testing.expectError(error.InvariantViolation, lang.run(
        gpa,
        &scene,
        "a = box(3); b = box(1) | array(2,step=(0.5,0,0),union=false)",
        &diag,
    ));
    try std.testing.expect(scene.getPart("b") == null);
    try expectPart(&scene, "a", 1, 1, 0);
}
