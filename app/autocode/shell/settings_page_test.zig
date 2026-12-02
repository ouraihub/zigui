//! Workbench settings navigation and section integration tests.
const ui = @import("zigui_ui");
const std = @import("std");
const settings = @import("autocode_settings_contract");
const page_module = @import("settings_page.zig");
const Page = page_module.Page;
const ModelServices = page_module.ModelServices;
const Section = page_module.Section;

test "settings navigate between coding partners and model services and do not retain an abandoned key" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.draw(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{ .services = ModelServices.init(t.allocator) };
    defer page.deinit();
    page.services.?.providers = &.{.{ .id = 1, .name = "七牛云", .lines = &.{"https://api.qnaigc.com"} }};
    page.services.?.options = .{
        .protocols = &.{"OpenAI Chat"},
        .preview_url = struct {
            fn preview(a: std.mem.Allocator, url: []const u8, _: usize) ?[]const u8 {
                if (!std.mem.startsWith(u8, url, "https://")) return null;
                const suffix = if (std.mem.endsWith(u8, url, "/v1")) "/models" else "/v1/models";
                return std.mem.concat(a, u8, &.{ url, suffix }) catch null;
            }
        }.preview,
    };
    page.partners.engines = .{ .{ .path = "pi.exe" }, .{ .path = "omp.exe" }, .{} };
    page.show(.services);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 743 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));
    try tester.expectText("OpenAI Chat · GET https://api.qnaigc.com/v1/models");
    const name = try tester.node("七牛云");
    const navigation = try tester.find("Settings Navigation");
    const search = try tester.find("Search model services…");
    const key = try tester.find("Enter API key");
    try t.expect(navigation.x + navigation.w <= search.x);
    try t.expect(search.x + search.w < key.x);
    try t.expectApproxEqAbs(search.y, (try tester.find("Provider settings")).y, 12);
    var found_name = false;
    for (tester.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, "七牛云")) continue;
        if (!name.rect.contains(node.rect.center())) continue;
        try t.expectEqual(@as(usize, 1), node.content.text.lines.len);
        try t.expect(!node.content.text.lines[0].ellipsis);
        found_name = true;
    }
    try t.expect(found_name);
    const sync = try tester.find("Sync models");
    try t.expect((try tester.find("Settings")).contains(sync.center()));
    try tester.click("API endpoint");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("https://api.qnaigc.com/alternate/v1");
    try tester.expectText("OpenAI Chat · GET https://api.qnaigc.com/alternate/v1/models");
    tester.key(.escape, .{});
    try tester.expectText("OpenAI Chat · GET https://api.qnaigc.com/v1/models");
    try t.expect(page.services.?.action == null);
    try tester.click("Filter providers");
    tester.key(.down, .{});
    tester.key(.enter, .{});
    try tester.expectText("No matching providers.");
    try tester.click("Filter providers");
    tester.key(.up, .{});
    tester.key(.enter, .{});
    try tester.click("New provider");
    try tester.expectText("Provider name");
    try tester.expectText("New provider endpoint");
    tester.key(.escape, .{});
    try t.expect(!page.services.?.form_open);
    try tester.click("Provider menu: 七牛云");
    try tester.click("Edit provider");
    try t.expect(page.services.?.form_open);
    tester.key(.escape, .{});
    try tester.click("Endpoint settings");
    try t.expect(page.services.?.route_settings.is_open);
    try tester.expectText("GET https://api.qnaigc.com/v1/models");
    try t.expect((try tester.node("Delete route…")).semantic.button.disabled);
    tester.key(.escape, .{});
    try t.expect(!page.services.?.route_settings.is_open);
    try tester.click("Manage keys");
    try tester.expectText("New API key");
    tester.key(.escape, .{});
    try tester.click("Enter API key");
    tester.typeText("synthetic-secret");
    try t.expect((try tester.node("Enter API key")).semantic.textbox.value == null);
    try tester.click("Coding Partners");
    try tester.click("Oh My Pi");
    try tester.expectText("omp.exe");
    try t.expect(!tester.has("pi.exe"));
    try tester.click("Model Services");
    try t.expectEqualStrings("", page.services.?.secret.value());
    page.services.?.showDiscovery(&.{ "chat-one", "chat-two" });
    tester.frame(ui.View.init(&page, View.draw));
    try tester.expectText("Pick models");
    tester.key(.escape, .{});
    try t.expect(!page.services.?.discovery.is_open);

    var narrow = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 640, .h = 743 }, .scale = 1.5 });
    defer narrow.deinit();
    narrow.frame(ui.View.init(&page, View.draw));
    const narrow_search = try narrow.find("Search model services…");
    const narrow_key = try narrow.find("Enter API key");
    try t.expect(narrow_key.y > narrow_search.y + narrow_search.h);
    try t.expectApproxEqAbs(narrow_search.x, narrow_key.x, 28);
    try t.expect(narrow_key.w > 0);
    const add_model = try narrow.find("Add model");
    try t.expect(add_model.x + add_model.w < narrow.ctx.size.w);
}

