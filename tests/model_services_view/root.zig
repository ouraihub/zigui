const std = @import("std");
const ui = @import("zigui_ui");
const editor = @import("zigui_model_services_view");

const Host = struct {
    dialog: editor.State,
    intent: ?editor.Intent = null,
    notice: ?[]const u8 = null,

    fn draw(self: *Host, c: *ui.Context) void {
        if (ui.button(c, "Edit catalog entry", .{}).clicked) self.dialog.show("catalog/model-a", .{}) catch unreachable;
        if (self.dialog.draw(c, "catalog-editor", .en, self.notice, self.intent != null)) |intent| self.intent = intent;
    }
};

test "independent host can reject then retry a save and restore opener focus" {
    const t = std.testing;
    var host: Host = .{ .dialog = .init(t.allocator) };
    defer host.dialog.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 350, .h = 480 }, .scale = 1.5 });
    defer tester.deinit();
    const view = ui.View.init(&host, Host.draw);
    tester.frame(view);
    const opener = (try tester.node("Edit catalog entry")).id;
    try tester.click("Edit catalog entry");
    try tester.click("Purpose");
    tester.key(.escape, .{});
    try t.expect(host.dialog.is_open);
    try tester.click("Copy model ID");
    try t.expectEqualStrings("catalog/model-a", host.intent.?.copy);
    host.intent = null;
    tester.frame(view);
    try tester.click("Model name");
    tester.typeText("Local display name");
    try tester.click("Save");
    try t.expectEqualStrings("Local display name", host.intent.?.save.settings.name);
    host.intent = null;
    host.notice = "Catalog is read-only";
    tester.frame(view);
    try tester.expectText("Catalog is read-only");
    try t.expect(host.dialog.is_open);
    try tester.click("Save");
    try t.expectEqualStrings("Local display name", host.intent.?.save.settings.name);
    host.intent = null;
    host.dialog.close();
    tester.frame(view);
    try t.expectEqual(opener, tester.ctx.focus);
}

const RouteHost = struct {
    dialog: editor.route.State,
    intent: ?editor.route.Intent = null,

    fn preview(a: std.mem.Allocator, url: []const u8, protocol: usize) ?[]const u8 {
        if (!std.mem.startsWith(u8, url, "https://")) return null;
        return std.mem.concat(a, u8, &.{ url, if (protocol == 0) "/models" else "/catalog" }) catch null;
    }

    fn draw(self: *RouteHost, c: *ui.Context) void {
        if (ui.button(c, "Edit route", .{}).clicked) self.dialog.show(.{ .name = "Primary", .url = "https://local.test/v1" }) catch unreachable;
        if (self.dialog.draw(c, "test-route", .en, .{
            .protocols = &.{ "First protocol", "Second protocol" },
            .can_remove = true,
            .blocked = self.intent != null,
            .validate_url = preview,
        })) |intent| self.intent = intent;
    }
};

test "route host supplies protocols and validates the request without networking" {
    const t = std.testing;
    var host: RouteHost = .{ .dialog = .init(t.allocator) };
    defer host.dialog.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 350, .h = 430 }, .scale = 1.5 });
    defer tester.deinit();
    tester.frame(ui.View.init(&host, RouteHost.draw));
    try tester.click("Edit route");
    try tester.click("Protocol");
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try tester.expectText("GET https://local.test/v1/catalog");
    try tester.click("API URL");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("invalid");
    try t.expect((try tester.node("Save")).semantic.button.disabled);
    try tester.click("Delete route…");
    try t.expect(host.intent == null);
    tester.key(.escape, .{});
    try t.expectEqualStrings("invalid", (try tester.node("API URL")).semantic.textbox.value.?);
    try tester.click("Delete route…");
    try tester.click("Confirm delete");
    try t.expect(host.intent.? == .remove);
}

const PageHost = struct {
    page: editor.Page,
    rows: [1]editor.catalog.Provider = .{.{
        .id = 42,
        .name = "External catalog",
        .lines = &.{"https://local.test/v1"},
        .models = &.{.{ .id = "local-chat" }},
        .keys = &.{.{ .id = 7 }},
    }},
    protocol: [1]usize = .{0},

    fn draw(self: *PageHost, c: *ui.Context) void {
        _ = self.page.draw(c, .en, c.size.w);
    }

    fn apply(self: *PageHost) void {
        switch (self.page.action.?) {
            .save_line => |line| self.protocol[line.index.?] = line.protocol,
            else => unreachable,
        }
        self.page.status = .saved;
        self.page.clearAction();
    }
};

test "a narrow model services page paints names beside badges and actions" {
    const t = std.testing;
    var host: PageHost = .{ .page = editor.Page.init(t.allocator) };
    defer host.page.deinit();
    host.rows[0].models = &.{
        .{ .id = "gpt-6.2-sol", .settings = .{ .vision = true, .reasoning = true, .tools = true } },
        .{ .id = "gpt-6.3-astra", .settings = .{ .name = "Astra", .reasoning = true, .tools = true } },
    };
    host.page.providers = &host.rows;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 690, .h = 720 }, .scale = 1.5 });
    defer tester.deinit();
    tester.frame(ui.View.init(&host, PageHost.draw));
    for ([_][]const u8{ "gpt-6.2-sol", "Astra", "gpt-6.3-astra" }) |name| {
        const node = try tester.node(name);
        const text = node.content.text;
        const line = text.lines[0];
        try t.expect(!line.ellipsis and line.width <= node.rect.w);
        try t.expectEqualStrings(name, text.str[line.start..line.end]);
    }
    try tester.click("Model settings: gpt-6.2-sol");
    try t.expect(host.page.model_settings.is_open);
}

