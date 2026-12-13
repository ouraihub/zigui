//! Borrowed evaluation context for one physical line of valid UTF-8 Compact.
//! Token and argument readers report errors against that line and its staged scene.

const std = @import("std");
const geom = @import("zigui_forma_mesh");
const scene_mod = @import("zigui_forma_scene");
const value = @import("value.zig");

const Allocator = std.mem.Allocator;
const Diagnostic = scene_mod.Diagnostic;
const Scene = scene_mod.Scene;
const Mesh = geom.Mesh;
const Vec3 = geom.Vec3;
const Error = value.Error;
const Line = @This();

gpa: Allocator,
scene: *Scene,
diag: *Diagnostic,
number: usize,

/// Commands with explicit signatures, distinct from primitive shorthand.
pub const Command = enum {
    new,
    add,
    sub,
    int,
    bev,
    shl,
    ext,
    ins,
    subdiv,
    mov,
    rot,
    scl,
    z0,
    mir,
    del,
    ckpt,
    rb,
    undo,
};

/// Views into the original line or its temporary comma-normalized buffer.
pub const Tokens = []const []const u8;

/// Whitespace-delimited words borrowing the validated line.
pub const Words = struct {
    rest: []const u8,

    /// Consume one word, skipping Unicode whitespace.
    pub fn next(self: *Words) ?[]const u8 {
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

    /// Borrow the prefix before any trailing whitespace.
    pub fn trimEnd(text: []const u8) []const u8 {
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

/// Parse a single Compact float, without arithmetic.
pub fn literal(text: []const u8) ?f64 {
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

/// Check the finite lower bound used for dimensions and thickness.
pub fn positive(n: f64) bool {
    return std.math.isFinite(n) and n > 1e-9;
}

/// Attach the line number and return the original error unless allocation fails.
pub fn fail(self: Line, err: Error, comptime fmt: []const u8, args: anytype) Error {
    try self.diag.set(self.gpa, "line {d}: " ++ fmt, .{self.number} ++ args);
    return err;
}

/// Add line context to a scene diagnostic, preserving allocation failures.
pub fn sceneError(self: Line, err: Error) Error {
    if (err == error.OutOfMemory) return err;
    return self.fail(err, "{s}", .{self.diag.message});
}

/// Report a modeling failure, preserving allocation failures.
pub fn opError(self: Line, err: Error) Error {
    if (err == error.OutOfMemory) return err;
    return self.fail(err, "operation failed: {s}", .{@errorName(err)});
}

/// Read a literal or one product or quotient of literals.
pub fn numberArg(self: Line, text: []const u8) Error!f64 {
    if (literal(text)) |v| return v;
    for ([_]u8{ '/', '*' }) |op| {
        const i = std.mem.findScalar(u8, text, op) orelse continue;
        const lhs = literal(text[0..i]) orelse continue;
        const rhs = literal(text[i + 1 ..]) orelse continue;
        return if (op == '/') lhs / rhs else lhs * rhs;
    }
    return self.fail(error.Syntax, "expected number, got '{s}'", .{text});
}

/// Read the first three arguments after arity validation.
pub fn vector(self: Line, tokens: Tokens) Error!Vec3 {
    return .init(
        try self.numberArg(tokens[0]),
        try self.numberArg(tokens[1]),
        try self.numberArg(tokens[2]),
    );
}

/// Parse a comma-separated profile point.
pub fn pair(self: Line, text: []const u8) Error![2]f64 {
    const i = std.mem.findScalar(u8, text, ',') orelse
        return self.fail(error.Syntax, "expected 'r,z' pair, got '{s}'", .{text});
    return .{ try self.numberArg(text[0..i]), try self.numberArg(text[i + 1 ..]) };
}

/// Parse a comma-separated path point.
pub fn triple(self: Line, text: []const u8) Error!Vec3 {
    var iter = std.mem.splitScalar(u8, text, ',');
    var parts: [3][]const u8 = undefined;
    const err_fmt = "expected 'x,y,z' triple, got '{s}'";
    for (&parts) |*component|
        component.* = iter.next() orelse return self.fail(error.Syntax, err_fmt, .{text});
    if (iter.next() != null) return self.fail(error.Syntax, err_fmt, .{text});
    return self.vector(&parts);
}

/// Borrow a part until the next scene mutation, reporting missing names.
pub fn part(self: Line, name: []const u8) Error!*const Mesh {
    if (self.scene.getPart(name)) |mesh| return mesh;
    // removePart uses the scene's canonical unknown-part diagnostic and does
    // not modify anything when getPart found no match.
    self.scene.removePart(self.gpa, name, self.diag) catch |err| return self.sceneError(err);
    unreachable;
}

/// Copy the result into the staged scene with its normal validation.
pub fn setPart(self: Line, name: []const u8, mesh: *const Mesh) Error!void {
    self.scene.setPart(self.gpa, name, mesh, self.diag) catch |err| return self.sceneError(err);
}