test "settings tree uses reference order and keyboard reveal in a short Chinese window" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .zh_cn, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{};
    defer page.deinit();
    page.show(.appearance);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 660, .h = 320 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));

    const roots = [_][]const u8{
        "常规",
        "外观",
        "键位映射",
        "编辑器",
        "语言和工具",
        "搜索和文件",
        "窗口和布局",
        "面板",
        "调试器",
        "终端",
        "版本控制",
        "智能体对话",
        "编码搭档",
        "模型服务",
        "网络",
        "开发者",
    };
    var last_y: f32 = 0;
    for (roots) |label| {
        const rect = try tester.find(label);
        try t.expectEqual(true, rect.y > last_y);
        last_y = rect.y;
    }

    const switch_focus: ui.input.Mods = .{ .ctrl = true, .shift = true };
    tester.key(.e, switch_focus);
    try t.expectEqual((try tester.node("外观")).id, tester.ctx.focus);
    tester.key(.end, .{});
    try t.expectEqual(Section.developer, page.section);
    try expectVisibleNavRow(&tester, "开发者");
    tester.key(.right, .{});
    try tester.expectText("性能检测");
    tester.key(.right, .{});
    try t.expectEqual(@as(?usize, 0), page.topic_index);
    try t.expectEqual((try tester.node("性能检测")).id, tester.ctx.focus);
    try expectVisibleNavRow(&tester, "性能检测");
    tester.key(.e, switch_focus);
    try t.expectEqual(false, tester.ctx.focus == (try tester.node("性能检测")).id);
    try tester.expectText("此版本没有可在此处编辑的设置。");
    tester.key(.e, switch_focus);
    try t.expectEqual((try tester.node("性能检测")).id, tester.ctx.focus);
    tester.key(.left, .{});
    tester.key(.left, .{});
    try t.expectEqual(false, tester.has("性能检测"));
    try t.expectEqual((try tester.node("开发者")).id, tester.ctx.focus);
    try tester.scroll("设置导航", .{ .y = -10000 });
    try expectVisibleNavRow(&tester, "常规");
}

fn expectVisibleNavRow(tester: *ui.Tester, name: []const u8) !void {
    const viewport = try tester.find("设置导航");
    const row = try tester.find(name);
    if (!viewport.contains(row.center())) {
        std.debug.print("navigation row {s} at {d} is outside viewport {d}–{d}\n", .{ name, row.center().y, viewport.y, viewport.y + viewport.h });
        return error.TestUnexpectedResult;
    }
}

test "settings search finds controls in both languages without changing other branches" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{};
    defer page.deinit();
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 570 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));
    try tester.click("Expand Editor");
    try tester.expectText("Auto Save");
    tester.key(.f, .{ .ctrl = true });
    tester.typeText("主题模式");
    try t.expect(!tester.has("Auto Save"));
    tester.key(.enter, .{});
    try t.expectEqual(Section.appearance, page.section);
    try t.expect(page.topic_index != null);
    try tester.expectText("Theme Mode");
    try t.expect(!tester.has("Interface Language"));
    try tester.click("Clear settings search");
    try tester.expectText("Auto Save");
    tester.typeText("__missing_setting__");
    try tester.expectText("No matching settings.");
    try t.expect(!tester.has("Model Services"));
    try t.expectEqual(Section.appearance, page.section);
}

