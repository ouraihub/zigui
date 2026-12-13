//! Compact primitive signatures, mesh construction and ordered placement options.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const modeling = @import("zigui_forma_modeling");
const value = @import("value.zig");
const Line = @import("CompactLine.zig");

const Allocator = std.mem.Allocator;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Error = value.Error;
const d = geom.decimal.display;
const Tokens = Line.Tokens;
const Words = Line.Words;
const positive = Line.positive;

/// Translate a nonempty mesh so its lower bound lies at z.
pub fn alignZ(mesh: *Mesh, z: f64) void {
    const bb = mesh.aabb();
    if (bb.isValid()) mesh.translate(.init(0, 0, z - bb.min.z));
}

/// Apply a placement or movement above the Compact translation threshold.
pub fn movePlaced(mesh: *Mesh, p: Vec3) void {
    if (p.lenSq() > 1e-12) mesh.translate(p);
}

/// Primitive names accepted in a declaration or inline boolean operand.
pub const Kind = enum { box, cyl, cone, sphere, torus, rev, arc, tube, ext2 };

/// Short and long spellings share the same argument grammar.
pub const kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "box", .box },
    .{ "cyl", .cyl },
    .{ "cone", .cone },
    .{ "sph", .sphere },
    .{ "sphere", .sphere },
    .{ "tor", .torus },
    .{ "torus", .torus },
    .{ "rev", .rev },
    .{ "arc", .arc },
    .{ "tube", .tube },
    .{ "ext2", .ext2 },
});

const Option = enum { placement, z0, axis, rotate };
const options = std.StaticStringMap(Option).initComptime(.{
    .{ "@", .placement }, .{ "z0", .z0 }, .{ "ax", .axis }, .{ "rot", .rotate },
});

fn isAxis(text: []const u8) bool {
    return text.len == 1 and std.mem.findScalar(u8, "xyzXYZ", text[0]) != null;
}

/// Owns the oriented base mesh and any explicit translations.
pub const Primitive = struct {
    mesh: Mesh,
    placements: std.ArrayList(Vec3) = .empty,

    /// Release the mesh and placement storage using the line allocator.
    pub fn deinit(self: *Primitive, gpa: Allocator) void {
        self.mesh.deinit(gpa);
        self.placements.deinit(gpa);
        self.* = undefined;
    }

    /// Borrow all placements, defaulting to a single instance at the origin.
    pub fn points(self: *const Primitive) []const Vec3 {
        return if (self.placements.items.len == 0) &.{Vec3.zero} else self.placements.items;
    }
};

fn readPlacements(self: Line, tokens: Tokens, placements: *std.ArrayList(Vec3)) Error!void {
    const text = try std.mem.join(self.gpa, " ", tokens);
    defer self.gpa.free(text);
    var groups = std.mem.splitScalar(u8, text, ',');
    while (groups.next()) |group| {
        var words: Words = .{ .rest = group };
        const x = words.next() orelse continue;
        const y = words.next();
        const z = words.next();
        if (y == null or z == null or words.next() != null)
            return self.fail(error.Syntax, "'@' placement expects 'x y z', got '{s}'", .{group});
        try placements.append(self.gpa, try self.vector(&.{ x, y.?, z.? }));
    }
}

