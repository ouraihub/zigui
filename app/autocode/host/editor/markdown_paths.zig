//! Resolve a Markdown destination relative to its source, never the process directory.
const std = @import("std");
const project = @import("autocode_project");

pub const capacity = 4096;

/// The result borrows `out`. Decode before checking components; never allow root escape.
pub fn resolve(out: *[capacity]u8, base: ?[]const u8, dest: []const u8) ?[]const u8 {
    const path = dest[0 .. std.mem.indexOfAny(u8, dest, "?#") orelse dest.len];
    if (path.len == 0 or path.len > capacity or path[0] == '/') return null;
    var decoded: [capacity]u8 = undefined;
    const relative = std.Uri.percentDecodeBackwards(&decoded, path);
    for (relative) |ch| if (ch < ' ' or ch == 127) return null;
    if (std.mem.indexOfAny(u8, relative, "\\:\"<>|?*") != null) return null;
    var used: usize = 0;
    if (base) |file| {
        if (std.mem.lastIndexOfScalar(u8, file, '/')) |end| {
            if (end > capacity) return null;
            @memcpy(out[0..end], file[0..end]);
            used = end;
        }
    }
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return null;
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (used == 0) return null;
            used = std.mem.lastIndexOfScalar(u8, out[0..used], '/') orelse 0;
            continue;
        }
        if (used + @as(usize, @intFromBool(used != 0)) + part.len > capacity) return null;
        if (used != 0) {
            out[used] = '/';
            used += 1;
        }
        @memcpy(out[used..][0..part.len], part);
        used += part.len;
    }
    if (!project.editor_file.validRelative(out[0..used])) return null;
    return out[0..used];
}

/// One-based source links such as `file.zig#L42` or `#L42-L55`.
pub fn lineNumber(fragment: []const u8) ?usize {
    if (fragment.len < 2 or fragment[0] != 'L') return null;
    const end = std.mem.indexOf(u8, fragment, "-L") orelse fragment.len;
    if (end < 2) return null;
    for (fragment[1..end]) |ch| if (!std.ascii.isDigit(ch)) return null;
    const number = std.fmt.parseInt(usize, fragment[1..end], 10) catch return null;
    return if (number == 0) null else number - 1;
}

test "Markdown relative links resolve within the workspace after decoding" {
    const t = std.testing;
    var buf: [capacity]u8 = undefined;
    try t.expectEqualStrings("图片/a b.png", resolve(&buf, "docs/guide.md", "../图片/a%20b.png").?);
    try t.expectEqualStrings("docs/b.md", resolve(&buf, "docs/a.md", "./b.md#title").?);
    try t.expectEqualStrings("src/a.zig", resolve(&buf, null, "src/a.zig#L3").?);
    try t.expectEqual(@as(usize, 2), lineNumber("L3-L7").?);
    try t.expect(lineNumber("L0") == null);
    for ([_][]const u8{
        "../../x.png", "%2e%2e/%2e%2e/x", "//host/path", "file:///C:/a.png", "/root",
        "C:\\path",    "data:image/png",  "a%00b",       "\\\\host\\x",      "evil%3Astream",
        "CON.png",
    }) |path| try t.expect(resolve(&buf, "docs/a.md", path) == null);
}
