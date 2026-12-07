//! Forma-DSL is line-oriented and resolves names directly against the scene. In
//! particular, a boolean consumes its named operand, and rollback/undo must not
//! leave a Pipe variable shadowing a restored part. The caller stages the scene.
const std = @import("std");
const geom = @import("zigui_forma_mesh");
const modeling = @import("zigui_forma_modeling");
const scene_mod = @import("zigui_forma_scene");
const value = @import("value.zig");
const Allocator = std.mem.Allocator;
const Diagnostic = scene_mod.Diagnostic;
const Scene = scene_mod.Scene;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Error = value.Error;
const d = geom.decimal.display;
const eq = std.mem.eql;

/// Execute valid UTF-8 Compact on an already staged scene, one statement per line.
pub fn exec(gpa: Allocator, scene: *Scene, src: []const u8, diag: *Diagnostic) Error!void {
    var lines = std.mem.splitScalar(u8, src, '\n');
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(gpa);
    var line: Line = .{ .gpa = gpa, .scene = scene, .diag = diag, .number = 0 };
    var stmts: usize = 0;
    while (lines.next()) |raw| {
        line.number += 1;
        const stripped = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
        var words: Words = .{ .rest = stripped };
        var cmd = words.next() orelse continue;
        stmts += 1;
        if (scene.max_statements > 0 and stmts > scene.max_statements) {
            try diag.set(gpa, "script exceeds maximum statement limit ({d})", .{scene.max_statements});
            return error.LimitExceeded;
        }

        // Match the reference's comma rewrites after trimming trailing whitespace.
        const normalize = std.mem.find(u8, stripped, " ,") != null or std.mem.find(u8, stripped, ", ") != null;
        const squeezed = if (normalize) try std.mem.replaceOwned(u8, gpa, Words.trimEnd(stripped), " ,", ",") else null;
        defer if (squeezed) |s| gpa.free(s);
        const separated = if (squeezed) |s| try std.mem.replaceOwned(u8, gpa, s, ", ", " , ") else null;
        defer if (separated) |s| gpa.free(s);
        if (separated) |s| {
            words = .{ .rest = s };
            cmd = words.next().?;
        }
        tokens.clearRetainingCapacity();
        try tokens.append(gpa, cmd);
        while (words.next()) |word| try tokens.append(gpa, word);
        try line.statement(tokens.items);
    }
}

const Tokens = []const []const u8;

const Words = struct {
    rest: []const u8,

    fn next(self: *Words) ?[]const u8 {
        var start: usize = 0;
        while (start < self.rest.len) {
            const n = spaceLen(self.rest[start..]);
            if (n == 0) break;
            start += n;
        }
        var end = start;
        while (end < self.rest.len and spaceLen(self.rest[end..]) == 0) {
            end += std.unicode.utf8ByteSequenceLength(self.rest[end]) catch unreachable;
        }
        const word = self.rest[start..end];
        self.rest = self.rest[end..];
        return if (word.len > 0) word else null;
    }

    fn trimEnd(text: []const u8) []const u8 {
        var end = text.len;
        while (end > 0) {
            var i = end - 1;
            while (text[i] & 0xc0 == 0x80) i -= 1;
            if (spaceLen(text[i..end]) == 0) break;
            end = i;
        }
        return text[0..end];
    }

    fn spaceLen(bytes: []const u8) usize {
        if (bytes[0] < 0x80) return switch (bytes[0]) {
            '\t'...'\r', ' ' => 1,
            else => 0,
        };
        const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch unreachable;
        return switch (std.unicode.utf8Decode(bytes[0..n]) catch unreachable) {
            0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => n,
            else => 0,
        };
    }
};

