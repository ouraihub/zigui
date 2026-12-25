//! Versioned inventory reads and the single locked, atomic write transaction.
const std = @import("std");
const types = @import("../inventory/types.zig");
const mutations = @import("../mutations/mutations.zig");
const validation = @import("../inventory/validation.zig");
const vault = @import("vault.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Key = types.Key;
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
const config_name = "providers.json";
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

const LegacyStore = struct {
    version: u32,
    revision: u64,
    next_id: u32,
    providers: []const struct {
        id: u32,
        name: []const u8,
        enabled: bool = false,
        lines: []const []const u8,
        models: []const []const u8 = &.{},
        key: []const u8 = "",
    },
};

const parse_options: std.json.ParseOptions = .{ .max_value_len = vault.max_ciphertext_bytes };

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
    const lock = try dir.createFile(io, lock_name, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .resolve_beneath = true,
    });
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
    // Reads are side-effect free: the next successful mutation commits v2.
    const stored = switch (try readVersion(scratch, bytes)) {
        1 => try migrateV1(a, bytes),
        store_version => try std.json.parseFromSliceLeaky(Store, a, bytes, .{
            .max_value_len = @max(validation.max_avatar_bytes, vault.max_ciphertext_bytes),
        }),
        else => return error.UnsupportedProviderConfigVersion,
    };
    try validateStore(scratch, stored);
    return stored;
}

/// Only scan as far as the version to pick a strict schema for the full parse.
fn readVersion(scratch: Allocator, bytes: []const u8) !u32 {
    var scanner = std.json.Scanner.initCompleteInput(scratch, bytes);
    defer scanner.deinit();
    if ((try scanner.next()) != .object_begin) return error.InvalidProviderConfig;
    while (true) {
        const field = try scanner.nextAllocMax(scratch, .alloc_if_needed, vault.max_ciphertext_bytes);
        defer if (field == .allocated_string) scratch.free(field.allocated_string);
        const name = switch (field) {
            inline .string, .allocated_string => |text| text,
            else => return error.InvalidProviderConfig,
        };
        if (std.mem.eql(u8, name, "version")) return std.json.innerParse(u32, scratch, &scanner, parse_options);
        try scanner.skipValue();
    }
}

fn migrateV1(a: Allocator, bytes: []const u8) !Store {
    const legacy = try std.json.parseFromSliceLeaky(LegacyStore, a, bytes, parse_options);
    if (legacy.providers.len > max_providers) return error.InvalidProviderConfig;
    const items = try a.alloc(Provider, legacy.providers.len);
    var next_key_id: u32 = 1;
    for (legacy.providers, items) |prior, *item| {
        item.* = .{
            .id = prior.id,
            .name = prior.name,
            .enabled = prior.enabled,
            .lines = prior.lines,
            .models = prior.models,
        };
        if (prior.key.len != 0) {
            const keys = try a.alloc(Key, 1);
            keys[0] = .{ .id = next_key_id, .label = "", .enabled = true, .ciphertext = prior.key };
            item.keys = keys;
            next_key_id += 1;
        }
    }
    return .{
        .version = store_version,
        .revision = legacy.revision,
        .next_id = legacy.next_id,
        .next_key_id = next_key_id,
        .providers = items,
    };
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
