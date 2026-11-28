//! Declarative, inert launch candidates from `extension.toml`.
const std = @import("std");
const manifest = @import("manifest.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Error = Allocator.Error || error{InvalidManifest};

pub const EnvVar = struct { name: []const u8, value: []const u8 };
pub const LanguageId = struct { language: []const u8, id: []const u8 };
pub const Definition = struct {
    id: []const u8,
    name: []const u8,
    source_id: []const u8,
    languages: []const []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    env: []const EnvVar = &.{},
    language_ids: []const LanguageId,
    initialization_options: ?Value = null,
    settings_key: []const u8,

    /// Exact display-name lookup. Empty means this server does not serve the language.
    pub fn languageId(self: Definition, name: []const u8) []const u8 {
        for (self.language_ids) |item| if (std.mem.eql(u8, item.language, name)) return item.id;
        return "";
    }
};

/// Distinct IDs and display names, shared by inventory validation and startup projection.
pub const Names = struct {
    ids: std.StringHashMapUnmanaged(void) = .empty,
    names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Names, gpa: Allocator) void {
        self.ids.deinit(gpa);
        self.names.deinit(gpa);
    }

    pub fn admit(self: *Names, gpa: Allocator, definition: *const Definition) Allocator.Error!bool {
        if (self.ids.contains(definition.id) or self.names.contains(definition.name)) return false;
        try self.ids.put(gpa, definition.id, {});
        try self.names.put(gpa, definition.name, {});
        return true;
    }
};

pub const max_command_bytes = 4096;
pub const max_args = 128;
pub const max_argument_bytes = 4096;
const max_env = 64;
const max_languages = 32;
const max_servers = 32;

/// A portable absolute path or a single bare program name, not a package-relative path.
/// The host must still check the resolved executable's real path and pass it without a shell.
pub fn validCommand(command: []const u8) bool {
    if (!manifest.displayText(command, max_command_bytes)) return false;
    if (std.mem.indexOfScalar(u8, "/\\", command[command.len - 1]) != null) return false;
    const path = std.Io.Dir.path;
    switch (path.getWin32PathType(u8, command)) {
        .drive_absolute, .unc_absolute => return true,
        .local_device, .root_local_device => return false,
        else => {},
    }
    if (path.isAbsolutePosix(command)) return true;
    if (std.mem.eql(u8, command, ".") or std.mem.eql(u8, command, "..")) return false;
    for (command) |ch| if (std.ascii.isWhitespace(ch) or std.mem.indexOfScalar(u8, "/\\:\"'", ch) != null)
        return false;
    return true;
}

/// Empty arguments are intentional argv entries; embedded NUL is not representable.
pub fn validArgument(arg: []const u8) bool {
    return arg.len <= max_argument_bytes and std.mem.indexOfScalar(u8, arg, 0) == null;
}

pub fn parse(arena: Allocator, value: Value, source_id: []const u8) Error![]const Definition {
    if (value != .object or value.object.count() > max_servers) return error.InvalidManifest;
    const definitions = try arena.alloc(Definition, value.object.count());
    var it = value.object.iterator();
    for (definitions, 0..) |*definition, i| {
        const item = it.next().?;
        const fields = item.value_ptr.*;
        const id = item.key_ptr.*;
        if (!manifest.validId(id) or fields != .object) return error.InvalidManifest;
        const name = try display(fields.object.get("name") orelse return error.InvalidManifest, 128);
        for (definitions[0..i]) |other| if (std.mem.eql(u8, name, other.name)) return error.InvalidManifest;
        const command = try text(fields.object.get("command") orelse return error.InvalidManifest);
        if (!validCommand(command)) return error.InvalidManifest;
        const languages = try parseLanguages(arena, fields.object.get("languages") orelse return error.InvalidManifest);
        const ids = try arena.alloc(LanguageId, languages.len);
        for (ids, languages) |*entry, language| entry.* = .{
            .language = language,
            .id = "",
        };
        definition.* = .{
            .id = id,
            .source_id = source_id,
            .name = name,
            .command = command,
            .languages = languages,
            .language_ids = ids,
            .settings_key = id,
        };
        var members = fields.object.iterator();
        const Field = enum { name, languages, command, args, env, language_ids, initialization_options, settings_key };
        while (members.next()) |member| {
            const field = std.meta.stringToEnum(Field, member.key_ptr.*) orelse return error.InvalidManifest;
            const v = member.value_ptr.*;
            switch (field) {
                .name, .languages, .command => {},
                .args => definition.args = try parseArgs(arena, v),
                .env => definition.env = try parseEnv(arena, v),
                .language_ids => try applyLanguageIds(ids, v),
                .initialization_options => definition.initialization_options = v,
                .settings_key => definition.settings_key = try display(v, manifest.max_id_bytes),
            }
        }
        for (ids) |*entry| {
            if (entry.id.len != 0) continue;
            entry.id = if (std.mem.indexOfAny(u8, entry.language, std.ascii.uppercase) != null)
                std.ascii.lowerString(try arena.alloc(u8, entry.language.len), entry.language)
            else
                entry.language;
        }
    }
    return definitions;
}

fn text(value: Value) Error![]const u8 {
    return if (value == .string) value.string else error.InvalidManifest;
}

fn display(value: Value, limit: usize) Error![]const u8 {
    const str = try text(value);
    return if (manifest.displayText(str, limit)) str else error.InvalidManifest;
}

fn parseLanguages(arena: Allocator, value: Value) Error![]const []const u8 {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > max_languages)
        return error.InvalidManifest;
    const result = try arena.alloc([]const u8, value.array.items.len);
    for (result, value.array.items, 0..) |*language, item, i| {
        language.* = try display(item, 64);
        for (result[0..i]) |other| if (std.mem.eql(u8, other, language.*)) return error.InvalidManifest;
    }
    return result;
}

fn applyLanguageIds(ids: []LanguageId, value: Value) Error!void {
    if (value != .object) return error.InvalidManifest;
    var it = value.object.iterator();
    outer: while (it.next()) |item| {
        for (ids) |*entry| if (std.mem.eql(u8, entry.language, item.key_ptr.*)) {
            entry.id = try display(item.value_ptr.*, 64);
            continue :outer;
        };
        return error.InvalidManifest;
    }
}

fn parseArgs(arena: Allocator, value: Value) Error![]const []const u8 {
    if (value != .array or value.array.items.len > max_args) return error.InvalidManifest;
    const result = try arena.alloc([]const u8, value.array.items.len);
    for (result, value.array.items) |*arg, item| {
        arg.* = try text(item);
        if (!validArgument(arg.*)) return error.InvalidManifest;
    }
    return result;
}

fn parseEnv(arena: Allocator, value: Value) Error![]const EnvVar {
    if (value != .object or value.object.count() > max_env) return error.InvalidManifest;
    const result = try arena.alloc(EnvVar, value.object.count());
    var it = value.object.iterator();
    for (result, 0..) |*env, i| {
        const item = it.next().?;
        const name = item.key_ptr.*;
        if (!manifest.displayText(name, 128) or std.mem.indexOfScalar(u8, name, '=') != null)
            return error.InvalidManifest;
        for (result[0..i]) |other| if (std.ascii.eqlIgnoreCase(name, other.name)) return error.InvalidManifest;
        const str = try text(item.value_ptr.*);
        if (!validArgument(str)) return error.InvalidManifest;
        env.* = .{ .name = name, .value = str };
    }
    return result;
}
