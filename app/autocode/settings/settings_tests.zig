//! A02 fixtures adapted from Autocode's initial settings, keymap and theme family format.
const std = @import("std");
const settings = @import("root.zig");
const t = std.testing;
const gpa = t.allocator;
const default_keymap = @import("autocode_settings_contract").default_keymap;
const defaults = default_keymap.len;

const initial_settings =
    \\// autocode settings
    \\{
    \\  "ui_font_size": 16,
    \\  "buffer_font_size": 15,
    \\  "theme": {"mode": "system", "light": "autocode Light", "dark": "autocode Dark",},
    \\}
;
const initial_keymap =
    \\// autocode keymap
    \\[
    \\  {"context": "Workspace", "bindings": {
    \\    // "shift shift": "file_finder::Toggle"
    \\  },},
    \\]
;

test "isolated directory defaults and optional files" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var absent = try settings.Config.load(gpa, t.io, null);
    defer absent.deinit();
    var empty = try settings.Config.load(gpa, t.io, tmp.dir);
    defer empty.deinit();
    try t.expectEqual(absent.projectUi(.light), empty.projectUi(.light));
    try t.expectEqual(@as(f32, 16), empty.projectUi(.light).theme.font_size);
    try t.expectEqual(@as(f32, 15), empty.projectUi(.dark).buffer_font_size);
    try t.expectEqual(defaults, empty.keymap().len);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = initial_settings });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "keymap.json", .data = initial_keymap });
    var initial = try settings.Config.load(gpa, t.io, tmp.dir);
    defer initial.deinit();
    try t.expectEqual(empty.projectUi(.dark), initial.projectUi(.dark));
    try t.expectEqual(defaults, initial.keymap().len);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "theme.json", .data =
        \\{"themes":[{"name":"autocode Dark", "appearance":"dark",
        \\  "style":{"background":"#12345678",},},],}
    });
    var customized = try settings.Config.load(gpa, t.io, tmp.dir);
    defer customized.deinit();
    const color = customized.projectUi(.dark).theme.background;
    try t.expectEqual(@as(f32, 0x12) / 255, color.r);
    try t.expectEqual(@as(f32, 0x78) / 255, color.a);
    try t.expectEqual(initial.projectUi(.light), customized.projectUi(.light));

    try tmp.dir.writeFile(t.io, .{ .sub_path = "keymap.json", .data = "[false]" });
    try t.expectError(error.InvalidKeymap, settings.Config.load(gpa, t.io, tmp.dir));
}

const layers: []const settings.Layer = &.{
    .{
        .settings =
        \\{"ui_font_size":18.5, "theme":{"dark":"Custom"},
        \\ "experimental.theme_overrides":{"text":"#443322"},
        \\ "theme_overrides":{"Custom":{"text":"#112233"}}, "unrelated":{"array":[0,]},
        \\ "lsp":{"zls":{"binary":{"arguments":["--stdio"]}}}}
        ,
        .theme =
        \\{"name":"Test", "themes":[{"name":"Custom","appearance":"dark","style":{
        \\ "background":"#01234580", "border":"#999999", "text":"#999999", "syntax":{}}}]}
        ,
        .keymap =
        \\[{"bindings":{"ctrl-a":"global::A", "ctrl-b":"global::B"}},
        \\ {"context":"Workspace", "bindings":{"ctrl-a":"workspace::A", "ctrl-b":"workspace::B",
        \\ "ctrl-c":"workspace::C", "ctrl-d":"workspace::D"}}]
        ,
    },
    .{
        .settings =
        \\{"buffer_font_size":17,"theme":{"mode":"dark"},
        \\ "theme_overrides":{"Custom":{"border":"#bbccdd"}}}
        ,
        .theme =
        \\{"themes":[{"name":"Custom","style":{
        \\ "border":"#000000","surface.background":"#334455"}}]}
        ,
        .keymap =
        \\[{"context":" Workspace ", "use_key_equivalents":true,
        \\  "unbind":{"ctrl-a":"workspace::A", "ctrl-b":"different::Action"},
        \\  "bindings":{"ctrl-c":null, "ctrl-d":"autocode::NoAction",
        \\     "ctrl-a":["workspace::Open", {"url":"https://example.test//x/*y*/",}],
        \\     "ctrl-k\t ctrl-s":"workspace::Initial"}},
        \\ {"context":"Workspace", "bindings":{"ctrl-k ctrl-s":"workspace::Final"}},
        \\ {"bindings":{"ctrl-b":["autocode::Unbind", "global::B"]}},]
        ,
    },
};