test "standalone page saves and reopens a host protocol and exposes key and sync intents" {
    const t = std.testing;
    var host: PageHost = .{ .page = editor.Page.init(t.allocator) };
    defer host.page.deinit();
    host.rows[0].line_protocols = &host.protocol;
    host.page.providers = &host.rows;
    host.page.options = .{ .protocols = &.{ "First protocol", "Second protocol" }, .preview_url = RouteHost.preview };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 720 } });
    defer tester.deinit();
    const view = ui.View.init(&host, PageHost.draw);
    tester.frame(view);
    try tester.expectText("local-chat");
    try tester.click("Endpoint settings");
    try tester.click("Protocol");
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try tester.click("Save");
    host.apply();
    tester.frame(view);
    try tester.expectText("Second protocol · GET https://local.test/v1/catalog");
    try tester.click("Endpoint settings");
    try tester.expectText("GET https://local.test/v1/catalog");
    tester.key(.escape, .{});

    tester.moveTo((try tester.find("Open API key management")).center());
    try tester.click("Copy key");
    const copy = host.page.action.?.copy_key;
    try t.expectEqual(@as(u32, 42), copy.id);
    try t.expectEqual(@as(u32, 7), copy.key_id);
    host.page.clearAction();
    tester.frame(view);
    try tester.click("Sync models");
    try t.expectEqual(@as(u32, 42), host.page.action.?.sync.id);
    host.page.clearAction();
    host.page.showDiscovery(&.{"local-extra"});
    tester.frame(view);
    try tester.click("Add model local-extra");
    try t.expect(host.page.action.?.pick_models.intent.toggle.add);
}

test "provider creation preserves a custom URL across presets and keeps the key out of the view" {
    const t = std.testing;
    var host: PageHost = .{ .page = editor.Page.init(t.allocator) };
    defer host.page.deinit();
    host.page.options = .{
        .protocols = &.{ "OpenAI Chat", "Anthropic Messages" },
        .presets = &.{ .{ .name = "Preset A", .url = "https://preset-a.test/v1", .protocol = 0 }, .{ .name = "Preset B", .url = "https://preset-b.test", .protocol = 1 } },
        .preview_url = RouteHost.preview,
    };
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 740 } });
    defer tester.deinit();
    const view = ui.View.init(&host, PageHost.draw);
    tester.frame(view);
    try tester.click("New provider");
    try t.expect((try tester.node("Add")).semantic.button.disabled);
    try tester.click("Provider name");
    tester.typeText("Independent");
    try tester.click("Built-in avatars");
    try tester.click("Search avatars");
    tester.typeText("openai");
    try tester.click("OpenAI");
    try t.expect(!(try tester.node("Reset avatar")).semantic.button.disabled);
    try tester.click("Built-in avatars");
    tester.key(.escape, .{});
    try t.expect(host.page.form_open and !tester.has("Search avatars"));
    try tester.click("API key");
    tester.typeText("fake-create-key");
    try t.expect(!tester.has("fake-create-key"));
    try t.expect((try tester.node("Add")).semantic.button.disabled);
    try tester.click("More settings");
    try tester.click("Create from a preset (optional)");
    try tester.click("Preset A");
    try t.expectEqualStrings("https://preset-a.test/v1", (try tester.node("API URL")).semantic.textbox.value.?);
    try tester.click("API URL");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("https://custom.test/api");
    try tester.click("Create from a preset (optional)");
    try tester.click("Preset B");
    try tester.click("Add");
    const action = host.page.action.?.create;
    try t.expectEqualStrings("https://custom.test/api", action.url);
    try t.expectEqual(@as(usize, 1), action.protocol);
    try t.expectEqualStrings("fake-create-key", action.key.?);
    try t.expectEqualStrings("openai", action.avatar.?);
    host.page.status = .saved;
    host.page.clearAction();
    tester.frame(view);
    try tester.click("New provider");
    try tester.click("Provider name");
    tester.typeText("No endpoint yet");
    try tester.click("Add");
    try t.expect(host.page.action.?.create.key == null);
    try t.expectEqualStrings("", host.page.action.?.create.url);
}

test "canceling provider creation discards the secret and ignores late avatar results" {
    const t = std.testing;
    var host: PageHost = .{ .page = editor.Page.init(t.allocator) };
    defer host.page.deinit();
    host.page.options.can_import_avatar = true;
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 850, .h = 740 } });
    defer tester.deinit();
    const view = ui.View.init(&host, PageHost.draw);
    tester.frame(view);
    try tester.click("New provider");
    tester.clickAt(.{ .x = 1, .y = 1 });
    try t.expect(host.page.form_open);
    try tester.click("API key");
    tester.typeText("cancel-me");
    try tester.click("Upload image");
    const generation = host.page.action.?.pick_provider_avatar;
    host.page.clearAction();
    tester.frame(view);
    try tester.click("Cancel");
    try tester.click("New provider");
    host.page.finishAvatarPick(generation, try t.allocator.dupe(u8, "late-avatar"));
    tester.frame(view);
    try t.expect((try tester.node("Reset avatar")).semantic.button.disabled);
    try tester.click("Provider name");
    tester.typeText("Fresh draft");
    try tester.click("Add");
    try t.expect(host.page.action.?.create.key == null);
}