/// Construct one owned primitive. The caller applies placements and calls deinit.
pub fn build(self: Line, kind: Kind, args: Tokens) Error!Primitive {
    const spec: struct { usize, []const u8 } = switch (kind) {
        .box => .{ 3, "box requires sx sy sz" },
        .cyl => .{ 2, "cyl requires r h [segs] [ax]" },
        .cone => .{ 3, "cone requires r0 r1 h [segs] [ax]" },
        .sphere => .{ 1, "sph requires r" },
        .torus => .{ 2, "tor requires R r" },
        .rev => .{ 3, "rev requires segs r0,z0 r1,z1 ..." },
        .arc => .{ 8, "arc requires cx cy cz rx rz a0 a1 r [segs]" },
        .tube => .{ 3, "tube requires r x0,y0,z0 x1,y1,z1 ..." },
        .ext2 => .{ 5, "ext2 requires z0 z1 x0,y0 x1,y1 x2,y2 ..." },
    };
    const required, const signature = spec;
    if (args.len < required) return self.fail(error.Argument, "{s}", .{signature});
    const gpa = self.gpa;
    const op_id = self.scene.nextOp();
    const prim = modeling.primitives;
    var axis: u8 = 'z';
    var i: usize = required;
    const result: Error!Mesh = switch (kind) {
        .box => blk: {
            const n = try self.vector(args);
            if (!positive(n.x) or !positive(n.y) or !positive(n.z))
                return self.fail(
                    error.InvalidValue,
                    "box requires positive dimensions (sx={f}, sy={f}, sz={f})",
                    .{ d(n.x), d(n.y), d(n.z) },
                );
            break :blk prim.box(gpa, n.x, n.y, n.z, op_id);
        },
        .cyl, .cone, .sphere => blk: {
            const r = try self.numberArg(args[0]);
            const r1 = if (kind == .cone) try self.numberArg(args[1]) else 0;
            const h = if (kind == .sphere) 0 else try self.numberArg(args[required - 1]);
            switch (kind) {
                .cyl => if (!positive(r) or !positive(h))
                    return self.fail(
                        error.InvalidValue,
                        "cyl requires positive radius and height (r={f}, h={f})",
                        .{ d(r), d(h) },
                    ),
                .cone => if (!positive(h) or !std.math.isFinite(r) or !std.math.isFinite(r1) or
                    r < 0 or r1 < 0 or @max(r, r1) <= 1e-9)
                    return self.fail(
                        error.InvalidValue,
                        "cone requires positive height and at least one positive radius",
                        .{},
                    ),
                .sphere => if (!positive(r))
                    return self.fail(
                        error.InvalidValue,
                        "sphere requires positive radius (r={f})",
                        .{d(r)},
                    ),
                else => unreachable,
            }
            var segs: usize = 32;
            if (i < args.len and options.get(args[i]) == null and
                (kind == .sphere or !isAxis(args[i])))
            {
                segs = value.toCount(try self.numberArg(args[i]));
                i += 1;
            }
            if (i < args.len and kind != .sphere and isAxis(args[i])) {
                axis = args[i][0];
                i += 1;
            }
            break :blk switch (kind) {
                .cyl => prim.cylinder(gpa, r, h, segs, op_id),
                .cone => prim.cone(gpa, r, r1, h, segs, op_id),
                .sphere => prim.sphere(gpa, r, segs, @max(segs / 2, 12), op_id),
                else => unreachable,
            };
        },
        .torus => blk: {
            const r = try self.numberArg(args[0]);
            const minor = try self.numberArg(args[1]);
            if (!positive(r) or !positive(minor))
                return self.fail(
                    error.InvalidValue,
                    "torus requires positive major and minor radii",
                    .{},
                );
            break :blk prim.torus(gpa, r, minor, 32, 16, op_id);
        },
        else => try profile(self, kind, args, &i, op_id),
    };
    const mesh = result catch |err| return self.opError(err);

    var out: Primitive = .{ .mesh = mesh };
    errdefer out.deinit(gpa);
    var z0: ?f64 = null;
    var rot: ?Vec3 = null;
    while (i < args.len) {
        const option = options.get(args[i]) orelse
            return self.fail(error.Syntax, "unexpected trailing token '{s}'", .{args[i]});
        i += 1;
        switch (option) {
            .axis => if (i < args.len) {
                axis = args[i][0];
                i += 1;
            },
            .rotate => {
                if (args.len - i < 3)
                    return self.fail(error.Argument, "rot requires rx ry rz", .{});
                rot = try self.vector(args[i..]);
                i += 3;
            },
            .z0 => {
                if (i == args.len) return self.fail(error.Argument, "z0 requires value", .{});
                z0 = try self.numberArg(args[i]);
                i += 1;
            },
            .placement => {
                try readPlacements(self, args[i..], &out.placements);
                break;
            },
        }
    }
    switch (std.ascii.toLower(axis)) {
        'x' => out.mesh.rotateDeg(0, 90, 0),
        'y' => out.mesh.rotateDeg(90, 0, 0),
        else => {},
    }
    if (rot) |v| out.mesh.rotateDeg(v.x, v.y, v.z);
    if (z0) |z| alignZ(&out.mesh, z);
    return out;
}

