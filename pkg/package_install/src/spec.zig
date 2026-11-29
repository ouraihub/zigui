//! Package identity and manifest-based entry resolution.
const std = @import("std");
const A = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const Runner = struct { exe: []const u8, prefix: ?[]const u8 = null };
pub const Spec = struct {
    id: []const u8,
    package: []const u8,
    version: []const u8,
    bin: []const u8,

    pub fn validate(self: Spec) !void {
        if (!name(self.id) or !name(self.bin)) return error.InvalidPackageSpec;
        if (std.mem.cutPrefix(u8, self.package, "@")) |scoped| {
            const split = std.mem.findScalar(u8, scoped, '/') orelse return error.InvalidPackageSpec;
            if (!name(scoped[0..split]) or !name(scoped[split + 1 ..])) return error.InvalidPackageSpec;
        } else if (!name(self.package)) return error.InvalidPackageSpec;
        if (self.version.len > 128) return error.InvalidPackageSpec;
        _ = std.SemanticVersion.parse(self.version) catch return error.InvalidPackageSpec;
    }
};

fn name(s: []const u8) bool {
    if (s.len == 0 or s.len > 128 or !std.ascii.isAlphanumeric(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-._+", c) == null) return false;
    return s[s.len - 1] != '.';
}

pub fn canonical(a: A, io: Io, path: []const u8) ![]u8 {
    var dir = try Dir.openDirAbsolute(io, path, .{});
    defer dir.close(io);
    var buf: [Dir.max_path_bytes]u8 = undefined;
    return a.dupe(u8, buf[0..try dir.realPath(io, &buf)]);
}

/// Parses a manifest without touching the filesystem. Caller owns the relative entry.
pub fn binPath(a: A, bytes: []const u8, spec: Spec, version: ?[]const u8) ![]u8 {
    try spec.validate();
    const json = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer json.deinit();
    if (json.value != .object) return error.InvalidPackageEntry;
    const metadata = json.value.object;
    const package_name = metadata.get("name") orelse return error.InvalidPackageEntry;
    if (package_name != .string or !std.mem.eql(u8, package_name.string, spec.package)) return error.InvalidPackageEntry;
    if (version) |expected| {
        const found = metadata.get("version") orelse return error.InvalidPackageEntry;
        if (found != .string or !std.mem.eql(u8, found.string, expected)) return error.PackageVersionMismatch;
    }
    const bin = metadata.get("bin") orelse return error.InvalidPackageEntry;
    const value = if (bin == .object) bin.object.get(spec.bin) orelse return error.InvalidPackageEntry else bin;
    if (value != .string) return error.InvalidPackageEntry;
    var relative = value.string;
    relative = std.mem.cutPrefix(u8, relative, "./") orelse relative;
    if (relative.len == 0 or std.mem.findAny(u8, relative, ":\x00") != null) return error.InvalidPackageEntry;
    var parts = std.mem.splitAny(u8, relative, "/\\");
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPackageEntry;
    return a.dupe(u8, relative);
}
