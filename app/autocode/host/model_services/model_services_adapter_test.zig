//! End-to-end tests for the desktop model-services adapter and headless service.
const std = @import("std");
const base = @import("zigui_base");
const provider = @import("zigui_model_provider");
const Page = @import("autocode_shell").SettingsPage;
const ModelPage = @import("zigui_model_services_view").Page;
const Host = @import("model_services_adapter.zig").Host;
const Service = @import("autocode_model_services").Service;

test "invalid inline endpoint keeps the draft and defers navigation until a durable commit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var backend = Service.init(t.allocator, t.io, tmp.dir);
    defer backend.deinit();
    var host: Host = .{ .service = &backend };
    defer host.deinit();
    var page: Page = .{ .services = ModelPage.init(t.allocator) };
    defer page.deinit();
    const waker: base.Waker = .{ .ptr = &host, .wakeFn = struct {
        fn wake(_: *anyopaque) void {}
    }.wake };
    host.publish(&page);
    page.show(.services);
    const service = &page.services.?;
    const original = provider.presets[0];
    service.selected = original.id;
    service.inline_target = .{ .id = original.id, .index = 0 };

    try service.inline_endpoint.setText("not an endpoint");
    page.show(.partners);
    try t.expectEqual(.services, page.section);
    host.afterFrame(&page, waker, null);
    try t.expectEqual(.invalid_url, service.status);
    try t.expectEqual(.services, page.section);
    try t.expectEqualStrings("not an endpoint", service.inline_endpoint.text());
    try t.expectEqualStrings(original.base_url, try backend.endpoint(backend.revision().?, .{ .id = original.id, .index = 0 }));

    const changed = "https://api.qnaigc.com/custom/v1";
    try service.inline_endpoint.setText(changed);
    page.show(.partners);
    host.afterFrame(&page, waker, null);
    try t.expectEqual(.partners, page.section);
    var reloaded = try provider.load(t.allocator, t.io, tmp.dir);
    defer reloaded.deinit();
    try t.expectEqualStrings(changed, reloaded.providers[0].lines[0]);
}

test "copying an inline endpoint keeps the draft and leaves storage unchanged" {
    const t = std.testing;
    const ui = @import("zigui_ui");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var backend = Service.init(t.allocator, t.io, tmp.dir);
    defer backend.deinit();
    var host: Host = .{ .service = &backend };
    defer host.deinit();
    var page: Page = .{ .services = ModelPage.init(t.allocator) };
    defer page.deinit();
    const waker: base.Waker = .{ .ptr = &host, .wakeFn = struct {
        fn wake(_: *anyopaque) void {}
    }.wake };
    host.publish(&page);
    page.show(.services);
    const service = &page.services.?;
    const original = provider.presets[0];
    service.selected = original.id;
    const revision = backend.revision().?;
    const address = "https://api.qnaigc.com/custom/v1";
    const View = struct {
        fn draw(model_page: *ModelPage, c: *ui.Context) void {
            _ = model_page.draw(c, .en, c.size.w);
        }
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 730 } });
    defer tester.deinit();
    const view = ui.View.init(service, View.draw);
    tester.frame(view);
    try tester.click("API endpoint");
    try service.inline_endpoint.setText(address);
    try tester.click("Copy API endpoint");
    var rejecting = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var unavailable: ui.MemoryClipboard = .{ .gpa = rejecting.allocator() };
    defer unavailable.deinit();
    host.afterFrame(&page, waker, unavailable.clipboard());
    try t.expectEqual(.clipboard_failed, service.status);
    try t.expectEqual(revision, backend.revision().?);
    try t.expectEqualStrings(address, service.inline_endpoint.text());

    tester.frame(view);
    try tester.click("Copy API endpoint");
    host.afterFrame(&page, waker, tester.ctx.clipboard);
    try t.expectEqual(.endpoint_copied, service.status);
    try t.expectEqualStrings(address, tester.clip.text.?);
    try t.expectEqual(revision, backend.revision().?);
    var reloaded = try provider.load(t.allocator, t.io, tmp.dir);
    defer reloaded.deinit();
    try t.expectEqualStrings(original.base_url, reloaded.providers[0].lines[0]);
}

