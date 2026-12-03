//! Mesh 的材质与追加操作测试。

const std = @import("std");
const Mesh = @import("Mesh.zig");
const Material = @import("Material.zig");
const fixtures = @import("fixtures.zig");

const testing = std.testing;

const red: Material = .{ .name = "red", .color = .{ 1, 0, 0, 1 }, .metallic = 0, .roughness = 0.5 };

test "assignMaterial by tag keeps other faces on the default slot" {
    const gpa = testing.allocator;
    var m: Mesh = .empty;
    defer m.deinit(gpa);
    try fixtures.addBox(&m, gpa, .init(0, 0, 0), .init(1, 1, 1), "a");
    try fixtures.addBox(&m, gpa, .init(2, 0, 0), .init(3, 1, 1), "b");
    try m.assignMaterial(gpa, red, "b");
    try testing.expectEqual(@as(usize, 2), m.materials.items.len);
    try testing.expectEqualStrings("default", m.materials.items[0].name);
    for (m.faces.items, 0..) |f, i| {
        try testing.expectEqual(@as(u16, if (i < 6) 0 else 1), f.mat_id);
    }
    try m.assignMaterial(gpa, red, null);
    try testing.expectEqual(@as(usize, 2), m.materials.items.len);
    for (m.faces.items) |f| try testing.expectEqual(@as(u16, 1), f.mat_id);
}

test "assignMaterial with an unknown tag changes no face" {
    const gpa = testing.allocator;
    var m = try fixtures.box(gpa, .init(1, 1, 1));
    defer m.deinit(gpa);
    try m.assignMaterial(gpa, red, "missing");
    for (m.faces.items) |f| try testing.expectEqual(@as(u16, 0), f.mat_id);
}

test "appendMesh offsets vertices and remaps tags and materials by value" {
    const gpa = testing.allocator;
    var a = try fixtures.box(gpa, .init(1, 1, 1));
    defer a.deinit(gpa);
    var b: Mesh = .empty;
    defer b.deinit(gpa);
    try fixtures.addBox(&b, gpa, .init(5, 5, 5), .init(6, 6, 6), "other");
    try b.assignMaterial(gpa, red, null);

    try a.appendMesh(gpa, &b);
    try testing.expectEqual(@as(usize, 16), a.verts.items.len);
    try testing.expectEqual(@as(usize, 12), a.faces.items.len);
    const last = a.faceCorners(11);
    for (last) |vi| try testing.expect(vi >= 8);
    try testing.expectEqualStrings("other", a.tagName(a.faces.items[11].tags()[0]));
    try testing.expectEqualStrings("default", a.materials.items[0].name);
    try testing.expectEqual(@as(u16, 0), a.faces.items[0].mat_id);
    try testing.expectEqualStrings("red", a.materials.items[a.faces.items[11].mat_id].name);
    var lineages: [12]u64 = undefined;
    for (a.faces.items, &lineages) |f, *l| l.* = f.lineage;
    std.mem.sort(u64, &lineages, {}, std.sort.asc(u64));
    for (lineages[1..], lineages[0..11]) |x, y| try testing.expect(x != y);
}

fn appendAndClone(gpa: std.mem.Allocator) !void {
    var a = try fixtures.box(gpa, .init(1, 1, 1));
    defer a.deinit(gpa);
    var b = try fixtures.box(gpa, .init(1, 1, 1));
    defer b.deinit(gpa);
    try b.assignMaterial(gpa, red, "box");
    b.translate(.init(3, 0, 0));
    try a.appendMesh(gpa, &b);
    var c = try a.clone(gpa);
    c.deinit(gpa);
}

test "material and append paths leak nothing on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, appendAndClone, .{});
}
