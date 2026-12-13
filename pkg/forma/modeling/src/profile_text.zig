//! Extruded strokes for CAD labels.

const std = @import("std");
const mesh = @import("zigui_forma_mesh");
const Mesh = mesh.Mesh;
const Allocator = std.mem.Allocator;
const types = @import("profile_types.zig");
const Point = types.Point;
const Error = types.Error;
const finite = std.math.isFinite;
const float = types.float;

// Reference 5 x 7 CAD label font, read left-to-right from the high bit of each row.
const glyphs = [_][7]u5{
    .{ 14, 17, 17, 31, 17, 17, 17 }, // A
    .{ 30, 17, 17, 30, 17, 17, 30 },
    .{ 15, 16, 16, 16, 16, 16, 15 },
    .{ 30, 17, 17, 17, 17, 17, 30 },
    .{ 31, 16, 16, 30, 16, 16, 31 },
    .{ 31, 16, 16, 30, 16, 16, 16 },
    .{ 15, 16, 16, 23, 17, 17, 14 },
    .{ 17, 17, 17, 31, 17, 17, 17 },
    .{ 31, 4, 4, 4, 4, 4, 31 },
    .{ 7, 2, 2, 2, 18, 18, 12 },
    .{ 17, 18, 20, 24, 20, 18, 17 },
    .{ 16, 16, 16, 16, 16, 16, 31 },
    .{ 17, 27, 21, 21, 17, 17, 17 },
    .{ 17, 25, 21, 19, 17, 17, 17 },
    .{ 14, 17, 17, 17, 17, 17, 14 },
    .{ 30, 17, 17, 30, 16, 16, 16 },
    .{ 14, 17, 17, 17, 21, 18, 13 },
    .{ 30, 17, 17, 30, 20, 18, 17 },
    .{ 15, 16, 16, 14, 1, 1, 30 },
    .{ 31, 4, 4, 4, 4, 4, 4 },
    .{ 17, 17, 17, 17, 17, 17, 14 },
    .{ 17, 17, 17, 17, 17, 10, 4 },
    .{ 17, 17, 17, 21, 21, 27, 17 },
    .{ 17, 17, 10, 4, 10, 17, 17 },
    .{ 17, 17, 10, 4, 4, 4, 4 },
    .{ 31, 1, 2, 4, 8, 16, 31 },
    .{ 14, 17, 19, 21, 25, 17, 14 }, // 0
    .{ 4, 12, 4, 4, 4, 4, 14 },
    .{ 14, 17, 1, 6, 8, 16, 31 },
    .{ 30, 1, 1, 14, 1, 1, 30 },
    .{ 18, 18, 18, 31, 2, 2, 2 },
    .{ 31, 16, 16, 30, 1, 1, 30 },
    .{ 14, 16, 30, 17, 17, 17, 14 },
    .{ 31, 1, 2, 4, 8, 8, 8 },
    .{ 14, 17, 17, 14, 17, 17, 14 },
    .{ 14, 17, 17, 15, 1, 1, 14 },
};

fn glyph(ch: u21) [7]u5 {
    return switch (ch) {
        'A'...'Z' => glyphs[ch - 'A'],
        'a'...'z' => glyphs[ch - 'a'],
        '0'...'9' => glyphs[26 + ch - '0'],
        '-' => .{ 0, 0, 0, 31, 0, 0, 0 },
        '.' => .{ 0, 0, 0, 0, 0, 12, 12 },
        '_' => .{ 0, 0, 0, 0, 0, 0, 31 },
        ':' => .{ 0, 4, 4, 0, 4, 4, 0 },
        else => @splat(0),
    };
}

/// Extrude block glyphs centered on the label grid in XY and resting at Z = 0.
pub fn text3d(gpa: Allocator, text: []const u8, height: f64, depth: f64, op_id: u32) Error!Mesh {
    if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return error.EmptyText;
    if (!finite(height) or !finite(depth) or height <= 1e-5 or depth <= 1e-5)
        return error.InvalidDimension;
    const utf8 = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    const count = std.unicode.utf8CountCodepoints(text) catch unreachable;
    if (count > 64) return error.TextTooLong;
    const cell = height / 7;
    const width = cell * (6 * float(count) - 1);
    if (!finite(width)) return error.InvalidDimension;
    const gap = cell * 0.04;
    var m: Mesh = .empty;
    errdefer m.deinit(gpa);
    const tag = try m.internTag(gpa, "text");
    var chars = utf8.iterator();
    var i: usize = 0;
    while (chars.nextCodepoint()) |ch| : (i += 1) {
        const x = (6 * float(i) - (6 * float(count) - 1) * 0.5) * cell;
        for (glyph(ch), 0..) |bits, row| {
            const cy = (3 - float(row)) * cell;
            var col: usize = 0;
            while (col < 5) {
                if ((bits >> @intCast(4 - col)) & 1 == 0) {
                    col += 1;
                    continue;
                }
                const start = col;
                while (col < 5 and (bits >> @intCast(4 - col)) & 1 != 0) : (col += 1) {}
                // Separate neighboring rows by a small gap so disconnected strokes never touch.
                const x0 = x + float(start) * cell + gap * 0.5;
                const x1 = x + float(col) * cell - gap * 0.5;
                const y0 = cy - (cell - gap) * 0.5;
                const y1 = cy + (cell - gap) * 0.5;
                const base: u32 = @intCast(m.verts.items.len);
                for ([_]f64{ 0, depth }) |z| {
                    for ([_]Point{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } }) |p|
                        _ = try m.addVert(gpa, .init(p[0], p[1], z));
                }
                for ([_][4]u32{
                    .{ 4, 5, 6, 7 },
                    .{ 0, 3, 2, 1 },
                    .{ 0, 1, 5, 4 },
                    .{ 2, 3, 7, 6 },
                    .{ 3, 0, 4, 7 },
                    .{ 1, 2, 6, 5 },
                }) |f| {
                    _ = try m.addFace(gpa, &.{
                        base + f[0],
                        base + f[1],
                        base + f[2],
                        base + f[3],
                    }, op_id, tag);
                }
            }
        }
    }
    if (m.faces.items.len == 0) return error.NoVisibleGlyphs;
    return m;
}