test "settings and theme fields merge and named overrides take precedence" {
    var cfg = try settings.Config.fromLayers(gpa, layers);
    defer cfg.deinit();
    const projected = cfg.projectUi(.light);
    try t.expectEqual(settings.Appearance.dark, projected.appearance);
    try t.expectEqual(@as(f32, 18.5), projected.theme.font_size);
    try t.expectEqual(@as(f32, 17), projected.buffer_font_size);
    try t.expectEqual(@as(f32, 0x80) / 255, projected.theme.background.a);
    try t.expectEqual(@as(f32, 0x33) / 255, projected.theme.surface.r);
    try t.expectEqual(@as(f32, 0xbb) / 255, projected.theme.border.r);
    try t.expectEqual(@as(f32, 0x11) / 255, projected.theme.text.r);
}

test "static theme and unavailable name fallback" {
    var cfg = try settings.Config.fromLayers(gpa, &.{.{
        .settings = "{\"theme\":\"autocode Dark Translucent\"}",
    }});
    defer cfg.deinit();
    try t.expectEqual(settings.Appearance.dark, cfg.projectUi(.light).appearance);
    try t.expectEqual(@as(f32, 0xcc) / 255, cfg.projectUi(.light).theme.background.a);
    var missing = try settings.Config.fromLayers(gpa, &.{.{
        .settings = "{\"theme\":{\"mode\":\"light\",\"light\":\"missing\"}}",
    }});
    defer missing.deinit();
    try t.expectEqual(settings.Appearance.light, missing.projectUi(.dark).appearance);
    try t.expectEqual(@as(f32, 0xdc) / 255, missing.projectUi(.dark).theme.background.r);
}

// The layers replace global Ctrl+B and then unbind it. The original default stays removed.
fn layeredBindings(cfg: *const settings.Config) ![]const settings.Binding {
    const merged = cfg.keymap();
    var kept: usize = 0;
    for (default_keymap) |binding| {
        if (binding.context.len == 0 and std.mem.eql(u8, binding.keystrokes, "ctrl-b")) continue;
        try t.expect(kept < merged.len);
        try t.expect(merged[kept].source == .default);
        try t.expectEqualStrings(binding.keystrokes, merged[kept].keystrokes);
        try t.expectEqualStrings(binding.action.name, merged[kept].action.name);
        kept += 1;
    }
    const user = merged[kept..];
    try t.expectEqual(@as(usize, 4), user.len);
    for (user) |binding| try t.expect(binding.source == .user);
    return user;
}

test "context-local removal, rebind, action input and latest definition order" {
    var cfg = try settings.Config.fromLayers(gpa, layers);
    defer cfg.deinit();
    const bindings = try layeredBindings(&cfg);
    try t.expectEqualStrings("", bindings[0].context);
    try t.expectEqualStrings("global::A", bindings[0].action.name);
    try t.expectEqualStrings("Workspace", bindings[1].context);
    try t.expectEqualStrings("ctrl-b", bindings[1].keystrokes);
    try t.expectEqualStrings("workspace::B", bindings[1].action.name);
    try t.expectEqualStrings("Workspace", bindings[2].context);
    try t.expectEqualStrings("ctrl-a", bindings[2].keystrokes);
    try t.expectEqualStrings("workspace::Open", bindings[2].action.name);
    try t.expect(bindings[2].use_key_equivalents);
    const url = bindings[2].action.input.?.object.get("url").?.string;
    try t.expectEqualStrings("https://example.test//x/*y*/", url);
    try t.expectEqualStrings("ctrl-k ctrl-s", bindings[3].keystrokes);
    try t.expectEqualStrings("workspace::Final", bindings[3].action.name);
    try t.expect(!bindings[3].use_key_equivalents);
}

test "keymap edit moves and unbinds exactly one context without rewriting JSONC" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const input =
        \\[ // user bindings
        \\  {"bindings":{"ctrl-alt-p":"workspace::Open"}},
        \\  {"context":"Workspace","use_key_equivalents":true,"bindings":{"ctrl-alt-p":"command_palette::Toggle"}}, // keep this
        \\]
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "keymap.json", .data = input });
    var moved = try settings.Config.saveKeymap(gpa, t.io, tmp.dir, .{
        .keys = "ctrl-alt-m",
        .previous_keys = "ctrl-alt-p",
        .context = "Workspace",
        .action = "command_palette::Toggle",
        .use_key_equivalents = true,
    }, null);
    defer moved.deinit();
    const last = moved.keymap()[moved.keymap().len - 1];
    try t.expectEqualStrings("ctrl-alt-m", last.keystrokes);
    try t.expectEqualStrings("Workspace", last.context);
    try t.expect(last.use_key_equivalents);
    var removed = try settings.Config.saveKeymap(gpa, t.io, tmp.dir, .{
        .keys = "ctrl-alt-m",
        .context = "Workspace",
        .action = null,
    }, null);
    defer removed.deinit();
    var found_global = false;
    for (removed.keymap()) |binding| {
        if (std.mem.eql(u8, binding.keystrokes, "ctrl-alt-p")) {
            try t.expectEqualStrings("", binding.context);
            try t.expectEqualStrings("workspace::Open", binding.action.name);
            found_global = true;
        }
        try t.expect(!std.mem.eql(u8, binding.keystrokes, "ctrl-alt-m"));
    }
    try t.expect(found_global);
    const bytes = try tmp.dir.readFileAlloc(t.io, "keymap.json", gpa, .limited(8192));
    defer gpa.free(bytes);
    try t.expect(std.mem.find(u8, bytes, "// keep this") != null);
}

