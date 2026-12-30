//! Owns provider configuration, probe scheduling, and discovery selection sessions.
const std = @import("std");
const api = @import("autocode_model_services_contract");
const provider = @import("zigui_model_provider");
const base = @import("zigui_base");
const Job = @import("probe.zig").Job;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_lines = provider.max_lines;
pub const max_keys = provider.max_keys;
pub const max_key_bytes = provider.max_key_bytes;
pub const max_models = provider.max_models;
pub const modelGroup = provider.modelGroup;
pub const presets = provider.presets;

pub fn previewRoute(a: Allocator, url: []const u8, protocol: api.Protocol) ?[]const u8 {
    return provider.modelsUrl(a, url, providerProtocol(protocol)) catch null;
}

fn providerProtocol(protocol: api.Protocol) provider.Protocol {
    return switch (protocol) {
        inline else => |value| @field(provider.Protocol, @tagName(value)),
    };
}

fn contractProtocol(protocol: provider.Protocol) api.Protocol {
    return switch (protocol) {
        inline else => |value| @field(api.Protocol, @tagName(value)),
    };
}

pub fn candidatePurpose(id: []const u8) api.Purpose {
    return mapPurpose(api.Purpose, provider.inferModelPurpose(id));
}

fn errorsOf(comptime function: anytype) type {
    const result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    return @typeInfo(result).error_union.error_set;
}

pub const CommandError = errorsOf(provider.mutateAtRevision) || errorsOf(provider.seal) || errorsOf(Job.start) || error{
    StorageUnavailable,
    NotFound,
    CannotDeletePreset,
};

