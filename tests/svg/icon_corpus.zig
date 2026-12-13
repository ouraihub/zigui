//! Render every SVG in one flat icon corpus, failing on missing or unreadable inputs.
const std = @import("std");
const svg = @import("zigui_svg");
const t = std.testing;

/// The caller selects the corpus and minimum expected coverage, not individual files.
pub fn check(path: []const u8, minimum: usize) !void {
    var dir = try std.Io.Dir.cwd().openDir(t.io, path, .{ .iterate = true });
    defer dir.close(t.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(t.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".svg")) continue;
        errdefer std.debug.print("SVG render failed: {s}\n", .{entry.name});
        try t.expect(entry.kind == .file);
        const limit = std.Io.Limit.limited(svg.max_source_bytes);
        const bytes = try dir.readFileAlloc(t.io, entry.name, t.allocator, limit);
        defer t.allocator.free(bytes);
        const image = try svg.render(t.allocator, bytes, 32, 32, svg.Color.black);
        defer image.deinit(t.allocator);
        for (image.pixels) |px| {
            if (px >> 24 != 0) break;
        } else return error.BlankIcon;
        count += 1;
    }
    try t.expect(count >= minimum);
}