test "JSONC preserves escapes, skips BOM and rejects malformed JSON" {
    var cfg = try settings.Config.fromLayers(gpa, &.{.{
        .settings = "\xef\xbb\xbf/* heading */{\"ui_font_size\":19, \"escaped\":\"\\\"//\"" ++
            ", /* after comma */ } // eof",
    }});
    defer cfg.deinit();
    try t.expectEqual(@as(f32, 19), cfg.projectUi(.light).theme.font_size);
    for ([_][]const u8{ "{,}", "[1,,]", "[1/*x*/2]", "{/*", "{\"x\":1,\"x\":2}" }) |bad| {
        try t.expectError(error.InvalidJson, settings.Config.fromLayers(gpa, &.{.{
            .settings = bad,
        }}));
    }
}

test "invalid supported fields do not silently become defaults" {
    try t.expectError(error.InvalidSettings, settings.Config.fromLayers(gpa, &.{.{
        .settings = "{\"ui_font_size\":0}",
    }}));
    try t.expectError(error.InvalidSettings, settings.Config.fromLayers(gpa, &.{.{
        .settings = "{\"ui_font_size\":1e100}",
    }}));
    try t.expectError(error.InvalidTheme, settings.Config.fromLayers(gpa, &.{.{
        .theme = "{\"themes\":[{\"name\":\"T\",\"appearance\":\"dark\"," ++
            "\"style\":{\"background\":\"#1_2345\"}}]}",
    }}));
    try t.expectError(error.InvalidKeymap, settings.Config.fromLayers(gpa, &.{.{
        .keymap = "[{\"bindings\":{\"ctrl-a\":[\"not-a-pair\"]}}]",
    }}));
}

test "syntax colors resolve specific scopes, overrides, and missing entries" {
    const Color = @import("zigui_ui").Color;
    var cfg = try settings.Config.fromLayers(gpa, &.{.{
        .settings =
        \\{"experimental.theme_overrides":{"syntax":{"keyword":{"color":"#333333"}}},
        \\ "theme_overrides":{"Custom":{"syntax":{"keyword":{"color":"#444444"}}}}}
        ,
        .theme =
        \\{"themes":[{"name":"Custom","appearance":"dark","style":{"syntax":{
        \\  "keyword":{"color":"#111111"}, "keyword.function":{"color":"#222222"},
        \\  "string":{"color":"#abcdef"}, "number":{"color":null}}}}]}
        ,
    }});
    defer cfg.deinit();
    const palette = cfg.projectNamedTheme("Custom").?.syntax;
    try t.expectEqual(Color.hex(0x444444), palette.color("keyword.return").?);
    try t.expectEqual(Color.hex(0x222222), palette.color("keyword.function.special").?);
    try t.expectEqual(Color.hex(0xabcdef), palette.color("string.escape").?);
    try t.expectEqual(Color.hex(0xfacc15), palette.color("number.float").?);
    try t.expectEqual(null, palette.color("unclassified"));
    try t.expectError(error.InvalidTheme, settings.Config.fromLayers(gpa, &.{.{
        .settings =
        \\{"experimental.theme_overrides":{"syntax":{"string":{"color":"oops"}}}}
        ,
    }}));
}

