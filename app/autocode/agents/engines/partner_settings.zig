//! Local preferences only. The host resolves executable paths and checks whether
//! a selected provider still exists and is enabled before launching a backend.
const std = @import("std");
pub const Backend = @import("autocode_agent_events").Backend;
const external_backends = @import("autocode_agent_events").install_state.external_backends;

pub const file_name = "coding-partners.json";
const version = 1;
const max_file_bytes = 4096;

pub const Settings = struct {
    default_backend: Backend = .pi,
    /// External backend indices only. Null preserves the engine's official configuration.
    sources: [external_backends.len]?u32 = @splat(null),
};

/// Missing file means defaults. Reject malformed and unsupported preferences
/// rather than returning a partially applied configuration.
pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !Settings {
    const info = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    if (info.kind != .file) return error.InvalidPartnerSettings;
    const file = try dir.openFile(io, file_name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.size > max_file_bytes) return error.InvalidPartnerSettings;
    var buffer: [max_file_bytes]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = reader.interface.allocRemaining(gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |other| return other,
    };
    defer gpa.free(bytes);
    return decode(gpa, bytes);
}

fn decode(gpa: std.mem.Allocator, bytes: []const u8) !Settings {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidPartnerSettings;
    const schema = root.object.get("version") orelse return error.InvalidPartnerSettings;
    if (schema != .integer) return error.InvalidPartnerSettings;
    if (schema.integer != version) return error.UnsupportedPartnerSettingsVersion;
    if (root.object.count() != 3) return error.InvalidPartnerSettings;
    const default = root.object.get("default_backend") orelse return error.InvalidPartnerSettings;
    if (default != .string) return error.InvalidPartnerSettings;
    var settings: Settings = .{
        .default_backend = std.meta.stringToEnum(Backend, default.string) orelse return error.InvalidPartnerSettings,
    };
    if (settings.default_backend == .embedded) return error.InvalidPartnerSettings;
    const sources = root.object.get("sources") orelse return error.InvalidPartnerSettings;
    if (sources != .object or sources.object.count() != settings.sources.len) return error.InvalidPartnerSettings;
    inline for (external_backends) |backend| {
        const value = sources.object.get(@tagName(backend)) orelse return error.InvalidPartnerSettings;
        settings.sources[@backingInt(backend)] = switch (value) {
            .null => null,
            .integer => |id| blk: {
                if (id <= 0) return error.InvalidPartnerSettings;
                break :blk std.math.cast(u32, id) orelse return error.InvalidPartnerSettings;
            },
            else => return error.InvalidPartnerSettings,
        };
    }
    return settings;
}

/// Publish the complete versioned file with one atomic replacement. No source
/// credentials, executable paths, or provider metadata are persisted here.
pub fn save(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, settings: Settings) !void {
    if (settings.default_backend == .embedded) return error.InvalidPartnerSettings;
    for (settings.sources) |id| if (id == 0) return error.InvalidPartnerSettings;
    const bytes = try std.json.Stringify.valueAlloc(gpa, .{
        .version = version,
        .default_backend = @tagName(settings.default_backend),
        .sources = .{
            .pi = settings.sources[@backingInt(Backend.pi)],
            .omp = settings.sources[@backingInt(Backend.omp)],
            .dsh = settings.sources[@backingInt(Backend.dsh)],
        },
    }, .{ .whitespace = .indent_2 });
    defer gpa.free(bytes);
    var atomic = try dir.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

test "partner settings round trip and failed save leaves prior preferences intact" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try t.expectEqual(Settings{}, try load(t.allocator, t.io, tmp.dir));
    const choice: Settings = .{ .default_backend = .dsh, .sources = .{ 42, null, 0xffffffff } };
    try save(t.allocator, t.io, tmp.dir, choice);
    try t.expectEqual(choice, try load(t.allocator, t.io, tmp.dir));
    try t.expectError(error.InvalidPartnerSettings, save(t.allocator, t.io, tmp.dir, .{ .sources = .{ null, 0, null } }));
    try t.expectError(error.InvalidPartnerSettings, save(t.allocator, t.io, tmp.dir, .{ .default_backend = .embedded }));
    try t.expectEqual(choice, try load(t.allocator, t.io, tmp.dir));
}

test "partner settings reject invalid defaults and managed IDs" {
    const t = std.testing;
    const prefix = "{\"version\":1,\"default_backend\":\"pi\",\"sources\":{\"pi\":null,\"omp\":null,\"dsh\":";
    inline for (.{ "0", "-1", "4294967296", "\"1\"", "1.5" }) |id| {
        try t.expectError(error.InvalidPartnerSettings, decode(t.allocator, prefix ++ id ++ "}}"));
    }
    try t.expectError(error.InvalidPartnerSettings, decode(t.allocator, "{\"version\":1,\"default_backend\":\"other\",\"sources\":{}}"));
    try t.expectError(error.InvalidPartnerSettings, decode(t.allocator,
        \\{"version":1,"default_backend":"embedded","sources":{"pi":null,"omp":null,"dsh":7}}
    ));
    try t.expectError(error.InvalidPartnerSettings, decode(t.allocator, prefix ++ "null,\"embedded\":7}}"));
    try t.expectError(error.UnsupportedPartnerSettingsVersion, decode(t.allocator, "{\"version\":2}"));
}
