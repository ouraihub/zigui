//! Resolve link text against the opened workspace; never open a link's target through the OS.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const max_depth = 256;
pub const separators = if (builtin.os.tag == .windows) "/\\" else "/";

pub const Directory = struct {
    dir: Dir,
    inode: Io.File.INode,

    pub fn open(io: Io, parent: Dir, name: []const u8, iterate: bool) !Directory {
        const dir = try parent.openDir(io, name, .{ .iterate = iterate, .follow_symlinks = false });
        errdefer dir.close(io);
        const stat = try dir.stat(io);
        if (stat.kind != .directory) return error.NotDir;
        return .{ .dir = dir, .inode = stat.inode };
    }
};

pub fn validComponent(part: []const u8) bool {
    if (part.len == 0 or std.mem.indexOfAny(u8, part, "/\x00") != null or !std.unicode.utf8ValidateSlice(part) or
        std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    if (builtin.os.tag == .windows and (part[part.len - 1] == '.' or
        part[part.len - 1] == ' ' or std.mem.indexOfAny(u8, part, "\\:") != null)) return false;
    return true;
}

pub fn append(allocator: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]u8 {
    return if (parent.len == 0) allocator.dupe(u8, name) else std.mem.concat(allocator, u8, &.{ parent, "/", name });
}

pub fn equalName(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn stripRoot(path: []const u8, root: []const u8) ?[]const u8 {
    var a = std.mem.tokenizeAny(u8, path, separators);
    var b = std.mem.tokenizeAny(u8, root, separators);
    while (b.next()) |part| {
        // Case-sensitive except drive letters: Windows also supports case-sensitive directories.
        const actual = a.next() orelse return null;
        if (!std.mem.eql(u8, actual, part) and !(builtin.os.tag == .windows and b.index == 2 and
            part.len == 2 and part[1] == ':' and equalName(actual, part))) return null;
    }
    return a.rest();
}

test "link targets must match the complete root components" {
    const t = std.testing;
    const root = if (builtin.os.tag == .windows) "C:/work/repo" else "/work/repo";
    try t.expectEqualStrings("src/lib", stripRoot(root ++ "/src/lib", root).?);
    try t.expect(stripRoot(root ++ "-copy/src", root) == null);
    try t.expect(stripRoot(root, root ++ "/src") == null);
    if (builtin.os.tag == .windows) {
        const extended = windowsNamespace("\\\\?\\c:\\work\\repo\\src");
        try t.expectEqualStrings("src", stripRoot(extended, root).?);
        try t.expect(stripRoot("C:/work/Repo/src", root) == null);
    }
}

fn windowsNamespace(path: []const u8) []const u8 {
    // Zig's readLink and realPath can return extended DOS paths. Device namespaces
    // and UNC-to-local transitions are not considered interchangeable.
    if (builtin.os.tag == .windows and path.len >= 7 and
        (std.mem.startsWith(u8, path, "\\\\?\\") or std.mem.startsWith(u8, path, "\\??\\")) and
        std.ascii.isAlphabetic(path[4]) and path[5] == ':' and std.mem.indexOfScalar(u8, separators, path[6]) != null)
        return path[4..];
    return path;
}

pub const Resolver = struct {
    allocator: Allocator,
    io: Io,
    root: Dir,
    absolute: []const u8,
    /// Fixed to the lifetime of the owned canonical root.
    root_inode: Io.File.INode,

    pub const Resolved = struct { directory: Directory, physical: []u8 };

    /// The caller already opened `parent` without following reparse points. `physical`
    /// is its normalized root-relative path (not the display path of an enclosing alias).
    pub fn link(self: Resolver, parent: Dir, physical: []const u8, name: []const u8, iterate: bool) !Resolved {
        var hops: usize = 40;
        return self.readTarget(parent, physical, name, iterate, &hops);
    }

    fn readTarget(self: Resolver, parent: Dir, physical: []const u8, name: []const u8, iterate: bool, hops: *usize) anyerror!Resolved {
        if (hops.* == 0) return error.LinkLoop;
        hops.* -= 1;
        // Unlike openDir(... follow_symlinks=true), readLink exposes only the link text.
        // A truncated target must not be mistaken for some other valid in-root path.
        var buffer: [4096]u8 = undefined;
        const n = try parent.readLink(self.io, name, &buffer);
        if (n == 0 or n >= buffer.len) return error.InvalidLink;
        const target = windowsNamespace(buffer[0..n]);
        if (Dir.path.isAbsolute(target)) {
            const root = windowsNamespace(self.absolute);
            if (builtin.os.tag == .windows) {
                const kind = Dir.path.getWin32PathType(u8, target);
                if ((kind != .drive_absolute and kind != .unc_absolute) or kind != Dir.path.getWin32PathType(u8, root))
                    return error.InvalidLink;
            }
            return self.walk("", stripRoot(target, root) orelse return error.InvalidLink, iterate, hops);
        }
        if (builtin.os.tag == .windows and (std.mem.indexOfAny(u8, target[0..1], separators) != null or
            std.mem.indexOfScalar(u8, target, ':') != null)) return error.InvalidLink;
        return self.walk(physical, target, iterate, hops);
    }

    fn reopen(self: Resolver, physical: []const u8, iterate: bool) !?Directory {
        if (physical.len == 0) return null;
        var current: ?Directory = null;
        errdefer if (current) |dir| dir.dir.close(self.io);
        var parts = std.mem.splitScalar(u8, physical, '/');
        while (parts.next()) |part| {
            const next = try Directory.open(self.io, if (current) |dir| dir.dir else self.root, part, iterate and parts.peek() == null);
            if (current) |dir| dir.dir.close(self.io);
            current = next;
        }
        return current;
    }

    fn walk(self: Resolver, base: []const u8, target: []const u8, iterate: bool, hops: *usize) anyerror!Resolved {
        var physical = try self.allocator.dupe(u8, base);
        defer self.allocator.free(physical);
        var current = try self.reopen(physical, false);
        defer if (current) |dir| dir.dir.close(self.io);
        var parts = std.mem.tokenizeAny(u8, target, separators);
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (physical.len == 0) return error.InvalidLink;
                const prefix = physical[0 .. std.mem.lastIndexOfScalar(u8, physical, '/') orelse 0];
                const shortened = try self.allocator.dupe(u8, prefix);
                self.allocator.free(physical);
                physical = shortened;
                const next = try self.reopen(physical, false);
                if (current) |dir| dir.dir.close(self.io);
                current = next;
                continue;
            }
            if (!validComponent(part) or physical.len + part.len > 4096 or std.mem.count(u8, physical, "/") >= max_depth - 1)
                return error.InvalidLink;
            const dir = if (current) |opened| opened.dir else self.root;
            const next: Resolved = next: {
                const stat = try dir.statFile(self.io, part, .{ .follow_symlinks = false });
                if (stat.kind == .sym_link) break :next try self.readTarget(dir, physical, part, false, hops);
                if (stat.kind != .directory) return error.NotDir;
                const path = try append(self.allocator, physical, part);
                errdefer self.allocator.free(path);
                break :next .{ .directory = try Directory.open(self.io, dir, part, false), .physical = path };
            };
            self.allocator.free(physical);
            if (current) |opened| opened.dir.close(self.io);
            physical = next.physical;
            current = next.directory;
        }
        const owned = try self.allocator.dupe(u8, physical);
        errdefer self.allocator.free(owned);
        return .{ .directory = (try self.reopen(owned, iterate)) orelse return error.LinkLoop, .physical = owned };
    }
};