test "picker saves rendered selections immediately and only removes synced matches" {
    const t = std.testing;
    const ui = @import("zigui_ui");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = provider.presets[0].id;
    var seeded = try provider.mutate(t.allocator, t.io, tmp.dir, .{ .set_models = .{ .id = id, .models = &.{ "outside-directory", "gpt-manual" } } });
    seeded.deinit();
    var backend = Service.init(t.allocator, t.io, tmp.dir);
    defer backend.deinit();
    var host: Host = .{ .service = &backend };
    defer host.deinit();
    var page: Page = .{ .services = ModelPage.init(t.allocator) };
    defer page.deinit();
    const waker: base.Waker = .{ .ptr = &host, .wakeFn = struct {
        fn wake(_: *anyopaque) void {}
    }.wake };
    host.publish(&page);
    page.show(.services);
    const service = &page.services.?;
    service.selected = id;
    const found = try t.allocator.alloc([]const u8, 3);
    for ([_][]const u8{ "gpt-manual", "gpt-chat", "gpt-image-2" }, found) |name, *dest| dest.* = try t.allocator.dupe(u8, name);
    backend.discovery = .{ .target = .{ .id = id, .index = 0 }, .revision = backend.revision().?, .models = found };
    service.showDiscovery(found);

    const View = struct {
        fn draw(model_page: *ModelPage, c: *ui.Context) void {
            _ = model_page.draw(c, .en, c.size.w);
        }
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 700 }, .scale = 1.5 });
    defer tester.deinit();
    const view = ui.View.init(service, View.draw);
    tester.frame(view);
    try t.expect((try tester.node("Remove manual model gpt-manual from the model list")).semantic.button.disabled);
    try tester.click("Add model gpt-chat");
    host.afterFrame(&page, waker, null);
    try t.expectEqual(.synced, service.status);
    try t.expect(service.discovery.is_open);
    {
        var saved = try provider.load(t.allocator, t.io, tmp.dir);
        defer saved.deinit();
        try t.expect(saved.providers[0].isSyncedModel("gpt-chat"));
    }

    host.beforeFrame(&page);
    tester.frame(view);
    try tester.click("gpt-chat type: Chat");
    tester.key(.down, .{});
    try t.expectEqual((try tester.node("Image")).id, tester.ctx.focus);
    tester.key(.escape, .{});
    try t.expect(service.discovery.is_open);
    try t.expectEqual((try tester.node("gpt-chat type: Chat")).id, tester.ctx.focus);
    try tester.click("Chat 2");
    try tester.click("Remove all");
    host.afterFrame(&page, waker, null);
    var saved = try provider.load(t.allocator, t.io, tmp.dir);
    defer saved.deinit();
    try t.expectEqual(@as(usize, 2), saved.providers[0].models.len);
    try t.expectEqualStrings("outside-directory", saved.providers[0].models[0]);
    try t.expectEqualStrings("gpt-manual", saved.providers[0].models[1]);

    host.beforeFrame(&page);
    tester.key(.escape, .{});
    host.afterFrame(&page, waker, null);
    tester.frame(view);
    const group = try tester.node("gpt");
    try t.expect(group.rect.w > 0 and !group.content.text.lines[0].ellipsis);
}

