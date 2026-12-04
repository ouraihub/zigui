//! Validates `extension.toml` for the contributions this build can consume.
const std = @import("std");
const toml = @import("zigui_toml");
const limits = @import("limits.zig");
pub const language_servers = @import("language_servers.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const max_id_bytes = 64;

/// Malformed fields are invalid; known Rust Autocode features this build cannot run are
/// unsupported. Neither is silently ignored.
pub const Error = Allocator.Error || error{ InvalidManifest, UnsupportedPackage };

/// Borrowed from the arena given to `parse`.
pub const Manifest = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    description: ?[]const u8 = null,
    authors: []const []const u8 = &.{},
    repository: ?[]const u8 = null,
    /// Declared files below `themes/`; null scans that folder, as Rust Autocode does.
    themes: ?[]const []const u8 = null,
    /// Declared icon theme JSON files; null discovers `icon_themes/*.json`.
    icon_themes: ?[]const []const u8 = null,
    /// Explicit data-only language definitions; never discovers executable grammars.
    languages: []const []const u8 = &.{},
    /// Declarative LSP launch candidates; parsing does not resolve or execute a command.
    language_servers: []const language_servers.Definition = &.{},
    /// Opts into the native Keil build adapter; carries no executable or arguments.
    keil_tasks: bool = false,
};

const Key = enum {
    id,
    name,
    version,
    schema_version,
    description,
    authors,
    repository,
    themes,
    icon_themes,
    languages,
    language_servers,
    embedded_toolchain,
};

/// Rust Autocode fields whose consumers do not exist yet, or that would run code.
const unsupported = [_][]const u8{
    "grammars",               "snippets",
    "debug_adapters",         "debug_locators",
    "lib",                    "capabilities",
    "slash_commands",         "context_servers",
    "agent_servers",          "language_model_providers",
    "indexed_docs_providers",
};

pub fn parse(arena: Allocator, bytes: []const u8) Error!Manifest {
    const root = toml.parse(arena, bytes) catch |err| switch (err) {
        error.InvalidToml => return error.InvalidManifest,
        error.OutOfMemory => return error.OutOfMemory,
    };
    var result: Manifest = .{ .id = "", .name = "", .version = "" };
    var schema = false;
    var it = root.object.iterator();
    while (it.next()) |entry| {
        const field = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        const key = std.meta.stringToEnum(Key, field) orelse {
            for (unsupported) |name| {
                if (std.mem.eql(u8, name, field)) return error.UnsupportedPackage;
            }
            return error.InvalidManifest;
        };
        switch (key) {
            .id => result.id = try string(value, max_id_bytes),
            .name => result.name = try display(value, 128),
            .version => result.version = try display(value, 64),
            .schema_version => {
                if (value != .integer) return error.InvalidManifest;
                if (value.integer != 1) return error.UnsupportedPackage;
                schema = true;
            },
            .description => result.description = try string(value, 2048),
            .repository => result.repository = try display(value, 512),
            .authors => result.authors = try strings(arena, value, 32, 256),
            .themes => result.themes = try strings(arena, value, limits.max_files, 256),
            .icon_themes => result.icon_themes = try strings(arena, value, limits.max_icon_theme_files, 256),
            .languages => result.languages = try strings(arena, value, 32, 256),
            .language_servers => {}, // Parsed after the package ID has been validated.
            .embedded_toolchain => {
                const kind = try string(value, 32);
                if (!std.mem.eql(u8, kind, "keil")) return error.UnsupportedPackage;
                result.keil_tasks = true;
            },
        }
    }
    if (!schema or !validId(result.id) or result.name.len == 0 or result.version.len == 0)
        return error.InvalidManifest;
    if (result.keil_tasks and (!std.mem.eql(u8, result.id, "keil-task-in-autocode") or
        result.themes != null or result.icon_themes != null or result.languages.len != 0 or
        root.object.contains("language_servers"))) return error.UnsupportedPackage;
    if (root.object.get("language_servers")) |servers|
        result.language_servers = try language_servers.parse(arena, servers, result.id);
    return result;
}

/// Lowercase ASCII letters, digits and hyphens; also the installed directory name.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes or id[0] == '-') return false;
    for (id) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-')
        return false;
    return true;
}

/// One nonblank line without control characters.
pub fn displayText(text: []const u8, limit: usize) bool {
    if (text.len == 0 or text.len > limit) return false;
    for (text) |ch| if (ch < 32 or ch == 127) return false;
    return std.mem.trim(u8, text, " \t").len != 0;
}

fn string(value: Value, limit: usize) Error![]const u8 {
    if (value != .string or value.string.len > limit) return error.InvalidManifest;
    return value.string;
}

fn display(value: Value, limit: usize) Error![]const u8 {
    const text = try string(value, limit);
    return if (displayText(text, limit)) text else error.InvalidManifest;
}

fn strings(arena: Allocator, value: Value, count: usize, limit: usize) Error![]const []const u8 {
    if (value != .array or value.array.items.len > count) return error.InvalidManifest;
    const result = try arena.alloc([]const u8, value.array.items.len);
    for (value.array.items, result) |item, *out| out.* = try display(item, limit);
    return result;
}
