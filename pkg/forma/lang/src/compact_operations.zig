//! Compact operations on existing parts: boolean tools, features and transforms.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const modeling = @import("zigui_forma_modeling");
const value = @import("value.zig");
const Line = @import("CompactLine.zig");
const primitives = @import("compact_primitives.zig");

const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Error = value.Error;
const d = geom.decimal.display;
const eq = std.mem.eql;
const Tokens = Line.Tokens;
const Command = Line.Command;

fn validScale(n: f64) bool {
    return Line.positive(@abs(n));
}

fn firstChar(text: []const u8) []const u8 {
    return text[0 .. std.unicode.utf8ByteSequenceLength(text[0]) catch unreachable];
}

// The reference tags faces originating from overlapping named tools. A
// placement-built operand has no scene name and gets no such tag.
fn boolean(
    self: Line,
    a: *const Mesh,
    b: *const Mesh,
    kind: modeling.boolean.Kind,
    name: ?[]const u8,
) Error!Mesh {
    const gpa = self.gpa;
    const op_id = self.scene.nextOp();
    const aa = a.aabb();
    const bb = b.aabb();
    if (!aa.isValid() or !bb.isValid()) return switch (kind) {
        .add => (if (aa.isValid()) a else b).clone(gpa),
        .cut => a.clone(gpa),
        .intersect => Mesh.empty,
    };
    const extent = aa.max.max(bb.max).sub(aa.min.min(bb.min));
    if (!aa.overlaps(bb, 1e-5 * @max(extent.x, extent.y, extent.z, 1e-9))) {
        if (kind == .intersect) return .empty;
        var result = try a.clone(gpa);
        errdefer result.deinit(gpa);
        if (kind == .add) result.appendMesh(gpa, b) catch |err| return self.opError(err);
        return result;
    }
    if (name) |n| {
        var tagged = try b.clone(gpa);
        defer tagged.deinit(gpa);
        const text = try std.fmt.allocPrint(gpa, "bool:{s}", .{n});
        defer gpa.free(text);
        const tag = tagged.internTag(gpa, text) catch |err| return self.opError(err);
        for (tagged.faces.items, 0..) |face, fi| {
            if (face.tag_count < Mesh.max_tags)
                tagged.addFaceTag(fi, tag) catch |err| return self.opError(err);
        }
        return modeling.boolean.apply(gpa, a, &tagged, kind, op_id) catch |err|
            return self.opError(err);
    }
    return modeling.boolean.apply(gpa, a, b, kind, op_id) catch |err| return self.opError(err);
}

/// Apply inline placements in order, or consume the named tool after success.
pub fn booleanStmt(self: Line, cmd: Command, target: []const u8, args: Tokens) Error!void {
    const kind: modeling.boolean.Kind = switch (cmd) {
        .add => .add,
        .sub => .cut,
        .int => .intersect,
        else => unreachable,
    };
    const gpa = self.gpa;
    if (primitives.kinds.get(args[0])) |p| {
        var prim = try primitives.build(self, p, args[1..]);
        defer prim.deinit(gpa);
        const base = try self.part(target);
        var acc: Mesh = .empty;
        defer acc.deinit(gpa);
        var tool: ?Mesh = null;
        defer if (tool) |*mesh| mesh.deinit(gpa);
        for (prim.points(), 0..) |point, j| {
            const operand = if (point.lenSq() > 1e-12) blk: {
                if (tool == null) tool = try prim.mesh.clone(gpa);
                const instance = &tool.?;
                @memcpy(instance.verts.items, prim.mesh.verts.items);
                instance.translate(point);
                break :blk instance;
            } else &prim.mesh;
            const next = try boolean(self, if (j == 0) base else &acc, operand, kind, null);
            acc.deinit(gpa);
            acc = next;
        }
        return self.setPart(target, &acc);
    }
    const other = args[0];
    const a = try self.part(target);
    const b = try self.part(other);
    var result = try boolean(self, a, b, kind, other);
    defer result.deinit(gpa);
    try self.setPart(target, &result);
    if (!eq(u8, target, other)) {
        self.scene.removePart(gpa, other, self.diag) catch |err| return self.sceneError(err);
    }
}

fn bevel(self: Line, target: []const u8, tokens: Tokens) Error!void {
    const text = tokens[0];
    const selection = @import("solid_ops.zig").parseBevelSelection(text) orelse
        return self.fail(error.InvalidValue, "unknown or invalid edge selector '{s}'", .{text});
    const width = try self.numberArg(tokens[1]);
    const segs = if (tokens.len > 2) value.toCount(try self.numberArg(tokens[2])) else 1;
    const mesh = try self.part(target);
    const op_id = self.scene.nextOp();
    if (width <= 1e-7) return self.setPart(target, mesh);
    if (std.math.isNan(selection.angle) or selection.angle > 180)
        return self.fail(
            error.OpFailed,
            "operation failed: bevel: edge selector matched 0 edges",
            .{},
        );
    var result = modeling.bevel.applyWithSharpAngle(
        self.gpa,
        mesh,
        selection.kind,
        width,
        segs,
        op_id,
        @max(0, selection.angle),
    ) catch |err| switch (err) {
        error.NoMatchingEdges => return self.fail(
            error.OpFailed,
            "operation failed: bevel: edge selector matched 0 edges",
            .{},
        ),
        else => return self.opError(err),
    };
    defer result.deinit(self.gpa);
    try self.setPart(target, &result);
}

