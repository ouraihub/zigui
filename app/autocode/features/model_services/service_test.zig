//! Headless use-case tests using an isolated provider store.
const std = @import("std");
const api = @import("autocode_model_services_contract");
const provider = @import("zigui_model_provider");
const base = @import("zigui_base");
const Service = @import("service.zig").Service;

fn testWaker(service: *Service) base.Waker {
    return .{ .ptr = service, .wakeFn = struct {
        fn wake(_: *anyopaque) void {}
    }.wake };
}

test "create persists the route, avatar and sealed key in one revision" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const before = service.revision().?;
    const url = "https://example.test/gateway";
    const key = "fixture-create-key";
    const avatar = "png:iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=";
    const outcome = try service.execute(before, .{ .create = .{
        .name = "Custom",
        .url = url,
        .protocol = .anthropic_messages,
        .key = key,
        .avatar = avatar,
    } }, testWaker(&service));
    const id = outcome.saved.?;
    var reloaded = Service.init(t.allocator, t.io, tmp.dir);
    defer reloaded.deinit();
    try t.expectEqual(before + 1, reloaded.revision().?);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const catalog = try reloaded.catalog(arena.allocator());
    const row = catalog[catalog.len - 1];
    try t.expectEqual(id, row.id);
    try t.expectEqualStrings("Custom", row.name);
    try t.expectEqualStrings(avatar, row.avatar.?);
    try t.expectEqualSlices(api.Protocol, &.{.anthropic_messages}, row.line_protocols);
    try t.expectEqualStrings(url, row.lines[0]);
    try t.expectEqual(@as(usize, 1), row.keys.len);
    var secret = try reloaded.readKey(.{ .id = id, .key_id = row.keys[0].id }, true);
    defer secret.deinit();
    try t.expectEqualStrings(key, secret.bytes);
    {
        const file = try tmp.dir.openFile(t.io, "model-providers.json", .{});
        defer file.close(t.io);
        var buffer: [1024]u8 = undefined;
        var reader = file.reader(t.io, &buffer);
        const bytes = try reader.interface.allocRemaining(arena.allocator(), .limited(16 * 1024));
        try t.expect(std.mem.indexOf(u8, bytes, key) == null);
    }

    const revision = reloaded.revision().?;
    try t.expectError(error.ClearKeyBeforeChangingLines, reloaded.execute(revision, .{ .save_line = .{
        .id = id,
        .index = 0,
        .url = "https://example.test:444/gateway",
    } }, testWaker(&reloaded)));
    _ = try reloaded.execute(revision, .{ .save_line = .{
        .id = id,
        .index = 0,
        .url = "https://EXAMPLE.TEST:443/other-path",
    } }, testWaker(&reloaded));
}

test "invalid create leaves the stored inventory and revision unchanged" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const wake = testWaker(&service);
    const saved = try service.execute(service.revision().?, .{ .create = .{
        .name = "Offline",
        .url = " \t",
        .avatar = "siliconflow",
    } }, wake);
    const before = service.revision().?;
    try t.expectError(error.InvalidProviderLines, service.execute(before, .{ .create = .{ .name = "No route", .key = "fixture-key" } }, wake));
    try t.expectError(error.InvalidProviderUrl, service.execute(before, .{ .create = .{ .name = "Bad route", .url = "not-a-url", .key = "fixture-key" } }, wake));
    try t.expectError(error.InvalidProviderKey, service.execute(before, .{ .create = .{ .name = "Bad key", .url = "https://example.test", .key = "key with spaces" } }, wake));
    try t.expectError(error.InvalidProviderAvatar, service.execute(before, .{ .create = .{ .name = "Bad avatar", .url = "https://example.test", .key = "fixture-key", .avatar = "png:broken" } }, wake));
    try t.expectEqual(before, service.revision().?);
    var disk = try provider.load(t.allocator, t.io, tmp.dir);
    defer disk.deinit();
    try t.expectEqual(before, disk.revision);
    try t.expectEqual(provider.presets.len + 1, disk.providers.len);
    const row = disk.providers[disk.providers.len - 1];
    try t.expectEqual(saved.saved.?, row.id);
    try t.expectEqualStrings("siliconflow", row.avatar.?);
    try t.expect(!row.enabled and row.lines.len == 0 and row.keys.len == 0);
}

