//! Validates user general settings and profile definitions from JSONC snapshots.
const std = @import("std");
const General = @import("autocode_settings_contract").General;
const json = @import("../config/json.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error || error{InvalidSettings};

pub const Profiles = struct {
    names: []const []const u8 = &.{},
    active: ?[]const u8 = null,
};

pub fn apply(out: *General, arena: Allocator, root: Value) Error!void {
    const session = json.field(root, "session") orelse Value.null;
    if (session != .null and session != .object) return error.InvalidSettings;
    const logs = json.field(root, "logs") orelse Value.null;
    if (logs != .null and logs != .object) return error.InvalidSettings;
    const fields = @typeInfo(General.Change).@"union";
    inline for (fields.field_names, fields.field_types) |name, T| {
        const tag = @field(std.meta.Tag(General.Change), name);
        const value = switch (tag) {
            .log_level => json.field(logs, "level"),
            .log_visible => json.field(logs, "visible"),
            .trust_all_worktrees => json.field(session, name) orelse json.field(session, "trust_all_projects"),
            .restore_unsaved_buffers => json.field(session, name),
            else => json.field(root, name),
        };
        if (value) |v| @field(out, name) = try parseValue(T, v, @field(@as(General, .{}), name));
    }
    if (json.field(root, "private_files")) |value| {
        if (value == .null) {
            out.private_files = (General{}).private_files;
            return;
        }
        if (value != .array or value.array.items.len > 128) return error.InvalidSettings;
        const paths = try arena.alloc([]const u8, value.array.items.len);
        for (value.array.items, paths) |item, *path| path.* = try label(item, 512);
        out.private_files = paths;
    }
}

fn parseValue(comptime T: type, value: Value, default: T) Error!T {
    if (value == .null) return default;
    if (T == bool) return if (value == .bool) value.bool else error.InvalidSettings;
    const name = try label(value, 64);
    if (T == General.Restore and std.mem.eql(u8, name, "none")) return .empty_tab;
    return std.meta.stringToEnum(T, name) orelse error.InvalidSettings;
}

fn label(value: Value, max: usize) Error![]const u8 {
    if (value != .string or value.string.len == 0 or value.string.len > max) return error.InvalidSettings;
    for (value.string) |ch| if (ch < ' ' or ch == 0x7f) return error.InvalidSettings;
    return value.string;
}

pub fn profileList(arena: Allocator, out: *Profiles, root: Value) Error!void {
    const definitions = json.field(root, "profiles") orelse json.field(root, "settings_profiles") orelse return;
    if (definitions != .object or definitions.object.count() > 63) return error.InvalidSettings;
    const names = try arena.alloc([]const u8, definitions.object.count());
    var entries = definitions.object.iterator();
    for (names) |*name| {
        const entry = entries.next().?;
        name.* = try label(.{ .string = entry.key_ptr.* }, 120);
        _ = try profile(entry.value_ptr.*);
    }
    out.names = names;
}

pub const Profile = struct { factory: bool, settings: Value };

pub fn activeProfile(root: Value, name: []const u8) Error!?Profile {
    const definitions = json.field(root, "profiles") orelse json.field(root, "settings_profiles") orelse return null;
    const value = json.field(definitions, name) orelse return null;
    return try profile(value);
}

fn profile(value: Value) Error!Profile {
    if (value != .object) return error.InvalidSettings;
    const base = if (json.field(value, "base")) |raw| try label(raw, 16) else "user";
    const factory = std.mem.eql(u8, base, "default");
    if (!factory and !std.mem.eql(u8, base, "user")) return error.InvalidSettings;
    const overrides = json.field(value, "settings") orelse Value{ .object = .{} };
    if (overrides != .object) return error.InvalidSettings;
    return .{ .factory = factory, .settings = overrides };
}
