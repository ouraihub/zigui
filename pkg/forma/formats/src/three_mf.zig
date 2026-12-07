const std = @import("std");
const common = @import("common.zig");
const shell = @import("shell.zig");
const Allocator = common.Allocator;
const Bytes = common.Bytes;

const xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>";
const types = xml ++
    \\<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
    \\<Default Extension="rels"
    \\ ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
    \\<Default Extension="model"
    \\ ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>
    \\</Types>
;
const rels = xml ++
    \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
    \\<Relationship Target="/3D/3dmodel.model" Id="rel0"
    \\ Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
    \\</Relationships>
;
const model_start = xml ++
    \\<model unit="meter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
    \\<resources><object id="1" type="model"><mesh><vertices>
;

pub fn encode(gpa: Allocator, mesh: *const common.Mesh) common.Error![]u8 {
    try common.validate(mesh);
    if (mesh.verts.items.len >= 1 << 31) return error.OutputTooLarge;
    var tris: std.ArrayList(common.Tri) = .empty;
    defer tris.deinit(gpa);
    var triangulator: common.Triangulator = .empty;
    defer triangulator.deinit(gpa);
    for (0..mesh.faces.items.len) |fi| {
        const face = try common.faceTriangles(&triangulator, gpa, mesh, fi);
        if (@as(u64, tris.items.len) + face.len >= 1 << 31) return error.OutputTooLarge;
        try tris.appendSlice(gpa, face);
    }
    try shell.validate(gpa, mesh.verts.items, tris.items, error.InvalidThreeMfTopology, false);

    var model: Bytes = .empty;
    defer model.deinit(gpa);
    try model.appendSlice(gpa, model_start);
    for (mesh.verts.items) |v| {
        try model.print(gpa, "<vertex x=\"{d}\" y=\"{d}\" z=\"{d}\"/>", .{ v.x, v.y, v.z });
    }
    try model.appendSlice(gpa, "</vertices><triangles>");
    for (tris.items) |t| {
        try model.print(gpa, "<triangle v1=\"{d}\" v2=\"{d}\" v3=\"{d}\"/>", .{ t[0], t[1], t[2] });
    }
    try model.appendSlice(gpa, "</triangles></mesh></object></resources>" ++
        "<build><item objectid=\"1\"/></build></model>");
    return zip(gpa, &.{
        .{ .name = "[Content_Types].xml", .data = types },
        .{ .name = "_rels/.rels", .data = rels },
        .{ .name = "3D/3dmodel.model", .data = model.items },
    });
}

const Member = struct { name: []const u8, data: []const u8 };

fn zip(gpa: Allocator, members: []const Member) common.Error![]u8 {
    var local_size: u64 = 0;
    var central_size: u64 = 0;
    for (members) |m| {
        local_size += 30 + @as(u64, m.name.len) + m.data.len;
        central_size += 46 + @as(u64, m.name.len);
    }
    const total = local_size + central_size + 22;
    if (total >= std.math.maxInt(u32)) return error.OutputTooLarge;
    const count: u16 = @intCast(members.len);
    var out = try Bytes.initCapacity(gpa, @intCast(total));
    errdefer out.deinit(gpa);
    var central = try Bytes.initCapacity(gpa, @intCast(central_size));
    defer central.deinit(gpa);
    for (members) |m| {
        const offset: u32 = @intCast(out.items.len);
        const crc = std.hash.Crc32.hash(m.data);
        const size: u32 = @intCast(m.data.len);
        const name_len: u16 = @intCast(m.name.len);
        try common.appendInt(&out, gpa, u32, 0x04034b50);
        try common.appendInt(&central, gpa, u32, 0x02014b50);
        try common.appendInt(&central, gpa, u16, 20); // Version made by.
        for ([_]*Bytes{ &out, &central }) |target| {
            // Version needed, flags, method (stored), DOS time, DOS date (1980-01-01).
            for ([_]u16{ 20, 0, 0, 0, 0x21 }) |v| try common.appendInt(target, gpa, u16, v);
            for ([_]u32{ crc, size, size }) |v| try common.appendInt(target, gpa, u32, v);
            try common.appendInt(target, gpa, u16, name_len);
            try common.appendInt(target, gpa, u16, 0); // Extra field length.
        }
        try out.appendSlice(gpa, m.name);
        try out.appendSlice(gpa, m.data);
        try central.appendNTimes(gpa, 0, 10); // Comment, disk, attributes.
        try common.appendInt(&central, gpa, u32, offset);
        try central.appendSlice(gpa, m.name);
    }
    try out.appendSlice(gpa, central.items);
    try common.appendInt(&out, gpa, u32, 0x06054b50);
    for ([_]u16{ 0, 0, count, count }) |v| try common.appendInt(&out, gpa, u16, v);
    try common.appendInt(&out, gpa, u32, @intCast(central_size));
    try common.appendInt(&out, gpa, u32, @intCast(local_size));
    try common.appendInt(&out, gpa, u16, 0);
    return out.toOwnedSlice(gpa);
}
