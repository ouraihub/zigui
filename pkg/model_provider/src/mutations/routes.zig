//! In-memory edits to a provider's ordered routes and sparse route metadata.
const std = @import("std");
const types = @import("../inventory/types.zig");
const validation = @import("../inventory/validation.zig");
const strings = @import("../inventory/strings.zig");
const Allocator = std.mem.Allocator;
const Provider = types.Provider;
const Protocol = @import("../inventory/protocol.zig").Protocol;

pub fn replaceLines(a: Allocator, item: *Provider, lines: []const []const u8) !void {
    if (strings.equal(item.lines, lines)) return;
    try validateLineChange(item.*, lines);
    item.lines = try strings.clone(a, lines);
    retainLineMetadata(item.lines, &item.line_names);
    retainLineMetadata(item.lines, &item.line_protocols);
}

fn validateLineChange(item: Provider, lines: []const []const u8) !void {
    try validation.lines(lines);
    // Disabled credentials still belong to the existing set of origins.
    if (item.keys.len != 0 and (lines.len == 0 or validation.introducesOrigin(item.lines, lines)))
        return error.ClearKeyBeforeChangingLines;
    if (lines.len == 0) {
        if (item.enabled) return error.InvalidProviderLines;
        if (item.lines.len != 0) return error.CannotRemoveLastProviderLine;
    }
}

fn retainLineMetadata(lines: []const []const u8, metadata: anytype) void {
    if (metadata.*) |*entries| {
        var i: usize = 0;
        while (i < entries.map.count()) {
            if (strings.indexOf(lines, entries.map.keys()[i]) != null) {
                i += 1;
            } else {
                entries.map.swapRemoveAt(i);
            }
        }
        if (entries.map.count() == 0) metadata.* = null;
    }
}

pub fn saveLine(a: Allocator, item: *Provider, index: ?usize, name: ?[]const u8, url: []const u8, protocol: ?Protocol) !void {
    const len = item.lines.len;
    if (index) |i| {
        if (i >= len) return error.ProviderLineNotFound;
    } else if (len == validation.max_lines) return error.InvalidProviderLines;
    const i = index orelse len;
    const old_url = if (index != null) item.lines[i] else null;
    if (name) |value| try validation.lineName(value);
    const old_name = item.lineName(i);
    const new_name = name orelse old_name;
    const name_changed = !std.mem.eql(u8, old_name, new_name);
    const old_protocol = item.lineProtocol(i);
    const new_protocol = protocol orelse old_protocol;
    const url_changed = if (old_url) |prior| !std.mem.eql(u8, prior, url) else true;
    if (url_changed) {
        const lines = try a.alloc([]const u8, if (index == null) len + 1 else len);
        @memcpy(lines[0..len], item.lines);
        lines[i] = url;
        try validateLineChange(item.*, lines);
        lines[i] = try a.dupe(u8, url);
        item.lines = lines;
    }
    const stored_url = item.lines[i];
    const moved_from = if (url_changed) old_url else null;
    if (name_changed or url_changed) {
        const saved_name: ?[]const u8 = if (new_name.len == 0) null else if (name_changed) try a.dupe(u8, new_name) else new_name;
        try saveLineMetadata(a, &item.line_names, moved_from, stored_url, saved_name);
    }
    if (new_protocol != old_protocol or url_changed) {
        const saved_protocol: ?Protocol = if (new_protocol == .openai_chat) null else new_protocol;
        try saveLineMetadata(a, &item.line_protocols, moved_from, stored_url, saved_protocol);
    }
}

fn saveLineMetadata(a: Allocator, metadata: anytype, moved_from: ?[]const u8, url: []const u8, value: anytype) !void {
    if (value) |saved| {
        if (metadata.* == null) metadata.* = .{};
        if (moved_from) |prior| _ = metadata.*.?.map.swapRemove(prior);
        try metadata.*.?.map.put(a, url, saved);
    } else {
        clearLineMetadata(metadata, moved_from orelse url);
    }
}

fn clearLineMetadata(metadata: anytype, url: []const u8) void {
    if (metadata.*) |*entries| {
        _ = entries.map.swapRemove(url);
        if (entries.map.count() == 0) metadata.* = null;
    }
}

pub fn removeLine(a: Allocator, item: *Provider, i: usize) !void {
    if (i >= item.lines.len) return error.ProviderLineNotFound;
    if (item.lines.len == 1) return error.CannotRemoveLastProviderLine;
    const lines = try a.alloc([]const u8, item.lines.len - 1);
    @memcpy(lines[0..i], item.lines[0..i]);
    @memcpy(lines[i..], item.lines[i + 1 ..]);
    clearLineMetadata(&item.line_names, item.lines[i]);
    clearLineMetadata(&item.line_protocols, item.lines[i]);
    item.lines = lines;
}
