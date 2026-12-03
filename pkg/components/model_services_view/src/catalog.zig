//! Read-only view data. No storage records, ciphertext, or network clients cross this boundary.
const std = @import("std");
const view = @import("root.zig");

pub const Key = struct { id: u32, label: []const u8 = "", enabled: bool = true };
pub const Model = struct { id: []const u8, settings: view.Settings = .{}, synced: bool = false };
pub const ModelEdit = struct { id: []const u8, purpose: view.Purpose };

pub const Provider = struct {
    id: u32,
    name: []const u8,
    avatar: ?[]const u8 = null,
    enabled: bool = false,
    preferred: bool = false,
    can_delete: bool = true,
    has_key_site: bool = false,
    lines: []const []const u8 = &.{},
    line_names: []const []const u8 = &.{},
    line_protocols: []const usize = &.{},
    models: []const Model = &.{},
    keys: []const Key = &.{},

    pub fn lineName(self: Provider, index: usize) []const u8 {
        return if (index < self.line_names.len) self.line_names[index] else "";
    }

    pub fn lineProtocol(self: Provider, index: usize) usize {
        return if (index < self.line_protocols.len) self.line_protocols[index] else 0;
    }

    pub fn enabledKeyCount(self: Provider) usize {
        var count: usize = 0;
        for (self.keys) |key| count += @intFromBool(key.enabled);
        return count;
    }

    pub fn primaryKey(self: Provider) ?Key {
        for (self.keys) |key| if (key.enabled) return key;
        return if (self.keys.len != 0) self.keys[0] else null;
    }

    pub fn model(self: Provider, id: []const u8) ?Model {
        for (self.models) |entry| if (std.mem.eql(u8, entry.id, id)) return entry;
        return null;
    }
};

pub fn defaultPurpose(_: []const u8) view.Purpose {
    return .chat;
}

pub fn defaultGroup(id: []const u8) []const u8 {
    return id[0 .. std.mem.findAny(u8, id, "-/:") orelse id.len];
}

pub fn group(model: Model) []const u8 {
    return if (model.settings.group.len != 0) model.settings.group else defaultGroup(model.id);
}
