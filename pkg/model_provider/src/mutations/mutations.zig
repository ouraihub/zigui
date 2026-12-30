//! Apply one change to the transaction's private arena-owned inventory.
const std = @import("std");
const types = @import("../inventory/types.zig");
const validation = @import("../inventory/validation.zig");
const strings = @import("../inventory/strings.zig");
const routes = @import("routes.zig");
const models = @import("models.zig");
const Allocator = std.mem.Allocator;
const Key = types.Key;
const Mutation = types.Mutation;
const Provider = types.Provider;
const Store = types.Store;

/// Apply a change in memory, using the transaction's vault check only for new ciphertext.
/// The store and its maps belong to a private arena; discard the arena on error.
pub fn apply(scratch: Allocator, a: Allocator, store: *Store, change: Mutation, comptime authenticateCiphertext: anytype) !void {
    const old = store.providers;
    switch (change) {
        .add => |draft| {
            if (old.len >= types.max_providers or store.next_id == std.math.maxInt(u32)) return error.ProviderLimit;
            try validation.name(draft.name);
            try validation.lines(draft.lines);
            if (draft.lines.len == 0 and draft.enabled) return error.InvalidProviderLines;
            try validation.models(scratch, draft.models);
            try validation.avatar(scratch, draft.avatar);
            const items = try a.alloc(Provider, old.len + 1);
            @memcpy(items[0..old.len], old);
            const item = &items[old.len];
            item.* = .{
                .id = store.next_id,
                .name = try a.dupe(u8, draft.name),
                .avatar = if (draft.avatar) |avatar| try a.dupe(u8, avatar) else null,
                .lines = try strings.clone(a, draft.lines),
                .models = try strings.clone(a, draft.models),
                .enabled = draft.enabled,
            };
            if (item.lines.len != 0 and draft.protocol != .openai_chat) {
                item.line_protocols = .{};
                try item.line_protocols.?.map.put(a, item.lines[0], draft.protocol);
            }
            if (draft.ciphertext) |ciphertext| try saveKey(a, item, &store.next_key_id, .{
                .id = item.id,
                .key_id = null,
                .label = "",
                .ciphertext = ciphertext,
            }, authenticateCiphertext);
            store.next_id += 1;
            store.providers = items;
        },
        .remove => |id| {
            const i = try indexOf(old, id);
            const items = try a.alloc(Provider, old.len - 1);
            @memcpy(items[0..i], old[0..i]);
            @memcpy(items[i..], old[i + 1 ..]);
            store.providers = items;
        },
        else => {
            const items = try a.dupe(Provider, old);
            switch (change) {
                .edit => |edit| {
                    const item = &items[try indexOf(old, edit.id)];
                    try validation.name(edit.draft.name);
                    try routes.replaceLines(a, item, edit.draft.lines);
                    item.name = try a.dupe(u8, edit.draft.name);
                },
                .save_line => |edit| try routes.saveLine(a, &items[try indexOf(old, edit.id)], edit.index, edit.name, edit.url, edit.protocol),
                .remove_line => |edit| try routes.removeLine(a, &items[try indexOf(old, edit.id)], edit.index),
                .set_enabled => |edit| {
                    const item = &items[try indexOf(old, edit.id)];
                    if (edit.enabled and item.lines.len == 0) return error.InvalidProviderLines;
                    item.enabled = edit.enabled;
                },
                .save_key => |edit| try saveKey(a, &items[try indexOf(old, edit.id)], &store.next_key_id, edit, authenticateCiphertext),
                .remove_key => |edit| try removeKey(a, &items[try indexOf(old, edit.id)], edit.key_id),
                .enable_key => |edit| try enableKey(a, &items[try indexOf(old, edit.id)], edit.key_id, edit.enabled),
                .set_models => |edit| try models.set(scratch, a, &items[try indexOf(old, edit.id)], edit.models),
                .sync_models => |edit| try models.sync(scratch, a, &items[try indexOf(old, edit.id)], edit.models, edit.add),
                .remove_models => |edit| try models.remove(scratch, a, &items[try indexOf(old, edit.id)], edit.models),
                .model_purpose => |edit| try models.setPurpose(a, &items[try indexOf(old, edit.id)], edit.model),
                .model_settings => |edit| try models.saveSettings(a, &items[try indexOf(old, edit.id)], edit.model_id, edit.settings, edit.create),
                .add, .remove => unreachable,
            }
            store.providers = items;
        },
    }
}

fn indexOf(items: []const Provider, id: u32) !usize {
    for (items, 0..) |item, i| if (item.id == id) return i;
    return error.ProviderNotFound;
}

fn keyIndex(keys: []const Key, id: u32) !usize {
    for (keys, 0..) |key, i| if (key.id == id) return i;
    return error.ProviderKeyNotFound;
}

fn saveKey(a: Allocator, item: *Provider, next_key_id: *u32, edit: @FieldType(Mutation, "save_key"), comptime authenticateCiphertext: anytype) !void {
    const key_index: ?usize = if (edit.key_id) |id| try keyIndex(item.keys, id) else null;
    try validation.keyLabel(edit.label);
    if (key_index == null) {
        if (item.keys.len == types.max_keys or next_key_id.* == std.math.maxInt(u32)) return error.ProviderKeyLimit;
        if (item.lines.len == 0) return error.InvalidProviderLines;
        if (edit.ciphertext == null) return error.InvalidSealedProviderKey;
    }
    if (edit.ciphertext) |ciphertext| {
        if (ciphertext.len == 0) return error.InvalidSealedProviderKey;
        // Reject base64-looking plaintext as well as damaged or foreign blobs.
        try authenticateCiphertext(ciphertext);
    }
    const label = try a.dupe(u8, edit.label);
    if (key_index) |i| {
        const keys = try a.dupe(Key, item.keys);
        keys[i].label = label;
        if (edit.ciphertext) |ciphertext| keys[i].ciphertext = try a.dupe(u8, ciphertext);
        item.keys = keys;
    } else {
        const keys = try a.alloc(Key, item.keys.len + 1);
        @memcpy(keys[0..item.keys.len], item.keys);
        keys[item.keys.len] = .{
            .id = next_key_id.*,
            .label = label,
            .enabled = true,
            .ciphertext = try a.dupe(u8, edit.ciphertext.?),
        };
        next_key_id.* += 1;
        item.keys = keys;
    }
}

fn removeKey(a: Allocator, item: *Provider, key_id: u32) !void {
    const i = try keyIndex(item.keys, key_id);
    const keys = try a.alloc(Key, item.keys.len - 1);
    @memcpy(keys[0..i], item.keys[0..i]);
    @memcpy(keys[i..], item.keys[i + 1 ..]);
    item.keys = keys;
}

fn enableKey(a: Allocator, item: *Provider, key_id: u32, enabled: bool) !void {
    const i = try keyIndex(item.keys, key_id);
    const keys = try a.dupe(Key, item.keys);
    keys[i].enabled = enabled;
    item.keys = keys;
}