test "model settings save and cancel through the saved row editor" {
    const t = std.testing;
    const ui = @import("zigui_ui");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = provider.presets[0].id;
    var seeded = try provider.mutate(t.allocator, t.io, tmp.dir, .{ .set_models = .{ .id = id, .models = &.{"gpt-chat"} } });
    seeded.deinit();
    var backend = Service.init(t.allocator, t.io, tmp.dir);
    defer backend.deinit();
    var host: Host = .{ .service = &backend };
    defer host.deinit();
    var page: Page = .{ .services = ModelPage.init(t.allocator) };
    defer page.deinit();
    const waker: base.Waker = .{ .ptr = &host, .wakeFn = struct {
        fn wake(_: *anyopaque) void {}
    }.wake };
    host.publish(&page);
    page.show(.services);
    const service = &page.services.?;
    const View = struct {
        fn draw(model_page: *ModelPage, c: *ui.Context) void {
            _ = model_page.draw(c, .en, c.size.w);
        }
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 730 }, .scale = 1.5 });
    defer tester.deinit();
    const view = ui.View.init(service, View.draw);
    tester.frame(view);
    const trigger = "Model settings: gpt-chat";
    try tester.click(trigger);
    try t.expect(service.model_settings.is_open);
    try tester.click("Model name");
    tester.typeText("Abandoned");
    tester.key(.escape, .{});
    try t.expect(!service.model_settings.is_open);
    try t.expectEqual((try tester.node(trigger)).id, tester.ctx.focus);
    try t.expect(service.action == null);

    try tester.click(trigger);
    try tester.click("Model name");
    tester.typeText("Local alias");
    try tester.click("Group name");
    tester.typeText("Pinned");
    try tester.click("More settings");
    try tester.click("Reasoning");
    try tester.click("Tool calling");
    try tester.click("High");
    try tester.click("Save");
    host.afterFrame(&page, waker, tester.ctx.clipboard);
    try t.expectEqual(.saved, service.status);
    try t.expect(!service.model_settings.is_open);
    host.beforeFrame(&page);
    tester.frame(view);
    try tester.expectText("Local alias");
    try tester.expectText("Pinned");
    service.capability_filter = 2;
    tester.frame(view);
    try tester.expectText("Local alias");
    service.capability_filter = 1;
    tester.frame(view);
    try t.expect(!tester.has("Local alias"));
    var saved = try provider.load(t.allocator, t.io, tmp.dir);
    defer saved.deinit();
    const settings = saved.providers[0].modelSettings("gpt-chat");
    try t.expectEqualStrings("Local alias", settings.name);
    try t.expectEqualStrings("Pinned", settings.group);
    try t.expect(settings.reasoning and settings.tools and !settings.vision);
    try t.expectEqual(@as(u8, 1 << 4), settings.efforts);
}

test "route editor saves and reopens protocols and removes only the selected route" {
    const t = std.testing;
    const ui = @import("zigui_ui");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var backend = Service.init(t.allocator, t.io, tmp.dir);
    defer backend.deinit();
    var host: Host = .{ .service = &backend };
    defer host.deinit();
    var page: Page = .{ .services = ModelPage.init(t.allocator) };
    defer page.deinit();
    const waker: base.Waker = .{ .ptr = &host, .wakeFn = struct {
        fn wake(_: *anyopaque) void {}
    }.wake };
    host.publish(&page);
    page.show(.services);
    const service = &page.services.?;
    const View = struct {
        fn draw(model_page: *ModelPage, c: *ui.Context) void {
            _ = model_page.draw(c, .en, c.size.w);
        }
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 680 } });
    defer tester.deinit();
    const view = ui.View.init(service, View.draw);
    tester.frame(view);
    try tester.click("Add endpoint");
    try tester.click("Route name");
    tester.typeText("Backup route");
    try tester.click("API URL");
    tester.typeText("http://127.0.0.1:23456/gateway");
    try tester.expectText("GET http://127.0.0.1:23456/gateway/v1/models");
    try tester.click("Protocol");
    try tester.click("OpenAI Responses");
    try tester.expectText("GET http://127.0.0.1:23456/gateway/models");
    try tester.click("Protocol");
    try tester.click("Anthropic Messages");
    try tester.expectText("GET http://127.0.0.1:23456/gateway/v1/models");
    try tester.click("Save");
    host.afterFrame(&page, waker, null);
    try t.expectEqual(.saved, service.status);
    try t.expectEqual(@as(usize, 1), service.line_index);
    const id = provider.presets[0].id;
    try t.expectEqual(id, service.selected.?);
    try t.expectEqualStrings("Backup route", service.providers[0].lineName(1));
    {
        var saved = try provider.load(t.allocator, t.io, tmp.dir);
        defer saved.deinit();
        try t.expectEqual(provider.Protocol.openai_chat, saved.providers[0].lineProtocol(0));
        try t.expectEqual(provider.Protocol.anthropic_messages, saved.providers[0].lineProtocol(1));
    }

    host.beforeFrame(&page);
    tester.frame(view);
    try tester.click("Endpoint settings");
    try tester.click("Protocol");
    try t.expect((try tester.node("Anthropic Messages")).semantic.button.selected.?);
    tester.key(.escape, .{});
    try tester.click("Delete route…");
    try t.expect(service.action == null);
    tester.key(.escape, .{});
    try t.expectEqualStrings("Backup route", (try tester.node("Route name")).semantic.textbox.value.?);
    try tester.click("Delete route…");
    try tester.click("Confirm delete");
    host.afterFrame(&page, waker, null);
    try t.expectEqual(.saved, service.status);
    try t.expect(!service.route_settings.is_open);
    var saved = try provider.load(t.allocator, t.io, tmp.dir);
    defer saved.deinit();
    try t.expectEqualStrings(provider.presets[0].base_url, saved.providers[0].lines[0]);
    try t.expectEqual(@as(usize, 1), saved.providers[0].lines.len);
}

