//! Host-side release steps and the version shared by AutoCode and Windows resources.
const std = @import("std");
const Release = @This();

version: []const u8,
resource: std.Build.LazyPath,

/// Register explicit CLI steps without adding release tools to package consumers.
pub fn init(b: *std.Build) Release {
    const plan = b.addSystemCommand(&.{ "zig-release", "plan" });
    plan.setCwd(b.path("."));
    plan.addPassthruArgs();
    b.step("release", "Preview a reviewed release (-- --bump patch|minor|major)")
        .dependOn(&plan.step);
    const finalize = b.addSystemCommand(&.{ "zig-release", "finalize" });
    finalize.setCwd(b.path("."));
    finalize.addPassthruArgs();
    b.step("release-finalize", "Verify artifacts and tag a reviewed release (-- --yes)")
        .dependOn(&finalize.step);

    const version = b.option([]const u8, "release-version", "Version from the release plan") orelse
        manifestVersion(b);
    const parsed = windowsVersion(version) catch
        std.process.fatal("expected MAJOR.MINOR.PATCH with components 0..65535", .{});
    const numbers = b.fmt("{d},{d},{d},0", .{ parsed.major, parsed.minor, parsed.patch });
    const rc = b.fmt(
        \\1 VERSIONINFO
        \\FILEVERSION {0s}
        \\PRODUCTVERSION {0s}
        \\FILEOS 0x40004
        \\FILETYPE 1
        \\BEGIN
        \\  BLOCK "StringFileInfo"
        \\  BEGIN
        \\    BLOCK "040904B0"
        \\    BEGIN
        \\      VALUE "FileVersion", "{1s}"
        \\      VALUE "ProductVersion", "{1s}"
        \\    END
        \\  END
        \\  BLOCK "VarFileInfo"
        \\  BEGIN
        \\    VALUE "Translation", 0x0409, 1200
        \\  END
        \\END
        \\
    , .{ numbers, version });
    return .{ .version = version, .resource = b.addWriteFiles().add("version.rc", rc) };
}

fn manifestVersion(b: *std.Build) []const u8 {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = @embedFile("../build.zig.zon"),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch std.process.fatal("could not read build.zig.zon version", .{});
    return manifest.version;
}

fn windowsVersion(text: []const u8) !std.SemanticVersion {
    for (text) |c| if (c != '.' and !std.ascii.isDigit(c)) return error.InvalidVersion;
    const v = try std.SemanticVersion.parse(text);
    const max = std.math.maxInt(u16);
    if (v.major > max or v.minor > max or v.patch > max) return error.InvalidVersion;
    return v;
}

test "Windows versions cannot silently truncate or drop release suffixes" {
    _ = try windowsVersion("65535.0.65535");
    const invalid = [_][]const u8{
        "65536.0.1", "1.65536.1", "1.0.65536", "1.0.0-rc", "1.0.0+dev", "1.0.01", "1.0.1_2",
    };
    for (invalid) |v| {
        try std.testing.expectError(error.InvalidVersion, windowsVersion(v));
    }
}
