//! The user-only `lsp.<key>` settings supported by declarative servers.
const std = @import("std");
const json = @import("../config/json.zig");
const declarations = @import("autocode_extensions").manifest.language_servers;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = Allocator.Error || error{InvalidSettings};
pub const Override = struct {
    path: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    configuration: ?Value = null,
    initialization_options: ?Value = null,
};

pub const Settings = struct {
    by_key: std.StringHashMapUnmanaged(Override) = .empty,

    pub fn get(self: Settings, key: []const u8) Override {
        return self.by_key.get(key) orelse .{};
    }

    /// Later layers replace individual fields. Missing fields retain earlier values;
    /// JSON payloads are opaque replacements rather than recursively merged objects.
    pub fn apply(self: *Settings, arena: Allocator, root: Value) Error!void {
        const lsp = json.field(root, "lsp") orelse return;
        if (lsp != .object) return error.InvalidSettings;
        var it = lsp.object.iterator();
        while (it.next()) |item| {
            const fields = item.value_ptr.*;
            if (fields != .object) return error.InvalidSettings;
            const entry = try self.by_key.getOrPut(arena, item.key_ptr.*);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            const settings = entry.value_ptr;
            if (json.field(fields, "binary")) |binary| switch (binary) {
                .null => {
                    settings.path = null;
                    settings.args = null;
                },
                .object => {
                    if (json.field(binary, "path")) |path| settings.path = switch (path) {
                        .null => null,
                        .string => |text| if (declarations.validCommand(text)) text else return error.InvalidSettings,
                        else => return error.InvalidSettings,
                    };
                    if (json.field(binary, "arguments")) |args| settings.args = try parseArgs(arena, args);
                },
                else => return error.InvalidSettings,
            };
            if (json.field(fields, "settings")) |v| settings.configuration = v;
            if (json.field(fields, "initialization_options")) |v| settings.initialization_options = v;
        }
    }
};

fn parseArgs(arena: Allocator, args: Value) Error!?[]const []const u8 {
    if (args == .null) return null;
    if (args != .array or args.array.items.len > declarations.max_args) return error.InvalidSettings;
    const out = try arena.alloc([]const u8, args.array.items.len);
    for (out, args.array.items) |*arg, value| {
        if (value != .string or !declarations.validArgument(value.string)) return error.InvalidSettings;
        arg.* = value.string;
    }
    return out;
}