pub const Service = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    stored: ?provider.Snapshot = null,
    retired: ?provider.Snapshot = null,
    job: ?*Job = null,
    discovery: ?Discovery = null,
    retired_models: ?[]const []const u8 = null,
    checks: [max_keys]api.KeyCheck = undefined,
    launch_cursors: [64]Cursor = @splat(.{}),

    const Cursor = struct { id: u32 = 0, next: usize = 0 };
    const Discovery = struct { target: api.Target, revision: u64, models: []const []const u8 };

    /// The allocator and I/O implementation must also be usable by probe workers.
    pub fn init(gpa: Allocator, io: Io, dir: Io.Dir) Service {
        return .{ .gpa = gpa, .io = io, .dir = dir, .stored = provider.load(gpa, io, dir) catch null };
    }

    pub fn deinit(self: *Service) void {
        self.stop();
        if (self.stored) |*stored| stored.deinit();
        self.retire();
    }

    pub fn stop(self: *Service) void {
        if (self.job) |job| {
            self.job = null;
            job.cancel();
            job.close();
        }
        self.clearDiscovery();
    }

    pub fn clearDiscovery(self: *Service) void {
        const session = self.discovery orelse return;
        if (self.retired_models == null) {
            self.retired_models = session.models;
        } else provider.freeModels(self.gpa, session.models);
        self.discovery = null;
    }

    /// Release the previous frame's storage after its last borrower has finished.
    pub fn retire(self: *Service) void {
        if (self.retired) |*old| old.deinit();
        self.retired = null;
        if (self.retired_models) |models| provider.freeModels(self.gpa, models);
        self.retired_models = null;
    }

    pub fn isReady(self: *const Service) bool {
        return self.stored != null;
    }

    pub fn revision(self: *const Service) ?u64 {
        return if (self.stored) |stored| stored.revision else null;
    }

    pub fn discoveryTarget(self: *const Service) ?api.Target {
        return if (self.discovery) |session| session.target else null;
    }

    pub fn candidates(self: *const Service) []const []const u8 {
        return if (self.discovery) |session| session.models else &.{};
    }

    /// Allocate projection arrays with a caller-owned arena. Their strings and lines
    /// borrow the underlying snapshot, retained across a commit until `retire`.
    pub fn catalog(self: *const Service, a: Allocator) Allocator.Error![]const api.Provider {
        const raw = self.rows();
        const projected = try a.alloc(api.Provider, raw.len);
        for (raw, projected) |item, *row| {
            const keys = try a.alloc(api.Key, item.keys.len);
            for (item.keys, keys) |key, *dest| dest.* = .{ .id = key.id, .label = key.label, .enabled = key.enabled };
            const models = try a.alloc(api.Model, item.models.len);
            for (item.models, models) |id, *dest| dest.* = .{
                .id = id,
                .settings = mapSettings(api.ModelSettings, item.modelSettings(id)),
                .synced = item.isSyncedModel(id),
            };
            const names = if (item.line_names != null) names: {
                const entries = try a.alloc([]const u8, item.lines.len);
                for (entries, 0..) |*name, index| name.* = item.lineName(index);
                break :names entries;
            } else &.{};
            const protocols = try a.alloc(api.Protocol, item.lines.len);
            for (protocols, 0..) |*protocol, index| protocol.* = contractProtocol(item.lineProtocol(index));
            const preferred = provider.preset(item.id) != null;
            row.* = .{
                .id = item.id,
                .name = item.name,
                .avatar = item.avatar,
                .enabled = item.enabled,
                .preferred = preferred,
                .can_delete = !preferred,
                .has_key_site = preferred,
                .lines = item.lines,
                .line_names = names,
                .line_protocols = protocols,
                .models = models,
                .keys = keys,
                .available = self.launch(item, 0, null) != null,
            };
        }
        return projected;
    }

    pub fn endpoint(self: *const Service, observed_revision: u64, target: api.Target) ![]const u8 {
        const current = self.revision() orelse return error.StorageUnavailable;
        if (observed_revision != current) return error.StaleRevision;
        return (try self.routeProvider(target)).lines[target.index];
    }

    pub fn keySite(self: *const Service, id: u32) ?[]const u8 {
        const preset = provider.preset(id) orelse return null;
        if (self.find(id) == null) return null;
        return preset.api_key_url;
    }

    pub fn readKey(self: *const Service, target: api.KeyTarget, primary_only: bool) !api.Secret {
        const item = self.find(target.id) orelse return error.ProviderNotFound;
        const key = if (primary_only) primary: {
            const first = item.enabledKey(0) orelse if (item.keys.len != 0) item.keys[0] else return error.ProviderKeyNotFound;
            if (first.id != target.key_id) return error.ProviderKeyNotFound;
            break :primary first;
        } else for (item.keys) |key| {
            if (key.id == target.key_id) break key;
        } else return error.ProviderKeyNotFound;
        return .{ .allocator = self.gpa, .bytes = try provider.unseal(self.gpa, key.ciphertext) };
    }

    /// Borrows launch data including a sealed credential from the current snapshot.
    /// An explicit model must still be a listed chat model; never fall back from it.
    pub fn source(self: *const Service, id: u32, model: ?[]const u8) ?api.LaunchSource {
        const item = self.find(id) orelse return null;
        for (self.launch_cursors) |cursor| {
            if (cursor.id == id) return self.launch(item, cursor.next, model);
        }
        return self.launch(item, 0, model);
    }

    pub fn advanceKey(self: *Service, id: u32) void {
        if (self.find(id) == null) return;
        for (&self.launch_cursors) |*cursor| if (cursor.id == id) {
            cursor.next +%= 1;
            return;
        };
        for (&self.launch_cursors) |*cursor| if (cursor.id == 0 or self.find(cursor.id) == null) {
            cursor.* = .{ .id = id, .next = 1 };
            return;
        };
        unreachable; // Provider inventory has the same 64-provider bound.
    }

    pub fn execute(self: *Service, observed_revision: u64, command: api.Command, waker: base.Waker) CommandError!api.Outcome {
        if (command == .cancel_probe) {
            self.stop();
            return .canceled;
        }
        const current = self.revision() orelse return error.StorageUnavailable;
        if (observed_revision != current) return error.StaleRevision;
        if (self.job != null) return .unchanged;

        var model_ids: [max_models][]const u8 = undefined;
        var ciphertext: ?[]u8 = null;
        defer if (ciphertext) |bytes| self.gpa.free(bytes);
        var new_line: [1][]const u8 = undefined;
        const change: provider.Mutation = switch (command) {
            .cancel_probe => unreachable,
            .create => |x| blk: {
                const has_url = std.mem.trim(u8, x.url, " \t\r\n").len != 0;
                if (x.key) |key| {
                    if (!has_url) return error.InvalidProviderLines;
                    ciphertext = try provider.seal(self.gpa, key);
                }
                new_line[0] = x.url;
                break :blk .{ .add = .{
                    .name = x.name,
                    .lines = if (has_url) &new_line else &.{},
                    .protocol = providerProtocol(x.protocol),
                    .ciphertext = ciphertext,
                    .avatar = x.avatar,
                } };
            },
            .rename => |x| .{ .edit = .{ .id = x.id, .draft = .{
                .name = x.name,
                .lines = (self.find(x.id) orelse return error.ProviderNotFound).lines,
            } } },
            .delete => |id| blk: {
                if (provider.preset(id) != null) return error.CannotDeletePreset;
                break :blk .{ .remove = id };
            },
            .enable => |x| .{ .set_enabled = .{ .id = x.id, .enabled = x.enabled } },
            .save_key => |x| blk: {
                if (x.key) |key| ciphertext = try provider.seal(self.gpa, key);
                break :blk .{ .save_key = .{ .id = x.id, .key_id = x.key_id, .label = x.label, .ciphertext = ciphertext } };
            },
            .test_key => |x| {
                const target: api.Target = .{ .id = x.id, .index = x.index };
                _ = try self.routeProvider(target);
                ciphertext = try provider.seal(self.gpa, x.key);
                try self.commit(current, .{ .save_key = .{ .id = x.id, .key_id = null, .label = "", .ciphertext = ciphertext } });
                self.clearDiscovery();
                return self.startProbe(self.revision().?, target, .detect, waker);
            },
            .remove_key => |x| .{ .remove_key = .{ .id = x.id, .key_id = x.key_id } },
            .enable_key => |x| .{ .enable_key = .{ .id = x.id, .key_id = x.key_id, .enabled = x.enabled } },
            .save_line => |x| .{ .save_line = .{
                .id = x.id,
                .index = x.index,
                .name = x.name,
                .url = x.url,
                .protocol = if (x.protocol) |protocol| providerProtocol(protocol) else null,
            } },
            .remove_line => |x| .{ .remove_line = .{ .id = x.id, .index = x.index } },
            .detect, .sync => |x| return self.startProbe(current, x, if (command == .sync) .sync else .detect, waker),
            .save_model => |x| .{ .model_settings = .{
                .id = x.id,
                .model_id = x.model_id,
                .settings = mapSettings(provider.ModelSettings, x.settings),
                .create = x.create,
            } },
            .remove_model => |x| blk: {
                model_ids[0] = x.model;
                break :blk .{ .remove_models = .{ .id = x.id, .models = model_ids[0..1] } };
            },
            .remove_model_group => |x| blk: {
                const item = self.find(x.id) orelse return error.ProviderNotFound;
                var len: usize = 0;
                for (item.models) |id| if (std.mem.eql(u8, item.modelGroupName(id), x.group)) {
                    model_ids[len] = id;
                    len += 1;
                };
                if (len == 0) return .unchanged;
                break :blk .{ .remove_models = .{ .id = x.id, .models = model_ids[0..len] } };
            },
            .pick_models => |x| return self.pickModels(current, x.target, x.selection),
        };
        try self.commit(current, change);
        self.clearDiscovery();
        const raw = self.rows();
        return .{ .saved = if (command == .create) raw[raw.len - 1].id else null };
    }

    /// Consume the completed job once. Detection checks are overwritten by the
    /// next detection result. Cleared candidate strings are retained until `retire`.
    pub fn poll(self: *Service) ?api.ProbeResult {
        const job = self.job orelse return null;
        if (!job.isComplete()) return null;
        self.job = null;
        defer job.close();
        if (self.revision() != job.revision) return null;
        var result: api.ProbeResult = .{ .target = job.target, .revision = job.revision, .result = undefined };
        switch (job.mode) {
            .detect => {
                const checks = self.checks[0..job.check_len];
                @memcpy(checks, job.checks[0..job.check_len]);
                result.result = .{ .detected = checks };
            },
            .sync => if (job.models) |models| {
                self.discovery = .{ .target = job.target, .revision = job.revision, .models = models };
                job.models = null;
                result.result = .{ .candidates = models };
            } else {
                result.result = if (job.tls_failed) .tls_failed else .request_failed;
            },
        }
        return result;
    }

    fn rows(self: *const Service) []const provider.Provider {
        return if (self.stored) |stored| stored.providers else &.{};
    }

    fn find(self: *const Service, id: u32) ?provider.Provider {
        for (self.rows()) |item| if (item.id == id) return item;
        return null;
    }

    fn routeProvider(self: *const Service, target: api.Target) error{ ProviderNotFound, ProviderLineNotFound }!provider.Provider {
        const item = self.find(target.id) orelse return error.ProviderNotFound;
        if (target.index >= item.lines.len) return error.ProviderLineNotFound;
        return item;
    }

    fn startProbe(self: *Service, current: u64, target: api.Target, mode: Job.Mode, waker: base.Waker) CommandError!api.Outcome {
        const item = try self.routeProvider(target);
        self.job = try Job.start(self.gpa, self.io, waker, target, current, mode, item.lines[target.index], item.lineProtocol(target.index), item.keys);
        self.clearDiscovery();
        return .probing;
    }

    fn commit(self: *Service, current: u64, change: provider.Mutation) CommandError!void {
        const next = try provider.mutateAtRevision(self.gpa, self.io, self.dir, current, change);
        // Keep the frame's snapshot alive, including when a command follows an
        // inline edit within the same frame. Intermediate snapshots are not published.
        if (self.retired == null) {
            self.retired = self.stored;
        } else self.stored.?.deinit();
        self.stored = next;
    }

    fn pickModels(self: *Service, current: u64, target: api.Target, selection: api.Selection) CommandError!api.Outcome {
        const session = self.discovery orelse return error.NotFound;
        if (session.target.id != target.id or session.target.index != target.index) return error.NotFound;
        if (session.revision != current) return error.StaleRevision;
        const item = try self.routeProvider(target);
        var edits: [max_models]provider.ModelEdit = undefined;
        const change: provider.Mutation = switch (selection) {
            .purpose => |edit| blk: {
                if (indexOf(session.models, edit.id) == null) return error.NotFound;
                if (indexOf(item.models, edit.id) == null) return error.ProviderModelNotFound;
                const model = mapEdit(edit);
                if (item.modelPurpose(model.id) == model.purpose) return .unchanged;
                break :blk .{ .model_purpose = .{ .id = target.id, .model = model } };
            },
            .toggle, .bulk => blk: {
                var single: [1]api.ModelEdit = undefined;
                const models, const add = switch (selection) {
                    .toggle => |x| single_edit: {
                        single[0] = x.model;
                        break :single_edit .{ @as([]const api.ModelEdit, &single), x.add };
                    },
                    .bulk => |x| .{ x.models, x.add },
                    .purpose => unreachable,
                };
                if (models.len > max_models) return error.ProviderModelLimit;
                var seen: std.StaticBitSet(max_models) = .empty;
                var len: usize = 0;
                for (models) |edit| {
                    const i = indexOf(session.models, edit.id) orelse return error.NotFound;
                    if (seen.isSet(i)) return error.DuplicateModelId;
                    seen.set(i);
                    if (add and indexOf(item.models, edit.id) != null) continue;
                    // The candidate picker may not remove manually saved rows.
                    if (!add and !item.isSyncedModel(edit.id)) continue;
                    edits[len] = mapEdit(edit);
                    len += 1;
                }
                if (len == 0) return .unchanged;
                break :blk .{ .sync_models = .{ .id = target.id, .models = edits[0..len], .add = add } };
            },
        };
        try self.commit(current, change);
        // This commit was based on the same discovery result; keep the session
        // reusable, but require the next edit to observe the newly committed revision.
        self.discovery.?.revision = self.revision().?;
        return .synced;
    }

    fn launch(
        self: *const Service,
        item: provider.Provider,
        key_ordinal: usize,
        selected: ?[]const u8,
    ) ?api.LaunchSource {
        if (!item.enabled or item.lines.len == 0) return null;
        const model = if (selected) |id|
            item.models[indexOf(item.models, id) orelse return null]
        else
            item.firstChatModel() orelse return null;
        const settings = item.modelSettings(model);
        if (settings.purpose != .chat) return null;
        const key = item.enabledKey(key_ordinal) orelse return null;
        const target = provider.selection.resolve(.{
            .revision = self.revision() orelse return null,
            .binding = .{ .file = .{ .provider_id = item.id, .key_id = key.id } },
            .url = item.lines[0],
            .protocol = item.lineProtocol(0),
            .model = model,
        }, .{
            .features = .{
                .tools = settings.tools,
                .vision = settings.vision,
                .reasoning = settings.reasoning,
            },
            .efforts = @intCast(settings.efforts),
        }, null, .empty) catch return null;
        return .{
            .id = item.id,
            .name = item.name,
            .url = target.route.url,
            .model = target.route.model,
            .key = key.ciphertext,
            .protocol = contractProtocol(target.route.protocol),
            .reasoning = target.profile.features.reasoning orelse false,
            .tools = target.profile.features.tools orelse false,
            .efforts = target.profile.efforts orelse 0,
        };
    }
};

fn indexOf(strings: []const []const u8, target: []const u8) ?usize {
    for (strings, 0..) |id, i| if (std.mem.eql(u8, id, target)) return i;
    return null;
}

fn mapPurpose(comptime T: type, purpose: anytype) T {
    return switch (purpose) {
        inline else => |tag| @field(T, @tagName(tag)),
    };
}

fn mapSettings(comptime T: type, source_settings: anytype) T {
    return .{
        .name = source_settings.name,
        .group = source_settings.group,
        .purpose = mapPurpose(@FieldType(T, "purpose"), source_settings.purpose),
        .vision = source_settings.vision,
        .reasoning = source_settings.reasoning,
        .tools = source_settings.tools,
        .efforts = source_settings.efforts,
    };
}

fn mapEdit(edit: api.ModelEdit) provider.ModelEdit {
    return .{ .id = edit.id, .purpose = mapPurpose(provider.Purpose, edit.purpose) };
}

test {
    _ = @import("service_test.zig");
}