test "last route cannot be removed" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const preset = provider.presets[0];
    const endpoint = "https://example.test/v1";
    const waker = testWaker(&service);
    _ = try service.execute(service.revision().?, .{ .save_line = .{ .id = preset.id, .index = null, .url = endpoint } }, waker);
    _ = try service.execute(service.revision().?, .{ .remove_line = .{ .id = preset.id, .index = 0 } }, waker);
    const current = service.revision().?;
    try t.expectError(error.CannotRemoveLastProviderLine, service.execute(current, .{ .remove_line = .{ .id = preset.id, .index = 0 } }, waker));
    try t.expectEqual(current, service.revision().?);
    var disk = try provider.load(t.allocator, t.io, tmp.dir);
    defer disk.deinit();
    try t.expectEqual(current, disk.revision);
    try t.expectEqual(@as(usize, 1), disk.providers[0].lines.len);
    try t.expectEqualStrings(endpoint, disk.providers[0].lines[0]);
}

test "stale revision rejects commands before route lookup; cancel ignores revision" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const preset = provider.presets[0];
    const target: api.Target = .{ .id = preset.id, .index = 1 };
    const waker = testWaker(&service);
    _ = try service.execute(service.revision().?, .{ .save_line = .{ .id = preset.id, .index = null, .url = "https://example.test/v1" } }, waker);
    const stale = service.revision().?;
    _ = try service.execute(stale, .{ .remove_line = .{ .id = preset.id, .index = 0 } }, waker);
    try t.expectError(error.StaleRevision, service.execute(stale, .{ .remove_line = target }, waker));
    try t.expectError(error.StaleRevision, service.execute(stale, .{ .detect = target }, waker));
    try t.expectError(error.StaleRevision, service.endpoint(stale, target));
    try t.expectError(error.ProviderLineNotFound, service.execute(service.revision().?, .{ .detect = target }, waker));
    try t.expectError(error.ProviderKeyMissing, service.execute(service.revision().?, .{ .sync = .{ .id = preset.id, .index = 0 } }, waker));
    try t.expect((try service.execute(stale, .cancel_probe, waker)) == .canceled);

    var external = try provider.mutate(t.allocator, t.io, tmp.dir, .{ .set_enabled = .{ .id = preset.id, .enabled = true } });
    defer external.deinit();
    const local = service.revision().?;
    try t.expectError(error.StaleRevision, service.execute(local, .{ .rename = .{ .id = preset.id, .name = "Stale writer" } }, waker));
    try t.expectEqual(local, service.revision().?);
}

fn installTestDiscovery(service: *Service, target: api.Target, ids: []const []const u8) !void {
    const models = try service.gpa.alloc([]const u8, ids.len);
    var len: usize = 0;
    errdefer {
        for (models[0..len]) |model| service.gpa.free(model);
        service.gpa.free(models);
    }
    for (ids, models) |id, *model| {
        model.* = try service.gpa.dupe(u8, id);
        len += 1;
    }
    service.discovery = .{ .target = target, .revision = service.revision().?, .models = models };
}

