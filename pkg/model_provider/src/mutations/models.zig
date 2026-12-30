//! In-memory edits to ordered model rows, saved settings and sync provenance.
const std = @import("std");
const types = @import("../inventory/types.zig");
const validation = @import("../inventory/validation.zig");
const strings = @import("../inventory/strings.zig");
const Allocator = std.mem.Allocator;
const ModelEdit = types.ModelEdit;
const ModelSettings = types.ModelSettings;
const Provider = types.Provider;
const max_models = validation.max_models;

pub fn set(scratch: Allocator, a: Allocator, item: *Provider, models: []const []const u8) !void {
    if (!strings.equal(item.models, models)) {
        var retained = try modelIds(scratch, models);
        defer retained.deinit(scratch);
        item.models = try strings.clone(a, models);
        if (item.model_metadata) |*metadata| {
            var i: usize = 0;
            while (i < metadata.map.count()) {
                if (retained.contains(metadata.map.keys()[i])) {
                    i += 1;
                } else {
                    metadata.map.swapRemoveAt(i);
                }
            }
            if (metadata.map.count() == 0) item.model_metadata = null;
        }
    }
}

pub fn remove(scratch: Allocator, a: Allocator, item: *Provider, models: []const []const u8) !void {
    var requested = try modelIds(scratch, models);
    defer requested.deinit(scratch);
    try removeModels(a, item, requested, false);
}

pub fn setPurpose(a: Allocator, item: *Provider, model: ModelEdit) !void {
    try validation.model(model.id);
    const id = item.models[strings.indexOf(item.models, model.id) orelse return error.ProviderModelNotFound];
    var settings = item.modelSettings(id);
    settings.purpose = model.purpose;
    try saveModelMetadata(a, item, id, .fromSettings(settings, item.isSyncedModel(id)));
}

const ModelIds = std.StringHashMapUnmanaged(void);

fn modelIds(scratch: Allocator, models: []const []const u8) !ModelIds {
    var ids: ModelIds = .empty;
    errdefer ids.deinit(scratch);
    if (models.len > max_models) return error.ProviderModelLimit;
    try ids.ensureTotalCapacity(scratch, @intCast(models.len));
    for (models) |id| try addModelId(&ids, id);
    return ids;
}

fn addModelId(ids: *ModelIds, id: []const u8) !void {
    try validation.model(id);
    if (ids.getOrPutAssumeCapacity(id).found_existing) return error.DuplicateModelId;
}

fn saveModelMetadata(a: Allocator, item: *Provider, id: []const u8, metadata: types.ModelMetadata) !void {
    if (item.model_metadata == null) item.model_metadata = .{};
    try item.model_metadata.?.map.put(a, id, metadata);
}

pub fn saveSettings(a: Allocator, item: *Provider, model_id: []const u8, settings: ModelSettings, create: bool) !void {
    try validation.model(model_id);
    const existing = strings.indexOf(item.models, model_id);
    if (create) {
        if (existing != null) return error.DuplicateModelId;
        if (item.models.len >= max_models) return error.ProviderModelLimit;
    } else if (existing == null) return error.ProviderModelNotFound;
    try validation.modelSettings(settings);

    var saved = types.ModelMetadata.fromSettings(settings, !create and item.isSyncedModel(model_id));
    saved.name = try a.dupe(u8, saved.name);
    saved.group = try a.dupe(u8, saved.group);
    const id = if (existing) |index| item.models[index] else blk: {
        const models = try a.alloc([]const u8, item.models.len + 1);
        @memcpy(models[0..item.models.len], item.models);
        const new_id = try a.dupe(u8, model_id);
        models[item.models.len] = new_id;
        item.models = models;
        break :blk new_id;
    };
    try saveModelMetadata(a, item, id, saved);
}

pub fn sync(scratch: Allocator, a: Allocator, item: *Provider, edits: []const ModelEdit, add: bool) !void {
    if (edits.len == 0) return;
    if (edits.len > max_models) return error.ProviderModelLimit;
    var requested: ModelIds = .empty;
    defer requested.deinit(scratch);
    try requested.ensureTotalCapacity(scratch, @intCast(edits.len));
    for (edits) |edit| try addModelId(&requested, edit.id);
    if (!add) return removeModels(a, item, requested, true);

    // A repeated add must not change either provenance or saved purpose.
    for (item.models) |id| _ = requested.remove(id);
    if (requested.count() == 0) return;
    const len = item.models.len + requested.count();
    if (len > max_models) return error.ProviderModelLimit;
    const models = try a.alloc([]const u8, len);
    @memcpy(models[0..item.models.len], item.models);
    var i = item.models.len;
    for (edits) |edit| {
        if (!requested.contains(edit.id)) continue;
        const id = try a.dupe(u8, edit.id);
        models[i] = id;
        i += 1;
        try saveModelMetadata(a, item, id, .{ .purpose = edit.purpose, .synced = true });
    }
    item.models = models;
}

fn removeModels(a: Allocator, item: *Provider, requested: ModelIds, synced_only: bool) !void {
    if (requested.count() == 0) return;
    var kept: ?[][]const u8 = null;
    var len: usize = 0;
    for (item.models, 0..) |id, i| {
        if (requested.contains(id) and (!synced_only or item.isSyncedModel(id))) {
            if (kept == null) {
                kept = try a.alloc([]const u8, item.models.len - 1);
                @memcpy(kept.?[0..i], item.models[0..i]);
                len = i;
            }
            if (item.model_metadata) |*metadata| _ = metadata.map.swapRemove(id);
        } else if (kept) |models| {
            models[len] = id;
            len += 1;
        }
    }
    if (kept) |models| item.models = models[0..len];
    if (item.model_metadata) |metadata| {
        if (metadata.map.count() == 0) item.model_metadata = null;
    }
}
