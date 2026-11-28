//! Reads the EXT01 registry `.autocode-theme-packs.json` as packages, for startup and migration.
const std = @import("std");
const package = @import("package.zig");
const manifest = @import("manifest.zig");
const limits = @import("limits.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const file_name = ".autocode-theme-packs.json";
pub const lock_name = ".autocode-theme-packs.lock";

/// The EXT01 record: theme payloads were stored inline, without file names.
const Record = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    enabled: bool = true,
    license: []const u8,
    files: []const []const u8,
};

pub const Pack = struct { pack: package.Package, enabled: bool };

pub const Error = package.ReadError || error{InvalidIndex};

/// Null when there is no legacy registry. Packages are rebuilt in memory; nothing is written.
pub fn read(arena: Allocator, io: Io, config: Dir) Error!?[]const Pack {
    const bytes = package.readFile(arena, io, config, file_name, 8 << 20) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const records = std.json.parseFromSliceLeaky([]const Record, arena, bytes, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidIndex,
        };
    if (records.len > limits.max_packages) return error.InvalidIndex;
    const packs = try arena.alloc(Pack, records.len);
    for (records, packs) |record, *out| out.* = .{
        .pack = try convert(arena, record),
        .enabled = record.enabled,
    };
    return packs;
}

/// Writes the same files a fresh install would contain, with a generated manifest.
fn convert(arena: Allocator, record: Record) Error!package.Package {
    if (!manifest.validId(record.id) or !manifest.displayText(record.name, 128) or
        !manifest.displayText(record.version, 64) or record.files.len == 0 or
        record.files.len + 2 > limits.max_files) return error.InvalidIndex;
    var paths: std.ArrayList(u8) = .empty;
    const files = try arena.alloc(package.File, record.files.len + 2);
    for (record.files, files[2..], 0..) |bytes, *file, i| {
        file.* = .{ .path = try std.fmt.allocPrint(arena, "themes/theme-{d}.json", .{i + 1}), .bytes = bytes };
        if (i != 0) try paths.appendSlice(arena, ", ");
        try paths.print(arena, "\"{s}\"", .{file.path});
    }
    const toml = try std.fmt.allocPrint(
        arena,
        "id = {f}\nname = {f}\nversion = {f}\nschema_version = 1\nthemes = [{s}]\n",
        .{ quoted(record.id), quoted(record.name), quoted(record.version), paths.items },
    );
    files[0] = .{ .path = "extension.toml", .bytes = toml };
    files[1] = .{ .path = "LICENSE", .bytes = record.license };
    const parsed = manifest.parse(arena, toml) catch return error.InvalidIndex;
    return .{
        .manifest = parsed,
        .files = files,
        .theme_count = record.files.len,
        .digest = package.digest(files),
    };
}

/// A JSON string literal, which is also a valid TOML basic string.
fn quoted(text: []const u8) std.json.Formatter([]const u8) {
    return std.json.fmt(text, .{});
}