fn profile(self: Line, kind: Kind, args: Tokens, i: *usize, op_id: u32) Error!Mesh {
    const curves = modeling.profile_prims;
    const gpa = self.gpa;
    switch (kind) {
        .rev, .ext2 => {
            const a = try self.numberArg(args[0]);
            const b = if (kind == .ext2) try self.numberArg(args[1]) else 0;
            i.* = if (kind == .rev) 1 else 2;
            var points: std.ArrayList([2]f64) = .empty;
            defer points.deinit(gpa);
            while (i.* < args.len and options.get(args[i.*]) == null) : (i.* += 1)
                try points.append(gpa, try self.pair(args[i.*]));
            if (kind == .rev) {
                if (points.items.len < 2)
                    return self.fail(
                        error.InvalidValue,
                        "revolve profile requires at least 2 (r, z) points",
                        .{},
                    );
                return curves.revolve(gpa, points.items, value.toCount(a), op_id) catch |err|
                    return profileError(self, err);
            }
            if (points.items.len < 3)
                return self.fail(
                    error.InvalidValue,
                    "extrude_2d requires at least 3 2D points",
                    .{},
                );
            if (!std.math.isFinite(a) or !std.math.isFinite(b) or @abs(b - a) <= 1e-9)
                return self.fail(
                    error.InvalidValue,
                    "extrude_2d requires |z1 - z0| > 0 (got z0={f}, z1={f})",
                    .{ d(a), d(b) },
                );
            const result = curves.extrude2d(gpa, points.items, &.{}, a, b, op_id);
            var mesh = result catch |err| switch (err) {
                error.InvalidPolygon, error.NonFinitePoint => return self.fail(
                    error.InvalidValue,
                    "extrude_2d requires non-degenerate 2D polygon with positive area",
                    .{},
                ),
                else => return profileError(self, err),
            };
            // The original tags caps by the given endpoints, not by height.
            if (a > b) {
                const bottom = mesh.findTag("bottom").?;
                const top = mesh.findTag("top").?;
                for (mesh.faces.items) |*face| for (face.tag_ids[0..face.tag_count]) |*tag| {
                    if (tag.* == bottom) tag.* = top else if (tag.* == top) tag.* = bottom;
                };
            }
            return mesh;
        },
        .arc => {
            const center = try self.vector(args);
            const rx = try self.numberArg(args[3]);
            const rz = try self.numberArg(args[4]);
            const start = try self.numberArg(args[5]);
            const end = try self.numberArg(args[6]);
            const r = try self.numberArg(args[7]);
            var segs: usize = 16;
            if (i.* < args.len and options.get(args[i.*]) == null) {
                segs = value.toCount(try self.numberArg(args[i.*]));
                i.* += 1;
            }
            if (!positive(r))
                return self.fail(error.InvalidValue, "arc_tube requires r > 0 (got {f})", .{d(r)});
            if (!std.math.isFinite(rx) or !std.math.isFinite(rz) or
                @max(@abs(rx), @abs(rz)) <= 1e-9)
                return self.fail(
                    error.InvalidValue,
                    "arc_tube requires non-zero rx or rz (got rx={f}, rz={f})",
                    .{ d(rx), d(rz) },
                );
            if (!std.math.isFinite(end - start) or @abs(end - start) <= 1e-6)
                return self.fail(
                    error.InvalidValue,
                    "arc_tube requires non-zero angular span",
                    .{},
                );
            return curves.arcTube(gpa, center, rx, rz, start, end, r, segs, op_id) catch |err|
                return profileError(self, err);
        },
        .tube => {
            const r = try self.numberArg(args[0]);
            i.* = 1;
            var points: std.ArrayList(Vec3) = .empty;
            defer points.deinit(gpa);
            while (i.* < args.len and options.get(args[i.*]) == null) : (i.* += 1)
                try points.append(gpa, try self.triple(args[i.*]));
            if (!positive(r))
                return self.fail(error.InvalidValue, "tube requires radius > 0 (got {f})", .{d(r)});
            if (points.items.len < 2)
                return self.fail(error.InvalidValue, "tube requires at least 2 path points", .{});
            if (points.items.len > 256)
                return self.fail(
                    error.LimitExceeded,
                    "tube path exceeds maximum of 256 points",
                    .{},
                );
            return curves.tube(gpa, points.items, r, 12, false, op_id) catch |err|
                return profileError(self, err);
        },
        else => unreachable,
    }
}

fn profileError(self: Line, err: modeling.profile_prims.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DuplicatePathPoint => self.fail(error.InvalidValue, "tube contains duplicate adjacent points", .{}),
        else => self.fail(error.InvalidValue, "{s}", .{@errorName(err)}),
    };
}