fn literal(text: []const u8) ?f64 {
    // Zig accepts hex floats and underscores; Rust's f64 parser does not.
    if (text.len == 0) return null;
    const unsigned = if (text[0] == '+' or text[0] == '-') text[1..] else text;
    if (std.ascii.eqlIgnoreCase(unsigned, "nan")) return std.math.nan(f64);
    if (std.ascii.eqlIgnoreCase(unsigned, "inf") or std.ascii.eqlIgnoreCase(unsigned, "infinity"))
        return if (text[0] == '-') -std.math.inf(f64) else std.math.inf(f64);
    for (text) |c| switch (c) {
        '0'...'9', '+', '-', '.', 'e', 'E' => {},
        else => return null,
    };
    return std.fmt.parseFloat(f64, text) catch null;
}

fn positive(n: f64) bool {
    return std.math.isFinite(n) and n > 1e-9;
}

fn validScale(n: f64) bool {
    return positive(@abs(n));
}

fn alignZ(mesh: *Mesh, z: f64) void {
    const bb = mesh.aabb();
    if (bb.isValid()) mesh.translate(.init(0, 0, z - bb.min.z));
}

fn movePlaced(mesh: *Mesh, p: Vec3) void {
    if (p.lenSq() > 1e-12) mesh.translate(p);
}

fn firstChar(text: []const u8) []const u8 {
    return text[0 .. std.unicode.utf8ByteSequenceLength(text[0]) catch unreachable];
}

const Prim = enum { box, cyl, cone, sphere, torus, rev, arc, tube, ext2 };
const primitives = std.StaticStringMap(Prim).initComptime(.{
    .{ "box", .box },    .{ "cyl", .cyl },       .{ "cone", .cone }, .{ "sph", .sphere },
    .{ "sphere", .sphere }, .{ "tor", .torus }, .{ "torus", .torus }, .{ "rev", .rev },
    .{ "arc", .arc },   .{ "tube", .tube },     .{ "ext2", .ext2 },
});

const Option = enum { placement, z0, axis, rotate };
const options = std.StaticStringMap(Option).initComptime(.{
    .{ "@", .placement }, .{ "z0", .z0 }, .{ "ax", .axis }, .{ "rot", .rotate },
});

fn isAxis(text: []const u8) bool {
    return text.len == 1 and std.mem.findScalar(u8, "xyzXYZ", text[0]) != null;
}

const Primitive = struct {
    mesh: Mesh,
    placements: std.ArrayList(Vec3) = .empty,

    fn deinit(self: *Primitive, gpa: Allocator) void {
        self.mesh.deinit(gpa);
        self.placements.deinit(gpa);
    }

    fn points(self: *const Primitive) []const Vec3 {
        return if (self.placements.items.len == 0) &.{Vec3.zero} else self.placements.items;
    }
};

const Command = enum { new, add, sub, int, bev, shl, ext, ins, subdiv, mov, rot, scl, z0, mir, del, ckpt, rb, undo };
const commands = std.StaticStringMap(Command).initComptime(blk: {
    const names = @typeInfo(Command).@"enum".field_names;
    var entries: [names.len]struct { []const u8, Command } = undefined;
    for (names, &entries) |name, *entry| entry.* = .{ name, @field(Command, name) };
    break :blk entries;
});

