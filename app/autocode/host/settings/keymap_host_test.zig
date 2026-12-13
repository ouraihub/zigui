//! Hidden-window integration of the keymap editor and command dispatch.
const std = @import("std");
const ui = @import("zigui_ui");
const Config = @import("autocode_settings").Config;
const Workbench = @import("../../workbench.zig").Workbench;
const settings_window = @import("settings_window.zig");
const settings_projection = @import("settings_projection.zig");
const click = @import("../../startup/startup_smoke.zig").clickWindow;

/// Hovers for one frame before pressing, as a real pointer does.
fn hoverClick(window: *ui.platform.Window, label: []const u8) !void {
    const node = for (window.ctx.nodes.items) |n| {
        if (n.interactive and std.mem.eql(u8, n.name orelse continue, label)) break n;
    } else return error.SettingsControlMissing;
    window.ctx.input.pointer = node.rect.center();
    window.frame();
    try click(window, label);
}

test "keymap settings hands off to the editor and saved shortcuts dispatch without restarting" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var config = try Config.load(t.allocator, t.io, tmp.dir);
    defer config.deinit();
    var text = try ui.FakeText.init(t.allocator);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{
        .allocator = t.allocator,
        .config = &config,
        .config_dir = tmp.dir,
        .window = &window,
        .log = .disabled,
        .io = t.io,
        .terminal_fixture = true,
        .locale_override = .en,
        .shell = .{ .locale = .en },
    };
    app.shell.setKeymap(config.keymap());
    try window.init(t.allocator, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{
        .size = .{ .w = 900, .h = 650 },
        .visible = false,
        .gpu = null,
        .frame_hooks = .{ .ptr = &app, .before = Workbench.beforeFrame, .after = Workbench.afterFrame },
    });
    defer window.deinit();
    defer app.deinit();
    app.shell.preferences.show(.keymap);
    try settings_window.open(&app, false, null);
    try click(app.settings_window.?, "Open Keymap");
    window.frame(); // Apply the detached settings intent and close that window.
    try t.expect(app.settings_window == null);
    try t.expectEqual(.keymap, app.shell.active_tab);
    window.frame();
    try hoverClick(&window, "Create Keybinding");
    try click(&window, "Shortcut sequence");
    window.ctx.input.pushText("ctrl-alt-p");
    window.frame();
    try hoverClick(&window, "Save Keybinding");
    try t.expect(app.shell.keymap.status == .saved);
    try hoverClick(&window, "Close keymap");
    try t.expect(!app.shell.keymap.open);
    window.ctx.input.pushKey(.{ .key = .character, .character = 'p', .mods = .{ .ctrl = true, .alt = true } });
    window.frame();
    try t.expect(app.shell.navigation.open);

    // The saved override survives a fresh load from disk.
    var reloaded = try Config.load(t.allocator, t.io, tmp.dir);
    defer reloaded.deinit();
    const last = reloaded.keymap()[reloaded.keymap().len - 1];
    try t.expectEqualStrings("ctrl-alt-p", last.keystrokes);
    try t.expectEqualStrings("command_palette::Toggle", last.action.name);
    try t.expectEqual(.user, last.source);
}

test "zoom shortcuts change the editor font size for this session only" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var config = try Config.load(t.allocator, t.io, tmp.dir);
    defer config.deinit();
    var text = try ui.FakeText.init(t.allocator);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{
        .allocator = t.allocator,
        .config = &config,
        .config_dir = tmp.dir,
        .window = &window,
        .log = .disabled,
        .io = t.io,
        .terminal_fixture = true,
        .locale_override = .en,
        .shell = .{ .locale = .en },
    };
    app.shell.setKeymap(config.keymap());
    try window.init(t.allocator, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{
        .size = .{ .w = 900, .h = 650 },
        .visible = false,
        .gpu = null,
        .frame_hooks = .{ .ptr = &app, .before = Workbench.beforeFrame, .after = Workbench.afterFrame },
    });
    defer window.deinit();
    defer app.deinit();
    settings_projection.settingsChanged(&app);
    const configured = app.shell.workspace.font_size;
    const ctrl: ui.input.Mods = .{ .ctrl = true };
    const press = struct {
        fn key(w: *ui.platform.Window, char: u21, mods: ui.input.Mods) void {
            w.ctx.input.pushKey(.{ .key = .character, .character = char, .mods = mods });
            w.frame();
        }
    }.key;
    press(&window, '=', ctrl);
    press(&window, '=', ctrl);
    try t.expectEqual(configured + 2, app.shell.workspace.font_size);
    try t.expectEqual(configured + 2, app.shell.workspace.buffer_typeface.?.size);
    press(&window, '-', ctrl);
    try t.expectEqual(configured + 1, app.shell.workspace.font_size);
    for (0..120) |_| press(&window, '=', ctrl);
    try t.expectEqual(@as(f32, 100), app.shell.workspace.font_size);
    press(&window, '0', ctrl);
    try t.expectEqual(configured, app.shell.workspace.font_size);
    try t.expectEqual(@as(?f32, null), app.buffer_zoom);
    for (0..20) |_| press(&window, '-', ctrl);
    try t.expectEqual(@as(f32, 6), app.shell.workspace.font_size);
    // Session-only: nothing is written to settings.json.
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "settings.json", .{}));
}