test "terminal settings display custom values and request changes without mutating the snapshot" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{
        .terminal_settings = .{
            .shell = .{ .program = .{ .program = "pwsh.exe", .args = &.{"-NoProfile"} } },
            .working_directory = .{ .always = "C:/work" },
        },
        .terminal_buffer_font_size = 18,
        .terminal_save_failed = true,
        .terminal_families = &.{ "Consolas", "Cascadia Mono", "Segoe UI" },
    };
    defer page.deinit();
    page.show(.terminal);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 650 } });
    defer tester.deinit();
    const view = ui.View.init(&page, View.draw);
    tester.frame(view);
    try tester.click("Expand Terminal");
    try tester.click("Environment");
    try tester.expectText("pwsh.exe");
    try tester.expectText("C:/work");
    try t.expect(!tester.has("Increase terminal font size"));

    try tester.click("Shell");
    try tester.click("Windows PowerShell");
    try t.expectEqualStrings("powershell.exe", page.requested.?.terminal.shell.program.program);
    try t.expectEqualStrings("pwsh.exe", page.terminal_settings.shell.program.program);
    try tester.click("Working directory");
    try tester.click("Home Directory");
    try t.expect(page.requested.?.terminal.working_directory == .always_home);
    try tester.click("Edit in settings.json");
    try t.expect(page.requested.? == .edit_terminal_json);
    page.requested = null;
    try tester.click("Edit in settings.json: Environment variables");
    try t.expect(page.requested.? == .edit_terminal_json);
    try tester.click("Reload terminal settings from JSON");
    try t.expect(page.requested.? == .reload_terminal_json);
    try tester.click("Edit in settings.json: Detect Virtual Environment");
    try t.expect(page.requested.? == .edit_terminal_json);

    try tester.click("Font");
    try tester.expectText("Could not save or reload terminal settings.");
    try tester.expectText("18.00");
    try t.expect(!tester.has("Shell"));
    const reset = "Reset terminal font size";
    const increase = "Increase terminal font size";
    const fallback = "Edit in settings.json: Fallback fonts";
    const stepper_end = try tester.find(increase);
    const json_action = try tester.find(fallback);
    const reset_icon = try tester.find(reset);
    const family_picker = try tester.find("Terminal font family");
    try t.expectApproxEqAbs(@as(f32, 75), family_picker.y - stepper_end.y, 1);
    try t.expectApproxEqAbs(@as(f32, 28), family_picker.h, 0.5);
    try t.expectApproxEqAbs(@as(f32, 868), family_picker.x + family_picker.w, 0.5);
    try t.expectApproxEqAbs(json_action.x + json_action.w, stepper_end.x + stepper_end.w, 1);
    try t.expect(reset_icon.x + reset_icon.w < stepper_end.x);
    try t.expect((try tester.node(reset)).semantic.button.disabled);
    try tester.click(increase);
    try t.expectEqual(@as(?f32, 19), page.requested.?.terminal.font_size);
    try tester.click("Decrease terminal font size");
    try t.expectEqual(@as(?f32, 17), page.requested.?.terminal.font_size);
    page.terminal_settings.font_size = settings.Terminal.max_font_size;
    tester.frame(view);
    try t.expect((try tester.node(increase)).semantic.button.disabled);
    try tester.click(reset);
    try t.expectEqual(@as(?f32, null), page.requested.?.terminal.font_size);
    try tester.click("Terminal font family");
    tester.typeText("cascadia");
    try t.expect(!tester.has("Segoe UI"));
    tester.key(.enter, .{});
    try t.expectEqualStrings("Cascadia Mono", page.requested.?.terminal.font_family.?);
    try t.expect(!tester.has("Search fonts"));
    page.terminal_settings.font_family = "Cascadia Mono";
    tester.frame(view);
    try tester.click("Reset font family");
    try t.expect(page.requested.? == .terminal and page.requested.?.terminal == .font_family);
    try t.expectEqual(@as(?[]const u8, null), page.requested.?.terminal.font_family);
    try tester.click(fallback);
    try t.expect(page.requested.? == .edit_terminal_json);

    tester.ctx.size.w = 520;
    tester.frame(view);
    const narrow_title = try tester.find("Font size");
    const narrow_stepper = try tester.find(increase);
    try t.expect(narrow_stepper.y >= narrow_title.y + narrow_title.h);
    page.requested = null;
    try tester.click(fallback);
    const narrow_action = try tester.find(fallback);
    try t.expect(narrow_action.x + narrow_action.w < tester.ctx.size.w);
    try t.expect(page.requested.? == .edit_terminal_json);

    tester.ctx.size.w = 900;
    tester.frame(view);
    try tester.click("Increase Font Weight");
    try t.expectEqual(@as(u16, 500), page.requested.?.terminal.font_weight);
    try tester.click("Display Settings");
    try tester.click("Cursor Shape");
    try tester.click("Hollow");
    try t.expectEqual(settings.Terminal.CursorShape.hollow, page.requested.?.terminal.cursor_shape);
    try tester.click("Behavior Settings");
    try tester.click("Copy on Select");
    try t.expect(page.requested.?.terminal.copy_on_select);
    try tester.click("Layout Settings");
    try tester.click("Dock Position");
    try tester.click("Right");
    try t.expectEqual(settings.Terminal.Dock.right, page.requested.?.terminal.dock);
    try tester.click("Advanced Settings");
    try tester.click("Decrease Max Scroll History Lines");
    try t.expectEqual(@as(u32, 9000), page.requested.?.terminal.max_scroll_history_lines);
    try tester.click("Edit Max Scroll History Lines");
    tester.key(.a, .{ .ctrl = true });
    tester.typeText("1234");
    tester.key(.enter, .{});
    try t.expectEqual(@as(u32, 1234), page.requested.?.terminal.max_scroll_history_lines);
    try tester.scroll("Settings Navigation", .{ .y = 170 });
    try tester.click("Toolbar");
    try tester.click("Breadcrumbs");
    try t.expect(page.requested.?.terminal.breadcrumbs);
    try tester.click("Scrollbar");
    try tester.click("Show Scrollbar");
    try tester.click("Always");
    try t.expectEqual(settings.Terminal.Scrollbar.always, page.requested.?.terminal.scrollbar);
}

