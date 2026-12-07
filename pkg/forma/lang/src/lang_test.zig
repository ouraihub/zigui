//! Forma-Pipe 执行测试：事务回滚、上限、内存。逐字对照参照引擎的用例在 pkg/forma/tests。

const std = @import("std");
const forma_scene = @import("zigui_forma_scene");
const lang = @import("root.zig");

const testing = std.testing;
const Scene = forma_scene.Scene;
const Diagnostic = forma_scene.Diagnostic;

fn evalText(gpa: std.mem.Allocator, scene: *Scene, src: []const u8, diag: *Diagnostic) ![]u8 {
    var obs = try lang.eval(gpa, scene, src, diag);
    defer obs.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    obs.writeText(&out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test "a failing script leaves the scene as it was" {
    const gpa = testing.allocator;
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    try lang.run(gpa, &scene, "a = box(1)", &diag);
    try testing.expectError(error.Unknown, lang.run(gpa, &scene, "b = box(2)\nc = nope(1)", &diag));
    try testing.expectEqualStrings("line 2: nope(): unknown function 'nope'", diag.message);
    try testing.expectEqual(@as(usize, 1), scene.partList().len);
    try testing.expect(scene.getPart("b") == null);
}

test "observation text matches the reference format" {
    const gpa = testing.allocator;
    var scene: Scene = .empty;
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const text = try evalText(gpa, &scene, "a = box(0.25, 0.75, 0.025)", &diag);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        "OK [0.00ms] parts=1\n" ++
            "- a: V=8 F=6 WT=ok NM=0 B=0 g=0 vol=0.005 " ++
            "bbox=[-0.12,-0.38,-0.01]..[0.12,0.38,0.01] " ++
            "size=[0.25,0.75,0.03]\n" ++
            "  tags: back(1) bottom(1) front(1) left(1) right(1) top(1)\n" ++
            "diff: +a (vol=0.005)",
        text,
    );
}

test "nesting and statement limits are enforced" {
    const gpa = testing.allocator;
    var scene: Scene = .{ .max_statements = 2 };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const many = "a = 1\nb = 2\nc = 3";
    try testing.expectError(error.LimitExceeded, lang.run(gpa, &scene, many, &diag));
    try testing.expectEqualStrings("script exceeds maximum statement limit (2)", diag.message);
    const open: [200]u8 = @splat('(');
    const close: [200]u8 = @splat(')');
    const deep = "x = " ++ open ++ "1" ++ close;
    try testing.expectError(error.LimitExceeded, lang.run(gpa, &scene, deep, &diag));
    const expected = "expression nesting exceeds limit (128)";
    try testing.expect(std.mem.endsWith(u8, diag.message, expected));
}

test "undo inside a script consumes the pre-run snapshot" {
    const gpa = testing.allocator;
    var scene: Scene = .empty;
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    try lang.run(gpa, &scene, "a = box(1)", &diag);
    try lang.run(gpa, &scene, "b = box(2)\nundo()", &diag);
    try testing.expect(scene.getPart("b") == null);
    try testing.expect(scene.getPart("a") != null);
}

test "failed script does not consume undo history or leave a checkpoint" {
    const gpa = testing.allocator;
    var scene: Scene = .empty;
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    try lang.run(gpa, &scene, "a = box(1)", &diag);
    const script = "b = box(2); checkpoint('temp'); undo(); nope()";
    try testing.expectError(error.Unknown, lang.run(gpa, &scene, script, &diag));
    try testing.expect(scene.getPart("a") != null);
    try testing.expect(scene.getPart("b") == null);
    try testing.expectError(error.UnknownCheckpoint, scene.rollback(gpa, "temp", &diag));
    try scene.undo(gpa, &diag);
    try testing.expect(scene.getPart("a") == null);
}

fn everything(gpa: std.mem.Allocator) !void {
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const src =
        \\base = box(2, 2, 0.5, z0=0) | mat("steel", color=(0.5, 0.5, 0.6), faces="top")
        \\post = cyl(0.2, 1, segs=200, at=[(-0.5,0,0), (0.5,0,0)]) | on(base) | color(1, 0, 0)
        \\ring = torus(1, 0.1) | align("x", "max", 3) | rot(0, 0, 45) | scale(2, 1)
        \\tube = pipe(1, 0.5, 2, axis="x") | move((1, 2, 3))
        \\checkpoint("t")
        \\del("tube")
        \\rollback("t")
        \\v = [sqrt(4) * 2, -pi, deg(1), "s", true]
    ;
    var obs = try lang.eval(gpa, &scene, src, &diag);
    obs.deinit(gpa);
    lang.run(gpa, &scene, "x = box(1) | foo(1)", &diag) catch |e| switch (e) {
        error.Unknown => {},
        else => return e,
    };
}

test "a script touching every supported path leaks nothing on allocation failure" {
    try @import("alloc_check.zig").check(everything);
}

test "profile solids and spatial query results are usable in a script" {
    const gpa = testing.allocator;
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    const text = try evalText(gpa, &scene,
        \\a = box(2)
        \\b = box(2,at=(3,0,0))
        \\area = section(a,0)
        \\gap = clearance(a,b)
        \\screw = helix(r_minor=0.01,r_major=0.012,pitch=0.005,turns=2.5)
        \\taper = loft([(0,[(0,0),(1,0),(1,1),(0,1)]),(1,[(0,0),(0.5,0),(0.5,0.5),(0,0.5)])],segs=16)
        \\derived = box(area,gap,1)
    , &diag);
    defer gpa.free(text);
    try testing.expectEqual(@as(usize, 5), scene.partList().len);
    const derived = scene.getPart("derived") orelse return error.MissingPart;
    try testing.expectEqual([3]f64{ 4, 1, 1 }, derived.aabb().size().toArray());
    try testing.expect(std.mem.indexOf(u8, text, "loops=1 area=4.0000") != null);
    try testing.expect(std.mem.indexOf(u8, text, "CLEAR min_dist=1.0000") != null);
}

test "failed host import rolls the script back" {
    const gpa = testing.allocator;
    const Mesh = @import("zigui_forma_mesh").Mesh;
    const TestLoader = struct {
        fn load(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: ?bool, _: u32) !Mesh {
            return error.FileNotFound;
        }
    };
    var context: u8 = 0;
    var scene: Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var diag: Diagnostic = .empty;
    defer diag.deinit(gpa);
    try lang.run(gpa, &scene, "a = box(1)", &diag);
    try testing.expectError(error.ImportFailed, lang.evalWithLoader(
        gpa,
        &scene,
        "a = box(2); missing = load('missing.obj')",
        &diag,
        .{ .context = &context, .load = TestLoader.load },
    ));
    const a = scene.getPart("a") orelse return error.MissingPart;
    try testing.expectEqual([3]f64{ 1, 1, 1 }, a.aabb().size().toArray());
    try testing.expect(scene.getPart("missing") == null);
}