test "picker validates its route and all IDs and allows successive commits without removing manual models" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const target: api.Target = .{ .id = provider.presets[0].id, .index = 0 };
    const manual: api.ModelEdit = .{ .id = "manual-model", .purpose = .chat };
    const candidate: api.ModelEdit = .{ .id = "discovered-model", .purpose = .chat };
    const foreign: api.ModelEdit = .{ .id = "outside-directory", .purpose = .chat };
    const waker = testWaker(&service);
    _ = try service.execute(service.revision().?, .{ .save_model = .{ .id = target.id, .model_id = manual.id, .settings = .{}, .create = true } }, waker);
    try installTestDiscovery(&service, target, &.{ manual.id, candidate.id });
    const observed = service.revision().?;
    const add: api.Selection = .{ .toggle = .{ .model = candidate, .add = true } };
    const remove: api.Selection = .{ .bulk = .{ .models = &.{ manual, candidate }, .add = false } };
    try t.expectError(error.NotFound, service.execute(observed, .{ .pick_models = .{ .target = .{ .id = target.id, .index = 1 }, .selection = add } }, waker));
    try t.expectError(error.NotFound, service.execute(observed, .{ .pick_models = .{
        .target = target,
        .selection = .{ .bulk = .{ .models = &.{ candidate, foreign }, .add = true } },
    } }, waker));
    try t.expectError(error.DuplicateModelId, service.execute(observed, .{ .pick_models = .{
        .target = target,
        .selection = .{ .bulk = .{ .models = &.{ candidate, candidate }, .add = true } },
    } }, waker));
    try t.expectError(error.ProviderModelNotFound, service.execute(observed, .{ .pick_models = .{ .target = target, .selection = .{ .purpose = candidate } } }, waker));
    try t.expectEqual(observed, service.revision().?);
    try t.expect((try service.execute(observed, .{ .pick_models = .{ .target = target, .selection = add } }, waker)) == .synced);
    const retag: api.Selection = .{ .purpose = .{ .id = manual.id, .purpose = .image } };
    try t.expect((try service.execute(service.revision().?, .{ .pick_models = .{ .target = target, .selection = retag } }, waker)) == .synced);
    try t.expectError(error.StaleRevision, service.execute(observed, .{ .pick_models = .{ .target = target, .selection = remove } }, waker));
    try t.expect((try service.execute(service.revision().?, .{ .pick_models = .{ .target = target, .selection = remove } }, waker)) == .synced);
    const after_remove = service.revision().?;
    try t.expect((try service.execute(after_remove, .{ .pick_models = .{ .target = target, .selection = remove } }, waker)) == .unchanged);
    try t.expectEqual(after_remove, service.revision().?);
    var disk = try provider.load(t.allocator, t.io, tmp.dir);
    defer disk.deinit();
    try t.expectEqual(@as(usize, 1), disk.providers[0].models.len);
    try t.expectEqualStrings(manual.id, disk.providers[0].models[0]);
    try t.expectEqual(provider.Purpose.image, disk.providers[0].modelPurpose(manual.id));
    try t.expect(!disk.providers[0].isSyncedModel(manual.id));
    const borrowed = service.candidates();
    _ = try service.execute(after_remove, .{ .rename = .{ .id = target.id, .name = "New name" } }, waker);
    try t.expectEqual(@as(?api.Target, null), service.discoveryTarget());
    try t.expectEqualStrings(candidate.id, borrowed[1]);
    service.retire();
    try t.expectError(error.NotFound, service.execute(service.revision().?, .{ .pick_models = .{ .target = target, .selection = add } }, waker));
}

test "managed launch rejects removed and non-chat choices instead of falling back" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const id = provider.presets[0].id;
    const wake = testWaker(&service);
    _ = try service.execute(service.revision().?, .{ .save_line = .{
        .id = id,
        .index = 0,
        .url = "https://example.test/v1",
    } }, wake);
    _ = try service.execute(service.revision().?, .{ .enable = .{ .id = id, .enabled = true } }, wake);
    _ = try service.execute(service.revision().?, .{ .save_key = .{ .id = id, .key = "fixture-key" } }, wake);
    const models = [_]struct { id: []const u8, settings: api.ModelSettings }{
        .{ .id = "first-chat", .settings = .{} },
        .{ .id = "second-chat", .settings = .{ .reasoning = true, .efforts = 0b11000 } },
        .{ .id = "image-only", .settings = .{ .purpose = .image } },
    };
    for (models) |model| {
        _ = try service.execute(service.revision().?, .{ .save_model = .{
            .id = id,
            .model_id = model.id,
            .settings = model.settings,
            .create = true,
        } }, wake);
    }
    const picked = service.source(id, "second-chat") orelse return error.MissingSelectedModel;
    try t.expectEqualStrings("second-chat", picked.model);
    try t.expect(picked.reasoning and picked.efforts == 0b11000);
    try t.expect(service.source(id, "image-only") == null);
    _ = try service.execute(service.revision().?, .{ .remove_model = .{
        .id = id,
        .model = "second-chat",
    } }, wake);
    try t.expect(service.source(id, "second-chat") == null);
    try t.expect(service.source(id, null) != null);
}

