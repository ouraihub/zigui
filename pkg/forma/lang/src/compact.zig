//! Forma-DSL is line-oriented and resolves names directly against the scene. In
//! particular, a boolean consumes its named operand, and rollback/undo must not
//! leave a Pipe variable shadowing a restored part. The caller stages the scene.

const std = @import("std");
const scene_mod = @import("zigui_forma_scene");
const value = @import("value.zig");
const Line = @import("CompactLine.zig");
const primitives = @import("compact_primitives.zig");
const operations = @import("compact_operations.zig");

const Allocator = std.mem.Allocator;
const Diagnostic = scene_mod.Diagnostic;
const Scene = scene_mod.Scene;
const Error = value.Error;
const Tokens = Line.Tokens;
const Words = Line.Words;
const Command = Line.Command;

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
            try diag.set(gpa, "script exceeds maximum statement limit ({d})", .{
                scene.max_statements,
            });
            return error.LimitExceeded;
        }

        // Match the reference's comma rewrites after trimming trailing whitespace.
        const normalize = std.mem.find(u8, stripped, " ,") != null or
            std.mem.find(u8, stripped, ", ") != null;
        const squeezed = if (normalize)
            try std.mem.replaceOwned(u8, gpa, Words.trimEnd(stripped), " ,", ",")
        else
            null;
        defer if (squeezed) |s| gpa.free(s);
        const separated = if (squeezed) |s|
            try std.mem.replaceOwned(u8, gpa, s, ", ", " , ")
        else
            null;
        defer if (separated) |s| gpa.free(s);
        if (separated) |s| {
            words = .{ .rest = s };
            cmd = words.next().?;
        }
        tokens.clearRetainingCapacity();
        try tokens.append(gpa, cmd);
        while (words.next()) |word| try tokens.append(gpa, word);
        try statement(line, tokens.items);
    }
}

const commands = std.StaticStringMap(Command).initComptime(blk: {
    const names = @typeInfo(Command).@"enum".field_names;
    var entries: [names.len]struct { []const u8, Command } = undefined;
    for (names, &entries) |name, *entry| entry.* = .{ name, @field(Command, name) };
    break :blk entries;
});

fn create(self: Line, name: []const u8, kind: primitives.Kind, args: Tokens) Error!void {
    var prim = try primitives.build(self, kind, args);
    defer prim.deinit(self.gpa);
    primitives.movePlaced(&prim.mesh, prim.points()[0]);
    try self.setPart(name, &prim.mesh);
}

fn statement(self: Line, tokens: Tokens) Error!void {
    const cmd = commands.get(tokens[0]) orelse {
        const kind = primitives.kinds.get(tokens[0]) orelse
            return self.fail(error.Unknown, "unknown command '{s}'", .{tokens[0]});
        if (tokens.len < 2) return self.fail(error.Argument, "{s} requires ID ...", .{tokens[0]});
        return create(self, tokens[1], kind, tokens[2..]);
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
    if (tokens.len < min)
        return self.fail(error.Argument, "{s} requires {s}", .{ @tagName(cmd), signature });
    if (cmd == .undo)
        return self.scene.undo(self.gpa, self.diag) catch |err| return self.sceneError(err);
    const name = tokens[1];
    switch (cmd) {
        .new => {
            const kind = primitives.kinds.get(tokens[2]) orelse
                return self.fail(error.Unknown, "unknown primitive '{s}'", .{tokens[2]});
            return create(self, name, kind, tokens[3..]);
        },
        .add, .sub, .int => return operations.booleanStmt(self, cmd, name, tokens[2..]),
        .del => return self.scene.removePart(self.gpa, name, self.diag) catch |err|
            return self.sceneError(err),
        .ckpt => return self.scene.checkpoint(self.gpa, name),
        .rb => return self.scene.rollback(self.gpa, name, self.diag) catch |err|
            return self.sceneError(err),
        else => return operations.modify(self, cmd, name, tokens[2..]),
    }
}

test {
    _ = @import("compact_test.zig");
}