test "general choices and temporary profiles request changes without changing the snapshot" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{ .general_profiles = &.{"Quiet"} };
    defer page.deinit();
    page.show(.general);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 1660 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));
    try tester.click("Accessible Mode");
    try t.expect(page.requested.?.general.accessible_mode and !page.general_settings.accessible_mode);
    try tester.click("Default Open Behavior");
    try tester.click("Open a New Window");
    try t.expectEqual(settings.General.Open.new_window, page.requested.?.general.default_open_behavior);
    try tester.click("Active Profile");
    try tester.click("Quiet");
    try t.expectEqualStrings("Quiet", page.requested.?.settings_profile.?);
    try tester.click("Auto Update");
    try t.expect(!page.requested.?.general.auto_update and page.general_settings.auto_update);
}

test "appearance rows align controls and save the requested theme and editor values" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{
        .appearance_theme = .{ .light = settings.light_theme_name, .dark = settings.dark_theme_name },
        .appearance_themes = &.{
            .{ .name = settings.light_theme_name, .appearance = .light },
            .{ .name = settings.dark_theme_name, .appearance = .dark },
        },
        .terminal_families = &.{ "Consolas", "Segoe UI" },
    };
    defer page.deinit();
    page.show(.appearance);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 3320 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));
    const lang = try tester.find("Interface Language");
    const font = try tester.find("Buffer font family");
    try t.expectApproxEqAbs(lang.x + lang.w, font.x + font.w, 1);
    try t.expectApproxEqAbs(@as(f32, 28), font.h, 1);
    try tester.click("Theme appearance");
    tester.key(.up, .{});
    tester.key(.enter, .{});
    try t.expectEqual(.dark, page.requested.?.appearance.theme_mode);
    try tester.click("Buffer font family");
    try tester.click("Search fonts");
    tester.typeText("Consolas");
    tester.key(.enter, .{});
    try t.expectEqualStrings("Consolas", page.requested.?.appearance.buffer_font_family.?);
    try tester.click("Cursor Blink");
    try t.expect(!page.requested.?.appearance.cursor_blink);
    // Buffer Font and UI Font both show "Font Size" as in Rust; the editor row says so and
    // changes the editor font size, not the UI one.
    try tester.expectText("Font size for editor text.");
    try tester.click("Increase Buffer font size");
    try t.expectEqual(@as(?f32, 16), page.requested.?.appearance.buffer_font_size);
    try tester.click("Increase UI font size");
    try t.expectEqual(@as(?f32, 17), page.requested.?.appearance.ui_font_size);
    try tester.scroll("Appearance preferences", .{ .y = 10000 });
    try tester.click("Edit in settings.json: Wrap Guides");
    try t.expect(page.requested.? == .edit_appearance_json);
}