/// Apply a feature or transform after command arity validation.
pub fn modify(self: Line, cmd: Command, target: []const u8, args: Tokens) Error!void {
    const gpa = self.gpa;
    switch (cmd) {
        .bev => return bevel(self, target, args),
        .shl => {
            const thickness = try self.numberArg(args[0]);
            const open = args.len < 2 or !eq(u8, args[1], "closed");
            const mesh = try self.part(target);
            if (!Line.positive(thickness))
                return self.fail(
                    error.OpFailed,
                    "operation failed: shell thickness must be positive",
                    .{},
                );
            const op_id = self.scene.nextOp();
            var result = modeling.shell.apply(gpa, mesh, thickness, open, op_id) catch |err|
                return self.opError(err);
            defer result.deinit(gpa);
            return self.setPart(target, &result);
        },
        .ext, .ins => {
            const features = modeling.face_features;
            const selector = if (args[0].len >= 2 and
                std.mem.findScalar(u8, "xyz", args[0][0]) != null and
                (args[0][1] == '>' or args[0][1] == '<'))
                features.Selector{ .coordinate = .{
                    .axis = switch (args[0][0]) {
                        'x' => .x,
                        'y' => .y,
                        else => .z,
                    },
                    .greater = args[0][1] == '>',
                    .value = Line.literal(args[0][2..]) orelse
                        return self.fail(error.InvalidValue, "invalid float literal", .{}),
                } }
            else
                features.Selector.parse(args[0]) catch
                    return self.fail(error.InvalidValue, "invalid float literal", .{});
            const amount = try self.numberArg(args[1]);
            const depth = if (cmd == .ins and args.len > 2) try self.numberArg(args[2]) else 0;
            const mesh = try self.part(target);
            const op_id = self.scene.nextOp();
            const op = if (cmd == .ext)
                features.extrude(gpa, mesh, selector, amount, null, op_id)
            else
                features.inset(gpa, mesh, selector, amount, depth, op_id);
            var result = op catch |err| switch (err) {
                error.NoSelectedFaces => return self.fail(
                    error.OpFailed,
                    "operation failed: {s}: face selector matched 0 faces",
                    .{if (cmd == .ext) "extrude" else "inset"},
                ),
                error.ZeroExtrusionNormal => return self.fail(
                    error.OpFailed,
                    "operation failed: extrude: selected faces have zero average normal",
                    .{},
                ),
                else => |e| return self.opError(e),
            };
            defer result.deinit(gpa);
            return self.setPart(target, &result);
        },
        .subdiv => {
            const levels = value.toCount(try self.numberArg(args[0]));
            const mesh = try self.part(target);
            const op_id = self.scene.nextOp();
            const op = modeling.face_features.subdiv(gpa, mesh, levels, null, op_id);
            var result = op catch |err| switch (err) {
                error.NoSelectedFaces, error.ZeroExtrusionNormal => return self.fail(error.OpFailed, "operation failed: {s}", .{@errorName(err)}),
                else => |e| return self.opError(e),
            };
            defer result.deinit(gpa);
            return self.setPart(target, &result);
        },
        .mov, .rot, .scl => {
            const n = try self.vector(args);
            if (cmd == .scl and (!validScale(n.x) or !validScale(n.y) or !validScale(n.z)))
                return self.fail(
                    error.OpFailed,
                    "operation failed: scale requires non-zero finite axes " ++
                        "(sx={f}, sy={f}, sz={f})",
                    .{ d(n.x), d(n.y), d(n.z) },
                );
            var mesh = try (try self.part(target)).clone(gpa);
            defer mesh.deinit(gpa);
            switch (cmd) {
                .mov => primitives.movePlaced(&mesh, n),
                .rot => if (n.lenSq() > 1e-12) mesh.rotateDeg(n.x, n.y, n.z),
                .scl => if (@max(@abs(n.x - 1), @abs(n.y - 1), @abs(n.z - 1)) > 1e-12)
                    mesh.scaleBy(n),
                else => unreachable,
            }
            return self.setPart(target, &mesh);
        },
        .z0 => {
            const z = try self.numberArg(args[0]);
            var mesh = try (try self.part(target)).clone(gpa);
            defer mesh.deinit(gpa);
            primitives.alignZ(&mesh, z);
            return self.setPart(target, &mesh);
        },
        .mir => {
            const mesh = try self.part(target);
            const axis = firstChar(args[0]);
            const scale: Vec3 = switch (std.ascii.toLower(axis[0])) {
                'x' => .init(-1, 1, 1),
                'y' => .init(1, -1, 1),
                'z' => .init(1, 1, -1),
                else => return self.fail(
                    error.OpFailed,
                    "operation failed: invalid mirror axis '{s}' (use x, y, z)",
                    .{axis},
                ),
            };
            var reflected = try mesh.clone(gpa);
            defer reflected.deinit(gpa);
            reflected.scaleBy(scale);
            var result = try boolean(self, mesh, &reflected, .add, "mirror");
            defer result.deinit(gpa);
            return self.setPart(target, &result);
        },
        else => unreachable,
    }
}
