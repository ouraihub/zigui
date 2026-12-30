//! Versioned inventory reads and the single locked, atomic write transaction.
const std = @import("std");
const types = @import("../inventory/types.zig");
const mutations = @import("../mutations/mutations.zig");
const validation = @import("../inventory/validation.zig");
const vault = @import("vault.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Mutation = types.Mutation;
const Provider = types.Provider;
const Snapshot = types.Snapshot;
const Store = types.Store;
const max_providers = types.max_providers;
const max_keys = types.max_keys;
const presets = types.presets;

const first_custom_id = 4;
const store_version = 2;
const max_config_bytes = 4 * 1024 * 1024;
const config_name = "model-providers.json";
const lock_name = "providers.lock";

const preset_lines: [presets.len][1][]const u8 = init: {
    var lines: [presets.len][1][]const u8 = undefined;
    for (presets, 0..) |item, i| lines[i] = .{item.base_url};
    break :init lines;
};

const initial_providers: [presets.len]Provider = init: {
    var items: [presets.len]Provider = undefined;
    for (presets, 0..) |item, i| items[i] = .{
        .id = item.id,
        .name = item.name,
        .lines = &preset_lines[i],
    };
    break :init items;
};

pub fn load(gpa: Allocator, io: Io, dir: Io.Dir) !Snapshot {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const store = try read(gpa, arena.allocator(), io, dir);
    return .{ .arena = arena, .providers = store.providers, .revision = store.revision };
}

/// Locks, reads, validates, writes atomically and returns the exact committed snapshot.
/// Prefer `mutateAtRevision` for an edit derived from a previously loaded snapshot.
pub fn mutate(gpa: Allocator, io: Io, dir: Io.Dir, change: Mutation) !Snapshot {
    return update(gpa, io, dir, null, change);
}

/// Also rejects stale edits or asynchronous model sync results, without writing anything.
pub fn mutateAtRevision(gpa: Allocator, io: Io, dir: Io.Dir, expected_revision: u64, change: Mutation) !Snapshot {
    return update(gpa, io, dir, expected_revision, change);
}

fn update(gpa: Allocator, io: Io, dir: Io.Dir, expected_revision: ?u64, change: Mutation) !Snapshot {
    // Keep one lock across the read, revision check, mutation and atomic replacement.
    const lock = try @import("zigui_base").file_lock.acquire(io, dir, lock_name);
    defer lock.close(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var store = try read(gpa, a, io, dir);
    if (expected_revision) |expected| if (expected != store.revision) return error.StaleRevision;
    try mutations.apply(gpa, a, &store, change, vault.authenticateCiphertext);
    store.revision = std.math.add(u64, store.revision, 1) catch return error.ProviderRevisionLimit;
    const bytes = try std.json.Stringify.valueAlloc(gpa, store, .{ .emit_null_optional_fields = false });
    defer gpa.free(bytes);
    if (bytes.len > max_config_bytes) return error.ProviderConfigTooLarge;
    var atomic = try dir.createFileAtomic(io, config_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
    return .{ .arena = arena, .providers = store.providers, .revision = store.revision };
}

fn read(scratch: Allocator, a: Allocator, io: Io, dir: Io.Dir) !Store {
    const file = dir.openFile(io, config_name, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return .{
            .version = store_version,
            .revision = 0,
            .next_id = first_custom_id,
            .next_key_id = 1,
            .providers = &initial_providers,
        },
        else => return err,
    };
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidProviderConfig;
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = reader.interface.allocRemaining(a, .limited(max_config_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.ProviderConfigTooLarge,
        else => return err,
    };
    const stored = try std.json.parseFromSliceLeaky(Store, a, bytes, .{
        .max_value_len = @max(validation.max_avatar_bytes, vault.max_ciphertext_bytes),
    });
    if (stored.version != store_version) return error.UnsupportedProviderConfigVersion;
    try validateStore(scratch, stored);
    return stored;
}

fn validateStore(scratch: Allocator, stored: Store) !void {
    if (stored.providers.len > max_providers or stored.next_id < first_custom_id or stored.next_key_id == 0)
        return error.InvalidProviderConfig;
    var key_ids: [max_providers * max_keys]u32 = undefined;
    var key_count: usize = 0;
    for (stored.providers, 0..) |item, i| {
        if (item.id == 0 or item.id >= stored.next_id) return error.InvalidProviderConfig;
        for (stored.providers[0..i]) |prior| if (prior.id == item.id) return error.InvalidProviderConfig;
        try validation.name(item.name);
        try validation.avatar(scratch, item.avatar);
        try validation.lines(item.lines);
        try validation.lineMetadata(item);
        try validation.modelMetadata(scratch, item);
        if (item.lines.len == 0 and (item.enabled or item.keys.len != 0)) return error.InvalidProviderLines;
        if (item.keys.len > max_keys) return error.ProviderKeyLimit;
        for (item.keys) |key| {
            if (key.id == 0 or key.id >= stored.next_key_id) return error.InvalidProviderConfig;
            try validation.keyLabel(key.label);
            try vault.validateCiphertext(key.ciphertext);
            key_ids[key_count] = key.id;
            key_count += 1;
        }
    }
    if (key_count < 2) return;
    const ids = key_ids[0..key_count];
    std.mem.sort(u32, ids, {}, std.sort.asc(u32));
    for (ids[1..], ids[0 .. ids.len - 1]) |id, prior| {
        if (id == prior) return error.InvalidProviderConfig;
    }
}