test "saved key shortcuts copy, edit, confirm removal and remask revealed values" {
    const t = std.testing;
    const ui = @import("zigui_ui");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = provider.presets[0].id;
    const secret = "synthetic-preview-token";
    const sealed = try provider.seal(t.allocator, secret);
    defer t.allocator.free(sealed);
    var seeded = try provider.mutate(t.allocator, t.io, tmp.dir, .{ .save_key = .{
        .id = id,
        .key_id = null,
        .label = "Primary",
        .ciphertext = sealed,
    } });
    seeded.deinit();
    var backend = Service.init(t.allocator, t.io, tmp.dir);
    defer backend.deinit();
    var host: Host = .{ .service = &backend };
    defer host.deinit();
    var page: Page = .{ .services = ModelPage.init(t.allocator) };
    defer page.deinit();
    const waker: base.Waker = .{ .ptr = &host, .wakeFn = struct {
        fn wake(_: *anyopaque) void {}
    }.wake };
    host.publish(&page);
    page.show(.services);
    const service = &page.services.?;
    const View = struct {
        fn draw(model_page: *ModelPage, c: *ui.Context) void {
            _ = model_page.draw(c, .en, c.size.w);
        }
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 700 } });
    defer tester.deinit();
    const view = ui.View.init(service, View.draw);
    const field = "Open API key management";
    tester.frame(view);
    try t.expect(!tester.has("Copy key"));
    tester.moveTo((try tester.find(field)).center());
    try tester.expectText("Copy key");
    tester.moveTo(.{ .x = -1, .y = -1 });
    try t.expect(!tester.has("Copy key"));
    tester.ctx.setFocus((try tester.node(field)).id);
    tester.frame(view);
    tester.key(.tab, .{});
    try t.expectEqual((try tester.node("Copy key")).id, tester.ctx.focus);
    tester.key(.enter, .{});
    host.afterFrame(&page, waker, tester.ctx.clipboard);
    try t.expectEqualStrings(secret, tester.clip.text.?);
    // A committed clipboard action posts a frame before the next pointer event.
    tester.frame(view);

    tester.ctx.time_ms = 1000;
    try tester.click("Show key");
    try t.expect(service.action != null and service.action.? == .reveal_key);
    host.afterFrame(&page, waker, null);
    tester.frame(view);
    try tester.expectText("Hide key");
    try t.expect(!tester.has(secret) and !tester.has("********"));
    try t.expectEqual(@as(?u32, 15_000), tester.ctx.frame_after_ms);
    tester.ctx.time_ms = 16_000;
    tester.frame(view);
    try tester.expectText("********");
    try tester.expectText("Show key");
    try tester.click("Show key");
    try t.expect(service.action != null and service.action.? == .reveal_key);
    host.afterFrame(&page, waker, null);
    tester.frame(view);
    try tester.expectText("Hide key");
    tester.ctx.window_active = false;
    tester.frame(view);
    try tester.expectText("********");
    tester.ctx.window_active = true;

    try tester.click("Edit key");
    try t.expectEqualStrings("Primary", (try tester.node("Key label")).semantic.textbox.value.?);
    try tester.click("Key label");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("Renamed");
    try tester.click("Save");
    host.afterFrame(&page, waker, null);
    try t.expectEqualStrings("Renamed", service.providers[0].keys[0].label);
    host.beforeFrame(&page);
    tester.frame(view);
    tester.key(.escape, .{});
    tester.moveTo((try tester.find(field)).center());
    try tester.click("Delete key");
    try tester.expectText("Delete this key?");
    try tester.click("Cancel");
    try t.expectEqual(@as(usize, 1), service.providers[0].keys.len);
    tester.key(.escape, .{});
    tester.moveTo((try tester.find(field)).center());
    try tester.click("Delete key");
    try tester.click("Delete");
    host.afterFrame(&page, waker, null);
    host.beforeFrame(&page);
    tester.frame(view);
    try t.expectEqual(@as(usize, 0), service.providers[0].keys.len);
}