const Line = struct {
    gpa: Allocator,
    scene: *Scene,
    diag: *Diagnostic,
    number: usize,

    fn fail(self: Line, err: Error, comptime fmt: []const u8, args: anytype) Error {
        try self.diag.set(self.gpa, "line {d}: " ++ fmt, .{self.number} ++ args);
        return err;
    }

    fn sceneError(self: Line, err: Error) Error {
        if (err == error.OutOfMemory) return err;
        return self.fail(err, "{s}", .{self.diag.message});
    }

    fn opError(self: Line, err: Error) Error {
        if (err == error.OutOfMemory) return err;
        return self.fail(err, "operation failed: {s}", .{@errorName(err)});
    }

    fn numberArg(self: Line, text: []const u8) Error!f64 {
        if (literal(text)) |v| return v;
        for ([_]u8{ '/', '*' }) |op| {
            const i = std.mem.findScalar(u8, text, op) orelse continue;
            const lhs = literal(text[0..i]) orelse continue;
            const rhs = literal(text[i + 1 ..]) orelse continue;
            return if (op == '/') lhs / rhs else lhs * rhs;
        }
        return self.fail(error.Syntax, "expected number, got '{s}'", .{text});
    }

    fn vector(self: Line, tokens: Tokens) Error!Vec3 {
        return .init(try self.numberArg(tokens[0]), try self.numberArg(tokens[1]), try self.numberArg(tokens[2]));
    }

    fn pair(self: Line, text: []const u8) Error![2]f64 {
        const i = std.mem.findScalar(u8, text, ',') orelse
            return self.fail(error.Syntax, "expected 'r,z' pair, got '{s}'", .{text});
        return .{ try self.numberArg(text[0..i]), try self.numberArg(text[i + 1 ..]) };
    }

    fn triple(self: Line, text: []const u8) Error!Vec3 {
        var iter = std.mem.splitScalar(u8, text, ',');
        var parts: [3][]const u8 = undefined;
        const err_fmt = "expected 'x,y,z' triple, got '{s}'";
        for (&parts) |*component| component.* = iter.next() orelse return self.fail(error.Syntax, err_fmt, .{text});
        if (iter.next() != null) return self.fail(error.Syntax, err_fmt, .{text});
        return self.vector(&parts);
    }

    fn part(self: Line, name: []const u8) Error!*const Mesh {
        if (self.scene.getPart(name)) |mesh| return mesh;
        // removePart uses the scene's canonical unknown-part diagnostic and does
        // not modify anything when getPart found no match.
        self.scene.removePart(self.gpa, name, self.diag) catch |err| return self.sceneError(err);
        unreachable;
    }

    fn setPart(self: Line, name: []const u8, mesh: *const Mesh) Error!void {
        self.scene.setPart(self.gpa, name, mesh, self.diag) catch |err| return self.sceneError(err);
    }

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

    fn primitive(self: Line, kind: Prim, args: Tokens) Error!Primitive {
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
                    return self.fail(error.InvalidValue, "box requires positive dimensions (sx={f}, sy={f}, sz={f})", .{ d(n.x), d(n.y), d(n.z) });
                break :blk prim.box(gpa, n.x, n.y, n.z, op_id);
            },
            .cyl, .cone, .sphere => blk: {
                const r = try self.numberArg(args[0]);
                const r1 = if (kind == .cone) try self.numberArg(args[1]) else 0;
                const h = if (kind == .sphere) 0 else try self.numberArg(args[required - 1]);
                switch (kind) {
                    .cyl => if (!positive(r) or !positive(h))
                        return self.fail(error.InvalidValue, "cyl requires positive radius and height (r={f}, h={f})", .{ d(r), d(h) }),
                    .cone => if (!positive(h) or !std.math.isFinite(r) or !std.math.isFinite(r1) or r < 0 or r1 < 0 or @max(r, r1) <= 1e-9)
                        return self.fail(error.InvalidValue, "cone requires positive height and at least one positive radius", .{}),
                    .sphere => if (!positive(r))
                        return self.fail(error.InvalidValue, "sphere requires positive radius (r={f})", .{d(r)}),
                    else => unreachable,
                }
                var segs: usize = 32;
                if (i < args.len and options.get(args[i]) == null and (kind == .sphere or !isAxis(args[i]))) {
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
                    return self.fail(error.InvalidValue, "torus requires positive major and minor radii", .{});
                break :blk prim.torus(gpa, r, minor, 32, 16, op_id);
            },
            else => try self.profile(kind, args, &i, op_id),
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
                    if (args.len - i < 3) return self.fail(error.Argument, "rot requires rx ry rz", .{});
                    rot = try self.vector(args[i..]);
                    i += 3;
                },
                .z0 => {
                    if (i == args.len) return self.fail(error.Argument, "z0 requires value", .{});
                    z0 = try self.numberArg(args[i]);
                    i += 1;
                },
                .placement => {
                    try self.readPlacements(args[i..], &out.placements);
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

    fn profile(self: Line, kind: Prim, args: Tokens, i: *usize, op_id: u32) Error!Mesh {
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
                    if (points.items.len < 2) return self.fail(error.InvalidValue, "revolve profile requires at least 2 (r, z) points", .{});
                    return curves.revolve(gpa, points.items, value.toCount(a), op_id) catch |err| return self.profileError(err);
                }
                if (points.items.len < 3) return self.fail(error.InvalidValue, "extrude_2d requires at least 3 2D points", .{});
                if (!std.math.isFinite(a) or !std.math.isFinite(b) or @abs(b - a) <= 1e-9)
                    return self.fail(error.InvalidValue, "extrude_2d requires |z1 - z0| > 0 (got z0={f}, z1={f})", .{ d(a), d(b) });
                var mesh = curves.extrude2d(gpa, points.items, &.{}, a, b, op_id) catch |err| return switch (err) {
                    error.InvalidPolygon, error.NonFinitePoint => self.fail(error.InvalidValue, "extrude_2d requires non-degenerate 2D polygon with positive area", .{}),
                    else => self.profileError(err),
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
                if (!positive(r)) return self.fail(error.InvalidValue, "arc_tube requires r > 0 (got {f})", .{d(r)});
                if (!std.math.isFinite(rx) or !std.math.isFinite(rz) or @max(@abs(rx), @abs(rz)) <= 1e-9)
                    return self.fail(error.InvalidValue, "arc_tube requires non-zero rx or rz (got rx={f}, rz={f})", .{ d(rx), d(rz) });
                if (!std.math.isFinite(end - start) or @abs(end - start) <= 1e-6)
                    return self.fail(error.InvalidValue, "arc_tube requires non-zero angular span", .{});
                return curves.arcTube(gpa, center, rx, rz, start, end, r, segs, op_id) catch |err| return self.profileError(err);
            },
            .tube => {
                const r = try self.numberArg(args[0]);
                i.* = 1;
                var points: std.ArrayList(Vec3) = .empty;
                defer points.deinit(gpa);
                while (i.* < args.len and options.get(args[i.*]) == null) : (i.* += 1)
                    try points.append(gpa, try self.triple(args[i.*]));
                if (!positive(r)) return self.fail(error.InvalidValue, "tube requires radius > 0 (got {f})", .{d(r)});
                if (points.items.len < 2) return self.fail(error.InvalidValue, "tube requires at least 2 path points", .{});
                if (points.items.len > 256) return self.fail(error.LimitExceeded, "tube path exceeds maximum of 256 points", .{});
                return curves.tube(gpa, points.items, r, 12, false, op_id) catch |err| return self.profileError(err);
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

    fn create(self: Line, name: []const u8, kind: Prim, args: Tokens) Error!void {
        var prim = try self.primitive(kind, args);
        defer prim.deinit(self.gpa);
        movePlaced(&prim.mesh, prim.points()[0]);
        try self.setPart(name, &prim.mesh);
    }

    // The reference tags faces originating from overlapping named tools. A
    // placement-built operand has no scene name and gets no such tag.
    fn boolean(self: Line, a: *const Mesh, b: *const Mesh, kind: modeling.boolean.Kind, name: ?[]const u8) Error!Mesh {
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
            return modeling.boolean.apply(gpa, a, &tagged, kind, op_id) catch |err| return self.opError(err);
        }
        return modeling.boolean.apply(gpa, a, b, kind, op_id) catch |err| return self.opError(err);
    }

    fn booleanStmt(self: Line, cmd: Command, target: []const u8, args: Tokens) Error!void {
        const kind: modeling.boolean.Kind = switch (cmd) {
            .add => .add,
            .sub => .cut,
            .int => .intersect,
            else => unreachable,
        };
        const gpa = self.gpa;
        if (primitives.get(args[0])) |p| {
            var prim = try self.primitive(p, args[1..]);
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
                const next = try self.boolean(if (j == 0) base else &acc, operand, kind, null);
                acc.deinit(gpa);
                acc = next;
            }
            return self.setPart(target, &acc);
        }
        const other = args[0];
        const a = try self.part(target);
        const b = try self.part(other);
        var result = try self.boolean(a, b, kind, other);
        defer result.deinit(gpa);
        try self.setPart(target, &result);
        if (!eq(u8, target, other)) self.scene.removePart(gpa, other, self.diag) catch |err| return self.sceneError(err);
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
            return self.fail(error.OpFailed, "operation failed: bevel: edge selector matched 0 edges", .{});
        var result = modeling.bevel.applyWithSharpAngle(self.gpa, mesh, selection.kind, width, segs, op_id, @max(0, selection.angle)) catch |err| switch (err) {
            error.NoMatchingEdges => return self.fail(error.OpFailed, "operation failed: bevel: edge selector matched 0 edges", .{}),
            else => return self.opError(err),
        };
        defer result.deinit(self.gpa);
        try self.setPart(target, &result);
    }

    fn modify(self: Line, cmd: Command, target: []const u8, args: Tokens) Error!void {
        const gpa = self.gpa;
        switch (cmd) {
            .bev => return self.bevel(target, args),
            .shl => {
                const thickness = try self.numberArg(args[0]);
                const open = args.len < 2 or !eq(u8, args[1], "closed");
                const mesh = try self.part(target);
                if (!positive(thickness)) return self.fail(error.OpFailed, "operation failed: shell thickness must be positive", .{});
                var result = modeling.shell.apply(gpa, mesh, thickness, open, self.scene.nextOp()) catch |err| return self.opError(err);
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
                        .value = literal(args[0][2..]) orelse return self.fail(error.InvalidValue, "invalid float literal", .{}),
                    } }
                else
                    features.Selector.parse(args[0]) catch return self.fail(error.InvalidValue, "invalid float literal", .{});
                const amount = try self.numberArg(args[1]);
                const depth = if (cmd == .ins and args.len > 2) try self.numberArg(args[2]) else 0;
                const mesh = try self.part(target);
                const op_id = self.scene.nextOp();
                var result = (if (cmd == .ext)
                    features.extrude(gpa, mesh, selector, amount, null, op_id)
                else
                    features.inset(gpa, mesh, selector, amount, depth, op_id)) catch |err| switch (err) {
                    error.NoSelectedFaces => return self.fail(error.OpFailed, "operation failed: {s}: face selector matched 0 faces", .{if (cmd == .ext) "extrude" else "inset"}),
                    error.ZeroExtrusionNormal => return self.fail(error.OpFailed, "operation failed: extrude: selected faces have zero average normal", .{}),
                    else => |e| return self.opError(e),
                };
                defer result.deinit(gpa);
                return self.setPart(target, &result);
            },
            .subdiv => {
                const levels = value.toCount(try self.numberArg(args[0]));
                const mesh = try self.part(target);
                var result = modeling.face_features.subdiv(gpa, mesh, levels, null, self.scene.nextOp()) catch |err| switch (err) {
                    error.NoSelectedFaces, error.ZeroExtrusionNormal => return self.fail(error.OpFailed, "operation failed: {s}", .{@errorName(err)}),
                    else => |e| return self.opError(e),
                };
                defer result.deinit(gpa);
                return self.setPart(target, &result);
            },
            .mov, .rot, .scl => {
                const n = try self.vector(args);
                if (cmd == .scl and (!validScale(n.x) or !validScale(n.y) or !validScale(n.z)))
                    return self.fail(error.OpFailed, "operation failed: scale requires non-zero finite axes (sx={f}, sy={f}, sz={f})", .{ d(n.x), d(n.y), d(n.z) });
                var mesh = try (try self.part(target)).clone(gpa);
                defer mesh.deinit(gpa);
                switch (cmd) {
                    .mov => movePlaced(&mesh, n),
                    .rot => if (n.lenSq() > 1e-12) mesh.rotateDeg(n.x, n.y, n.z),
                    .scl => if (@max(@abs(n.x - 1), @abs(n.y - 1), @abs(n.z - 1)) > 1e-12) mesh.scaleBy(n),
                    else => unreachable,
                }
                return self.setPart(target, &mesh);
            },
            .z0 => {
                const z = try self.numberArg(args[0]);
                var mesh = try (try self.part(target)).clone(gpa);
                defer mesh.deinit(gpa);
                alignZ(&mesh, z);
                return self.setPart(target, &mesh);
            },
            .mir => {
                const mesh = try self.part(target);
                const axis = firstChar(args[0]);
                const scale: Vec3 = switch (std.ascii.toLower(axis[0])) {
                    'x' => .init(-1, 1, 1),
                    'y' => .init(1, -1, 1),
                    'z' => .init(1, 1, -1),
                    else => return self.fail(error.OpFailed, "operation failed: invalid mirror axis '{s}' (use x, y, z)", .{axis}),
                };
                var reflected = try mesh.clone(gpa);
                defer reflected.deinit(gpa);
                reflected.scaleBy(scale);
                var result = try self.boolean(mesh, &reflected, .add, "mirror");
                defer result.deinit(gpa);
                return self.setPart(target, &result);
            },
            else => unreachable,
        }
    }

    fn statement(self: Line, tokens: Tokens) Error!void {
        const cmd = commands.get(tokens[0]) orelse {
            const kind = primitives.get(tokens[0]) orelse
                return self.fail(error.Unknown, "unknown command '{s}'", .{tokens[0]});
            if (tokens.len < 2) return self.fail(error.Argument, "{s} requires ID ...", .{tokens[0]});
            return self.create(tokens[1], kind, tokens[2..]);
        };
        const spec: struct { usize, []const u8 } = switch (cmd) {
            .new => .{ 3, "ID prim..." },
            .add, .sub, .int => .{ 3, "TARGET (PART | prim...)" },
            .bev => .{ 4, "ID edge_sel width [segs]" },
            .shl => .{ 3, "ID thickness [open|closed]" },
            .ext => .{ 4, "ID face_sel dist" },
            .ins => .{ 4, "ID face_sel amt [depth]" },
            .subdiv => .{ 3, "ID levels" },
            .mov => .{ 5, "ID dx dy dz" },
            .rot => .{ 5, "ID rx ry rz" },
            .scl => .{ 5, "ID sx sy sz" },
            .z0 => .{ 3, "ID z" },
            .mir => .{ 3, "ID x|y|z" },
            .del => .{ 2, "ID" },
            .ckpt, .rb => .{ 2, "TAG" },
            .undo => .{ 1, "" },
        };
        const min, const signature = spec;
        if (tokens.len < min) return self.fail(error.Argument, "{s} requires {s}", .{ @tagName(cmd), signature });
        if (cmd == .undo) return self.scene.undo(self.gpa, self.diag) catch |err| return self.sceneError(err);
        const name = tokens[1];
        switch (cmd) {
            .new => return self.create(name, primitives.get(tokens[2]) orelse
                return self.fail(error.Unknown, "unknown primitive '{s}'", .{tokens[2]}), tokens[3..]),
            .add, .sub, .int => return self.booleanStmt(cmd, name, tokens[2..]),
            .del => return self.scene.removePart(self.gpa, name, self.diag) catch |err| return self.sceneError(err),
            .ckpt => return self.scene.checkpoint(self.gpa, name),
            .rb => return self.scene.rollback(self.gpa, name, self.diag) catch |err| return self.sceneError(err),
            else => return self.modify(cmd, name, tokens[2..]),
        }
    }
};

test {
    _ = @import("compact_test.zig");
}