test "detection and sync use each saved route protocol" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var wake: ProbeWake = .{};
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const target: api.Target = .{ .id = provider.presets[0].id, .index = 0 };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    var storage: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&storage, "http://127.0.0.1:{d}/gateway", .{listener.socket.address.getPort()});
    const waker: base.Waker = .{ .ptr = &wake, .wakeFn = ProbeWake.signal };
    _ = try service.execute(service.revision().?, .{ .save_line = .{ .id = target.id, .index = 0, .url = url } }, waker);
    _ = try service.execute(service.revision().?, .{ .save_key = .{ .id = target.id, .key = "synthetic-probe-key" } }, waker);
    for (std.enums.values(api.Protocol)) |protocol| {
        const revision = service.revision().?;
        _ = try service.execute(revision, .{ .save_line = .{ .id = target.id, .index = 0, .url = url, .protocol = protocol } }, waker);
        for ([_]api.Command{ .{ .detect = target }, .{ .sync = target } }) |command| {
            var server = try t.io.concurrent(serveProtocol, .{ &listener, protocol, .ok });
            defer _ = server.cancel(t.io) catch {};
            wake.event = .unset;
            try t.expect((try service.execute(service.revision().?, command, waker)) == .probing);
            try wake.event.waitTimeout(t.io, .{ .deadline = .fromNow(t.io, .{ .raw = .fromSeconds(5), .clock = .awake }) });
            try server.await(t.io);
            const probe = service.poll() orelse return error.MissingProbeResult;
            try t.expectEqual(target, probe.target);
            if (command == .detect) {
                try t.expect(probe.result == .detected);
                const checks = probe.result.detected;
                try t.expectEqual(@as(usize, 1), checks.len);
                try t.expect(checks[0].result == .success and checks[0].result.success == 1);
            } else {
                try t.expect(probe.result == .candidates);
                try t.expectEqual(@as(usize, 1), probe.result.candidates.len);
                try t.expectEqualStrings("probe-chat", probe.result.candidates[0]);
            }
        }
        service.retire();
    }
}

const ProbeWake = struct {
    event: std.Io.Event = .unset,

    fn signal(ptr: *anyopaque) void {
        const self: *ProbeWake = @ptrCast(@alignCast(ptr));
        self.event.set(std.testing.io);
    }
};

test "authentication errors expose only a check status, never upstream models or text" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var wake: ProbeWake = .{};
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    const waker: base.Waker = .{ .ptr = &wake, .wakeFn = ProbeWake.signal };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    var storage: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&storage, "http://127.0.0.1:{d}/gateway", .{
        listener.socket.address.getPort(),
    });
    const created = try service.execute(service.revision().?, .{ .create = .{
        .name = "Loopback",
        .url = url,
        .protocol = .openai_chat,
        .key = "synthetic-probe-key",
    } }, waker);
    const target: api.Target = .{ .id = created.saved.?, .index = 0 };
    const revision = service.revision().?;
    for ([_]std.http.Status{ .unauthorized, .forbidden }) |status| {
        for ([_]api.Command{ .{ .detect = target }, .{ .sync = target } }) |command| {
            var server = try t.io.concurrent(serveProtocol, .{ &listener, .openai_chat, status });
            defer _ = server.cancel(t.io) catch {};
            wake.event = .unset;
            try t.expect((try service.execute(revision, command, waker)) == .probing);
            const timeout = std.Io.Timeout{ .deadline = .fromNow(t.io, .{
                .raw = .fromSeconds(5),
                .clock = .awake,
            }) };
            try wake.event.waitTimeout(t.io, timeout);
            try server.await(t.io);
            const result = (service.poll() orelse return error.MissingProbeResult).result;
            if (command == .detect) {
                try t.expect(result == .detected);
                try t.expectEqual(1, result.detected.len);
                try t.expect(result.detected[0].result == .unauthorized);
            } else try t.expect(result == .request_failed);
            try t.expectEqual(0, service.candidates().len);
            try t.expectEqual(revision, service.revision().?);
            try t.expect(service.poll() == null);
        }
    }
}