test "preferences file preserves drafts and applies only a valid conflict-free save" {
    const t = std.testing;
    const name = "settings.json";
    const original = "\xef\xbb\xbf{\r\n  // Keep this comment\r\n  \"buffer_font_size\": 17,\r\n}\r\n";
    const updated = "{\n  // Keep this comment\n  \"buffer_font_size\": 22,\n}\n";
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = original });
    var config = try Config.load(t.allocator, t.io, tmp.dir);
    defer config.deinit();
    var text = try ui.FakeText.init(t.allocator);
    defer text.deinit();
    var window: ui.platform.Window = undefined;
    var app: Workbench = .{
        .allocator = t.allocator,
        .config = &config,
        .config_dir = tmp.dir,
        .window = &window,
        .log = .disabled,
        .io = t.io,
        .terminal_fixture = true,
        .locale_override = .en,
        .shell = .{ .locale = .en },
    };
    try window.init(t.allocator, text.system(), ui.View.init(&app.shell, @TypeOf(app.shell).view), .{
        .size = .{ .w = 900, .h = 650 },
        .visible = false,
        .gpu = null,
        .frame_hooks = .{ .ptr = &app, .before = Workbench.beforeFrame, .after = Workbench.afterFrame },
    });
    defer window.deinit();
    defer app.deinit();
    app.shell.revealWorkspace();
    app.shell.preferences.show(.appearance);
    try settings_window.open(&app, false, null);
    try click(app.settings_window.?, "Edit in settings.json");
    window.frame();
    try t.expect(app.settings_window == null);
    try t.expectEqual(.settings_file, app.shell.active_tab);
    try t.expect(app.shell.workspace_open and app.workspace_path == null);

    const doc = &app.shell.settings_file;
    const checkDisk = struct {
        fn check(dir: std.Io.Dir, expected: []const u8) !void {
            const actual = try dir.readFileAlloc(t.io, name, t.allocator, .limited(1024));
            defer t.allocator.free(actual);
            try t.expectEqualStrings(expected, actual);
        }
    }.check;
    try doc.buffer.?.setText("{oops");
    window.frame();
    try hoverClick(&window, "Save");
    try t.expectEqual(.invalid, doc.notice.?);
    try checkDisk(tmp.dir, original);
    try t.expect(!Workbench.allowClose(&app));
    try t.expectEqualStrings("{oops", doc.buffer.?.text());

    try doc.buffer.?.setText(updated);
    window.frame();
    try hoverClick(&window, "Preferences file editor");
    window.ctx.input.pushKey(.{ .key = .s, .mods = .{ .ctrl = true } });
    window.frame();
    try t.expectEqual(.saved, doc.notice.?);
    try t.expectEqual(@as(f32, 22), app.shell.workspace.font_size);
    try t.expect(!doc.dirty());
    try checkDisk(tmp.dir, "\xef\xbb\xbf{\r\n  // Keep this comment\r\n  \"buffer_font_size\": 22,\r\n}\r\n");

    const external = "{\"buffer_font_size\": 19}\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = external });
    try doc.buffer.?.setText("{}\n");
    window.frame();
    try hoverClick(&window, "Save");
    try t.expectEqual(.conflict, doc.notice.?);
    try checkDisk(tmp.dir, external);
    try t.expectEqualStrings("{}\n", doc.buffer.?.text());
    try hoverClick(&window, "Close preferences file");
    window.frame();
    try hoverClick(&window, "Discard");
    try t.expectEqual(.workspace, app.shell.active_tab);
    try t.expect(doc.buffer == null);
    try checkDisk(tmp.dir, external);
}
