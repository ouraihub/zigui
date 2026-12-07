const std = @import("std");
const Scene = @import("zigui_forma_scene").Scene;
const Diagnostic = @import("zigui_forma_scene").Diagnostic;
const geom = @import("zigui_forma_mesh");
const lang = @import("root.zig");
const testing = std.testing;
const gpa = testing.allocator;

fn run(scene: *Scene, src: []const u8) !void {
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    var obs = lang.evalDialect(gpa, scene, src, &diag, .compact, null) catch |err| {
        std.debug.print("Compact test: {s}\n", .{diag.message});
        return err;
    };
    obs.deinit(gpa);
}

fn expectSolid(scene: *const Scene, name: []const u8, volume: f64) !void {
    const mesh = scene.getPart(name) orelse return error.MissingPart;
    var inv = try geom.Invariants.compute(gpa, mesh);
    defer inv.deinit(gpa);
    try testing.expect(inv.isValidSolid());
    try testing.expectApproxEqAbs(volume, inv.signed_volume, 1e-7);
}

test "Compact uses first new placement, every inline tool placement, and consumes named operands" {
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene,
        \\# Arbitrary part IDs, even those that are reserved in Pipe.
        \\box true 2*2 4/2 1 z0 -0.5 @ 0 0 0, 100 0 0
        \\sub true box 0.5 0.5 2 @ -1 0 0 , 1 0 0
        \\new named-tool box 0.5 0.5 2
        \\sub true named-tool @ 100 0 0 # named operands ignore trailing tokens
        \\new outside box 1 1 1 @ 10 0 0
        \\add true outside
        \\box π 2 2 2
        \\box mask 2 2 2 @ 1 0 0
        \\int π mask
        \\add π π
    );
    try expectSolid(&scene, "true", 8.25);
    try expectSolid(&scene, "π", 4);
    try testing.expect(scene.getPart("true").?.findTag("bool:named-tool") != null);
    try testing.expect(scene.getPart("named-tool") == null);
    try testing.expect(scene.getPart("outside") == null);
    try testing.expect(scene.getPart("mask") == null);
    try testing.expectEqual(@as(usize, 2), scene.partList().len);
}

test "Compact primitive options run axis then rotation then bottom alignment then placement" {
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene,
        \\cyl cylinder 1 4 8 X rot 0 0 90 z0 3 @ 1 2 4
        \\cone taper 1 0 2 ax Y
        \\sph globe 1 16
        \\tor ring 2 .5
        \\rev profile 12 1,-1 1,1
        \\arc handle 0 0 0 2 2 0 90 0.2 12
        \\tube rail 0.25 0,0,0 0,0,2
        \\ext2 plate -2 -1 0,0 1,0 0,1 z0 2 @ 0 0 3
        \\ext2 inversion 2 1 0,0 1,0 0,1
    );
    const bb = scene.getPart("cylinder").?.aabb();
    try testing.expectApproxEqAbs(@as(f64, 0), bb.min.y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 4), bb.max.y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 7), bb.min.z, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 5), scene.getPart("plate").?.aabb().min.z, 1e-12);
    try expectSolid(&scene, "plate", 0.5);
    try expectSolid(&scene, "profile", 6);
    try expectSolid(&scene, "rail", 0.375);
    const inversion = scene.getPart("inversion").?;
    const top = inversion.findTag("top").?;
    for (inversion.faces.items, 0..) |face, fi| {
        if (!face.hasTag(top)) continue;
        for (inversion.faceCorners(fi)) |v| try testing.expectEqual(@as(f64, 1), inversion.verts.items[v].z);
        break;
    } else return error.MissingCap;
}

test "Compact modifiers preserve selectors, numeric truncation, and mirror union" {
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene,
        \\box raised 2 2 2
        \\ext raised z>0.9 1
        \\ins raised tag:cap 0.25 -0.25
        \\box smooth 2 2 2
        \\subdiv smooth 1.9
        \\box tray 2 2 2
        \\shl tray .25 closed
        \\box mirrored 1 2 3
        \\z0 mirrored 2
        \\rot mirrored 0 0 90
        \\mov mirrored 2 0 0
        \\mir mirrored X
        \\scl mirrored 2 1 1
        \\box rounded 2 2 2
        \\bev rounded dihedral>45 0.15 2.9
    );
    try testing.expectApproxEqAbs(@as(f64, 2), scene.getPart("raised").?.aabb().max.z, 1e-12);
    try testing.expectEqual(@as(usize, 24), scene.getPart("smooth").?.faces.items.len);
    try expectSolid(&scene, "tray", 8 - 1.5 * 1.5 * 1.5);
    try expectSolid(&scene, "mirrored", 24);
    try testing.expectApproxEqAbs(@as(f64, -6), scene.getPart("mirrored").?.aabb().min.x, 1e-12);
    var rounded = try geom.Invariants.compute(gpa, scene.getPart("rounded").?);
    defer rounded.deinit(gpa);
    try testing.expect(rounded.isValidSolid() and rounded.signed_volume < 8);
}

test "Compact rollback, undo, limits and failures use the real scene and physical line numbers" {
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    try run(&scene, "new work-piece box 1 1 1\nckpt μ\ndel work-piece\nrb μ\nmov work-piece 1 0 0");
    try testing.expectApproxEqAbs(@as(f64, 0.5), scene.getPart("work-piece").?.aabb().min.x, 1e-12);
    try run(&scene, "del work-piece\nundo\nmov work-piece\u{2003}1 0 0");
    try testing.expectApproxEqAbs(@as(f64, 1.5), scene.getPart("work-piece").?.aabb().min.x, 1e-12);

    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    try testing.expectError(error.UnknownPart, lang.evalDialect(gpa, &scene,
        "new temp box 1 1 1\nadd work-piece temp\r\n  # still a physical line\r\nmov temp 1 2 3",
        &diag, .compact, null));
    try testing.expectEqualStrings("line 4: unknown part 'temp' (existing parts: work-piece)", diag.message);
    try expectSolid(&scene, "work-piece", 1);
    try testing.expect(scene.getPart("temp") == null);
    try testing.expectError(error.Syntax, lang.evalDialect(gpa, &scene, "# note\n\nbox bad 1 2 missing", &diag, .compact, null));
    try testing.expectEqualStrings("line 3: expected number, got 'missing'", diag.message);
    try testing.expectError(error.Syntax, lang.evalDialect(gpa, &scene, "# note\nbox bad 1 2 1+2", &diag, .compact, null));
    try testing.expectEqualStrings("line 2: expected number, got '1+2'", diag.message);
    try testing.expectError(error.Syntax, lang.evalDialect(gpa, &scene, "box bad 1 2 3 @ 0,0,0", &diag, .compact, null));
    try testing.expectEqualStrings("line 1: '@' placement expects 'x y z', got '0'", diag.message);
    try testing.expectError(error.OpFailed, lang.evalDialect(gpa, &scene, "\nbev work-piece sharp:120 .1", &diag, .compact, null));
    try testing.expectEqualStrings("line 2: operation failed: bevel: edge selector matched 0 edges", diag.message);
    scene.max_statements = 1;
    try testing.expectError(error.LimitExceeded, lang.evalDialect(gpa, &scene, "# no count\nbox one 1 1 1\nbox two 1 1 1", &diag, .compact, null));
    try testing.expectEqualStrings("script exceeds maximum statement limit (1)", diag.message);
    try testing.expect(scene.getPart("one") == null);
}