test "keymap aligns both controls and requests a base scheme or the editor" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{};
    defer page.deinit();
    page.show(.keymap);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 897, .h = 712 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));
    const open = try tester.find("Open Keymap");
    const base = try tester.find("Base Keymap");
    try t.expectApproxEqAbs(@as(f32, 28), open.h, 0.5);
    try t.expectApproxEqAbs(@as(f32, 865), open.x + open.w, 0.5);
    try t.expectApproxEqAbs(open.x + open.w, base.x + base.w, 0.5);
    try t.expectApproxEqAbs(@as(f32, 123), base.y - open.y, 1);
    try tester.click("Base Keymap");
    tester.key(.up, .{});
    tester.key(.enter, .{});
    try t.expectEqual(.none, page.requested.?.base_keymap);
    try t.expectEqual(.autocode, page.base_keymap);
    try tester.click("Open Keymap");
    try t.expect(page.requested.? == .open_keymap);
}

test "Version Control settings nest dependent rows and retain their values" {
    const t = std.testing;
    const E = settings.editor;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{};
    defer page.deinit();
    page.show(.version_control);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 2500 } });
    defer tester.deinit();
    const view = ui.View.init(&page, View.draw);
    tester.frame(view);
    const RowTitle = struct {
        fn x(c: *const ui.Context, name: []const u8) !f32 {
            for (c.nodes.items) |node| if (node.semantic == .text and std.mem.eql(u8, node.name orelse "", name)) return node.rect.x;
            return error.MissingTitle;
        }
    };
    try t.expect(try RowTitle.x(&tester.ctx, "Enable Git Status") > try RowTitle.x(&tester.ctx, "Disable Git Integration"));
    try tester.expectText("0ms");
    try tester.click("Disable Git Integration");
    try t.expectEqual(E.Id.git_disable_git, page.requested.?.editor.id);
    page.editor_settings.global[@backingInt(E.Id.git_disable_git)] = .{ .flag = true };
    page.editor_settings.global[@backingInt(E.Id.git_inline_blame_enabled)] = .{ .flag = false };
    tester.frame(view);
    try t.expect(!tester.has("Enable Git Status") and !tester.has("Enable Git Diff") and !tester.has("Location"));
    try t.expect(page.editor_settings.flag(.git_enable_status, null));
    try t.expect(page.editor_settings.flag(.git_enable_diff, null));
    try tester.expectText("0ms");
}

test "Agent Chat settings preserve engine-specific visibility and reject unavailable controls" {
    const t = std.testing;
    const View = struct {
        fn draw(page: *Page, c: *ui.Context) void {
            page.drawWindow(c, .en, .configured, settings.light_theme_name);
        }
    };
    var page: Page = .{};
    defer page.deinit();
    page.show(.agent_chat);
    page.topic_index = @backingInt(settings.editor.agent_chat.Group.agents);
    var tester = try ui.Tester.init(t.allocator, .{ .size = .{ .w = 900, .h = 1000 } });
    defer tester.deinit();
    tester.frame(ui.View.init(&page, View.draw));
    try tester.click("DSH");
    const edit = page.requested.?.editor;
    try t.expectEqual(settings.editor.Id.agent_chat_dsh, edit.id);
    try t.expect(!edit.value.?.flag);
    try t.expect(page.editor_settings.flag(.agent_chat_omp, null));
    for (tester.ctx.nodes.items) |node| {
        if (node.interactive and std.mem.eql(u8, node.name orelse "", "Claude Code")) return error.UnexpectedAgentControl;
    }
    try tester.expectText("Claude Code");
}