test "LSP settings merge per key and supported field without registering a server" {
    var cfg = try settings.Config.fromLayers(gpa, &.{
        .{ .settings =
        \\{"lsp":{
        \\  "zls":{"binary":{"path":"zls-dev","arguments":["--stdio"]},
        \\         "settings":{"old":true},"initialization_options":[1,2]},
        \\  "other":{"binary":{"path":"other-server"}}
        \\}}
        },
        .{ .settings =
        \\{"lsp":{"zls":{"binary":{"arguments":[]}, "settings":{"new":true}},
        \\        "other":{"binary":null}, "ignored":{"future_setting":true}}}
        },
    });
    defer cfg.deinit();
    try t.expect(cfg.languageServer("Zig") == null);
    const server = cfg.lsp_settings.get("zls");
    try t.expectEqualStrings("zls-dev", server.path.?);
    try t.expectEqual(@as(usize, 0), server.args.?.len);
    try t.expect(!server.configuration.?.object.contains("old"));
    try t.expect(server.configuration.?.object.get("new").?.bool);
    try t.expectEqual(@as(i64, 2), server.initialization_options.?.array.items[1].integer);
    try t.expect(cfg.lsp_settings.get("other").path == null);
    try t.expect(cfg.lsp_settings.get("ignored").configuration == null);
}

test "invalid LSP settings do not publish a config snapshot" {
    for ([_][]const u8{
        "{\"lsp\":[]}",
        "{\"lsp\":{\"zls\":false}}",
        "{\"lsp\":{\"zls\":{\"binary\":true}}}",
        "{\"lsp\":{\"zls\":{\"binary\":{\"path\":\"./zls\"}}}}",
        "{\"lsp\":{\"zls\":{\"binary\":{\"path\":7}}}}",
        "{\"lsp\":{\"zls\":{\"binary\":{\"arguments\":\"--stdio\"}}}}",
        "{\"lsp\":{\"zls\":{\"binary\":{\"arguments\":[false]}}}}",
        "{\"lsp\":{\"zls\":{\"binary\":{\"arguments\":[\"\\u0000\"]}}}}",
    }) |bad| try t.expectError(error.InvalidSettings, settings.Config.fromLayers(gpa, &.{.{ .settings = bad }}));
}

fn construct(allocator: std.mem.Allocator) !void {
    var cfg = try settings.Config.fromLayers(allocator, layers);
    defer cfg.deinit();
    _ = try layeredBindings(&cfg);
}

test "partial config construction releases memory on allocation failure" {
    try t.checkAllAllocationFailures(gpa, construct, .{});
}

fn fuzzJsonc(_: void, smith: *t.Smith) !void {
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..smith.sliceWithHash(&buffer, 1)];
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = @import("settings_json.zig");
    _ = json.parse(arena.allocator(), gpa, bytes) catch |err| switch (err) {
        error.InvalidJson => return,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

test "fuzz JSONC normalization and parsing" {
    try t.fuzz({}, fuzzJsonc, .{ .corpus = &.{
        "\x0e\x00\x00\x00[1,/* test */]",
        "\x09\x00\x00\x00[\"\\\"//\",]",
    } });
}

test "named theme catalog deduplicates and projects distinct palettes" {
    var config = try settings.Config.fromLayers(gpa, &.{.{
        .settings = "{\"theme\":\"Midnight\",\"ui_font_size\":17}",
        .theme =
        \\ {"themes":[
        \\   {"name":"Midnight","appearance":"dark","style":{"background":"#102030"}},
        \\   {"name":"autocode Dark","style":{"background":"#304050"}},
        \\   {"name":"A Day","appearance":"light"}
        \\ ]}
        ,
    }});
    defer config.deinit();
    const expected = [_][]const u8{
        "Midnight", "autocode Dark", "autocode Dark Translucent", "A Day", "autocode Light",
    };
    const choices = config.themeCatalog();
    try t.expectEqual(expected.len, choices.len);
    for (choices, expected) |item, name| try t.expectEqualStrings(name, item.name);
    try t.expectEqualStrings("Midnight", config.configuredThemeName(.light));
    const original = config.projectUi(.light);
    const other = config.projectNamedTheme("autocode Dark").?;
    try t.expectEqual(original.appearance, other.appearance);
    try t.expect(!std.meta.eql(original.theme.background, other.theme.background));
    try t.expectEqual(@as(f32, 17), other.theme.font_size);
    try t.expect(config.projectNamedTheme("Unavailable") == null);
}

test "agent send shortcut follows settings layers" {
    const modifier: settings.Layer = .{ .settings =
        \\{"agent_chat":{"send_with":"modifier_enter"}}
    };
    var config = try settings.Config.fromLayers(gpa, &.{modifier});
    defer config.deinit();
    try t.expectEqual(@as(u8, 1), config.editor.get(.agent_chat_send_with, null).?.choice);
    var overridden = try settings.Config.fromLayers(gpa, &.{
        modifier,
        .{ .settings = "{\"agent_chat\":{\"send_with\":\"enter\"}}" },
    });
    defer overridden.deinit();
    try t.expectEqual(@as(u8, 0), overridden.editor.get(.agent_chat_send_with, null).?.choice);
}
