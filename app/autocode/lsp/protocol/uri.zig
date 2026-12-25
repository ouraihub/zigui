//! File URI boundary for the Windows workbench. Definition results may navigate only to
//! non-link local files inside the worktree; the project worker checks the path again.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Error = Allocator.Error || error{InvalidFileUri};

pub fn fromPath(gpa: Allocator, path: []const u8) Error![]u8 {
    const raw = localPath(path) orelse return error.InvalidFileUri;
    const normalized = try gpa.dupe(u8, raw);
    defer gpa.free(normalized);
    for (normalized) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };
    const component: std.Uri.Component = .{ .raw = normalized };
    return std.fmt.allocPrint(gpa, "file:///{f}", .{std.fmt.alt(component, .formatPath)});
}

pub fn localPath(path: []const u8) ?[]const u8 {
    const raw = if (std.mem.startsWith(u8, path, "\\\\?\\")) path[4..] else path;
    if (raw.len < 3 or !std.ascii.isAlphabetic(raw[0]) or raw[1] != ':' or
        !separator(raw[2]) or std.mem.indexOfScalar(u8, raw, 0) != null) return null;
    return raw;
}

/// Returns a slice in `storage` with the worktree-relative spelling, or null.
pub fn relative(root: []const u8, uri: []const u8, storage: []u8) ?[]const u8 {
    const prefix = "file:///";
    if (!std.ascii.startsWithIgnoreCase(uri, prefix)) return null;
    const encoded = uri[prefix.len..];
    if (encoded.len > storage.len or std.mem.indexOfAny(u8, encoded, "?#\\") != null) return null;
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        if (encoded[i] != '%') continue;
        if (encoded.len - i < 3) return null;
        const byte = std.fmt.parseInt(u8, encoded[i + 1 ..][0..2], 16) catch return null;
        if (separator(byte) or byte == 0) return null;
        i += 2;
    }
    const decoded = std.Uri.percentDecodeBackwards(storage, encoded);
    _ = localPath(decoded) orelse return null;
    const base = localPath(root) orelse return null;
    const trimmed = std.mem.trimEnd(u8, base, "/\\");
    if (!within(trimmed, decoded) or decoded.len <= trimmed.len + 1) return null;
    const path = decoded[trimmed.len + 1 ..];
    if (!std.unicode.utf8ValidateSlice(path)) return null;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[part.len - 1] == '.' or part[part.len - 1] == ' ' or
            std.mem.indexOfAny(u8, part, ":\\") != null) return null;
        for (part) |byte| if (byte < 32 or byte == 127) return null;
    }
    return path;
}

pub fn within(root: []const u8, target: []const u8) bool {
    const a = localPath(root) orelse return false;
    const b = localPath(target) orelse return false;
    const trimmed = std.mem.trimEnd(u8, a, "/\\");
    if (trimmed.len > b.len) return false;
    for (trimmed, b[0..trimmed.len]) |x, y| {
        if (!(separator(x) and separator(y)) and std.ascii.toLower(x) != std.ascii.toLower(y))
            return false;
    }
    return b.len == trimmed.len or separator(b[trimmed.len]);
}

fn separator(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

test "definition URIs cannot escape the worktree" {
    const t = std.testing;
    const root = "C:\\Code\\zig app";
    const uri = try fromPath(t.allocator, root ++ "\\src\\café.zig");
    defer t.allocator.free(uri);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    try t.expectEqualStrings("src/café.zig", relative(root, uri, &storage).?);
    for ([_][]const u8{
        "file:///C:/Code/zig%20app2/a.zig",
        "file:///C:/Code/zig%20app/%2e%2e/a.zig",
        "file:///C:/Code/zig%20app/nested%2Fa.zig",
        "file:///C:/Code/zig%20app/a.zig%3Astream",
        "file://server/Code/zig%20app/a.zig",
    }) |bad| try t.expect(relative(root, bad, &storage) == null);
}