test "sync never offers the first page when the continuation fails" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var service = Service.init(t.allocator, t.io, tmp.dir);
    defer service.deinit();
    var wake: ProbeWake = .{};
    const waker: base.Waker = .{ .ptr = &wake, .wakeFn = ProbeWake.signal };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(t.io, .{});
    defer listener.deinit(t.io);
    var storage: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&storage, "http://127.0.0.1:{d}/gateway", .{
        listener.socket.address.getPort(),
    });
    const created = try service.execute(service.revision().?, .{ .create = .{
        .name = "Paged",
        .url = url,
        .protocol = .anthropic_messages,
        .key = "synthetic-probe-key",
    } }, waker);
    const target: api.Target = .{ .id = created.saved.?, .index = 0 };
    const revision = service.revision().?;
    var server = try t.io.concurrent(serveBrokenListing, .{&listener});
    defer _ = server.cancel(t.io) catch {};
    try t.expect((try service.execute(revision, .{ .sync = target }, waker)) == .probing);
    try wake.event.waitTimeout(t.io, .{ .deadline = .fromNow(t.io, .{
        .raw = .fromSeconds(5),
        .clock = .awake,
    }) });
    const result = service.poll() orelse return error.MissingProbeResult;
    try t.expect(result.result == .request_failed);
    try t.expect(service.discoveryTarget() == null and service.candidates().len == 0);
    var disk = try provider.load(t.allocator, t.io, tmp.dir);
    defer disk.deinit();
    try t.expectEqual(revision, disk.revision);
    try server.await(t.io);
}

fn serveBrokenListing(listener: *std.Io.net.Server) !void {
    try servePage(listener, .anthropic_messages, .ok, "/gateway/v1/models",
        \\{"data":[{"id":"partial"}],"has_more":true,"last_id":"next"}
    );
    try servePage(listener, .anthropic_messages, .forbidden, "/gateway/v1/models?after_id=next", "");
}

fn serveProtocol(listener: *std.Io.net.Server, protocol: api.Protocol, status: std.http.Status) !void {
    const path = if (protocol == .openai_responses) "/gateway/models" else "/gateway/v1/models";
    const body = if (status == .ok)
        "{\"data\":[{\"id\":\"probe-chat\"}],\"has_more\":false}"
    else
        "{\"data\":[{\"id\":\"private-upstream-detail\"}],\"message\":\"synthetic-probe-key\"}";
    try servePage(listener, protocol, status, path, body);
}

fn servePage(
    listener: *std.Io.net.Server,
    protocol: api.Protocol,
    status: std.http.Status,
    path: []const u8,
    body: []const u8,
) !void {
    const t = std.testing;
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &input);
    var writer = stream.writer(t.io, &output);
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try t.expectEqual(.GET, request.head.method);
    try t.expectEqualStrings(path, request.head.target);
    var headers = request.iterateHeaders();
    var authorized = false;
    var version = false;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            try t.expect(protocol != .anthropic_messages);
            try t.expectEqualStrings("Bearer synthetic-probe-key", header.value);
            authorized = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-api-key")) {
            try t.expect(protocol == .anthropic_messages);
            try t.expectEqualStrings("synthetic-probe-key", header.value);
            authorized = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, "anthropic-version")) {
            try t.expectEqualStrings("2023-06-01", header.value);
            version = true;
        }
    }
    try t.expect(authorized);
    try t.expectEqual(protocol == .anthropic_messages, version);
    try request.respond(body, .{ .status = status, .keep_alive = false });
}
