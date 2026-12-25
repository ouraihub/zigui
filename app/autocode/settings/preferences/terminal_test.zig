const std = @import("std");
const Config = @import("../root.zig").Config;
const t = std.testing;
const gpa = t.allocator;

fn parse(source: []const u8) !Config {
    return Config.fromLayers(gpa, &.{.{ .settings = source }});
}

test "terminal defaults and Rust-compatible fields merge independently" {
    var defaults = try Config.fromLayers(gpa, &.{});
    defer defaults.deinit();
    try t.expect(defaults.terminal.shell == .system);
    try t.expect(defaults.terminal.working_directory == .current_project_directory);
    try t.expectEqual(@as(usize, 0), defaults.terminal.env.len);
    try t.expectEqual(null, defaults.terminal.font_size);
    try t.expectEqual(null, defaults.terminal.font_family);
    try t.expectEqual(null, defaults.terminal.font_fallbacks);
    try t.expectEqual(null, defaults.buffer_font_family);
    try t.expectEqual(@as(usize, 0), defaults.buffer_font_fallbacks.len);

    var config = try Config.fromLayers(gpa, &.{
        .{ .settings =
        \\{"terminal":{"shell":{"program":"cmd.exe"},"font_size":96,
        \\ "working_directory":{"always":{"directory":"C:\\work"}},"env":{"Path":"","Ü":"value"}}}
        },
        .{ .settings =
        \\{"terminal":{"shell":{"with_arguments":{"program":"pwsh.exe","args":["-NoProfile",""],
        \\ "title_override":"Ignored by Zig"}},"font_size":null}}
        },
    });
    defer config.deinit();
    try t.expectEqualStrings("pwsh.exe", config.terminal.shell.program.program);
    try t.expectEqual(@as(usize, 2), config.terminal.shell.program.args.len);
    try t.expectEqualStrings("", config.terminal.shell.program.args[1]);
    try t.expectEqualStrings("C:\\work", config.terminal.working_directory.always);
    try t.expectEqualStrings("Path", config.terminal.env[0].name);
    try t.expectEqualStrings("", config.terminal.env[0].value);
    try t.expectEqual(null, config.terminal.font_size);
}

test "terminal font overrides merge independently and preserve fallback order" {
    const base: @import("../root.zig").Layer = .{ .settings =
        \\{"buffer_font_family":"Buffer Mono","buffer_font_fallbacks":["Buffer Z","Buffer A"],
        \\ "terminal":{"font_family":"Terminal Mono","font_fallbacks":["Terminal Z","Noto Sans CJK"]}}
    };
    const layer: @import("../root.zig").Layer = .{
        .settings = "{\"buffer_font_family\":\"Other Mono\",\"terminal\":{\"font_family\":null}}",
    };
    var merged = try Config.fromLayers(gpa, &.{ base, layer });
    defer merged.deinit();
    try t.expectEqual(null, merged.terminal.font_family);
    try t.expectEqualStrings("Other Mono", merged.buffer_font_family.?);
    try expectFonts(&.{ "Terminal Z", "Noto Sans CJK" }, merged.terminal.font_fallbacks.?);
    try expectFonts(&.{ "Buffer Z", "Buffer A" }, merged.buffer_font_fallbacks);

    var inherited = try Config.fromLayers(gpa, &.{ base, .{ .settings = "{\"terminal\":{\"font_fallbacks\":null}}" } });
    defer inherited.deinit();
    try t.expectEqualStrings("Terminal Mono", inherited.terminal.font_family.?);
    try t.expectEqual(null, inherited.terminal.font_fallbacks);
    try expectFonts(&.{ "Buffer Z", "Buffer A" }, inherited.terminal.font_fallbacks orelse inherited.buffer_font_fallbacks);

    var empty = try Config.fromLayers(gpa, &.{ base, .{ .settings = "{\"terminal\":{\"font_fallbacks\":[]}}" } });
    defer empty.deinit();
    try expectFonts(&.{}, empty.terminal.font_fallbacks.?);
}

test "terminal and buffer font settings reject invalid values" {
    for ([_][]const u8{
        "{\"terminal\":{\"font_family\":[]}}",
        "{\"terminal\":{\"font_family\":\"\"}}",
        "{\"terminal\":{\"font_family\":\"A\\u0000B\"}}",
        "{\"terminal\":{\"font_fallbacks\":\"A, B\"}}",
        "{\"terminal\":{\"font_fallbacks\":[\"A\",null]}}",
        "{\"buffer_font_family\":1}",
        "{\"buffer_font_fallbacks\":[\"\"]}",
        "{\"buffer_font_fallbacks\":[\"A\\u0000B\"]}",
    }) |source| try t.expectError(error.InvalidSettings, parse(source));
}

test "terminal rejects malformed launch input and Windows case-insensitive env collisions" {
    for ([_][]const u8{
        "{\"terminal\":null}",
        "{\"terminal\":{\"shell\":{\"program\":\"\"}}}",
        "{\"terminal\":{\"shell\":{\"with_arguments\":{\"program\":\"cmd\",\"args\":[\"\\u0000\"]}}}}",
        "{\"terminal\":{\"shell\":{\"with_arguments\":{\"program\":\"cmd\"}}}}",
        "{\"terminal\":{\"working_directory\":{\"always\":\"C:\\\\work\"}}}",
        "{\"terminal\":{\"env\":{\"Path\":\"a\",\"PATH\":\"b\"}}}",
        "{\"terminal\":{\"env\":{\"Ü\":\"a\",\"ü\":\"b\"}}}",
        "{\"terminal\":{\"env\":{\"=C:\":\"a\"}}}",
        "{\"terminal\":{\"env\":{\"NAME\":\"\\u0000\"}}}",
        "{\"terminal\":{\"font_size\":5.999999999}}",
        "{\"terminal\":{\"font_size\":96.000000001}}",
        "{\"terminal\":{\"font_size\":\"16\"}}",
    }) |source| try t.expectError(error.InvalidSettings, parse(source));
}

test "terminal save replaces only the selected JSONC value and round trips" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = "settings.json";
    const prefix = "\xef\xbb\xbf" ++
        \\// heading
        \\{"term\u0069nal":{"env":{"Path":"existing",},"sh\u0065ll": /* keep */
    ;
    const suffix =
        \\,"font_size":14,"unknown":[1,2,],},"other":{"shell":"do not touch",},}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = prefix ++ "\"system\"" ++ suffix });
    var saved = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .shell = .{ .program = .{
        .program = "pwsh.exe",
        .args = &.{ "-NoProfile", "" },
    } } });
    defer saved.deinit();
    try t.expectEqualStrings("-NoProfile", saved.terminal.shell.program.args[0]);
    const expected = prefix ++ "{\"with_arguments\":{\"program\":\"pwsh.exe\",\"args\":[\"-NoProfile\",\"\"]}}" ++ suffix;
    try expectFile(tmp.dir, expected);
    try t.expectError(error.InvalidSettings, Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_size = std.math.nan(f32) }));
    try expectFile(tmp.dir, expected);

    var minimum = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_size = 6 });
    defer minimum.deinit();
    try t.expectEqual(@as(?f32, 6), minimum.terminal.font_size);

    var cwd = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .working_directory = .{ .always = "C:\\work" } });
    defer cwd.deinit();
    var font = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_size = null });
    defer font.deinit();
    var reloaded = try Config.load(gpa, t.io, tmp.dir);
    defer reloaded.deinit();
    try t.expectEqualStrings("C:\\work", reloaded.terminal.working_directory.always);
    try t.expectEqualStrings("existing", reloaded.terminal.env[0].value);
    try t.expectEqual(null, reloaded.terminal.font_size);
}

test "terminal save creates settings and leaves invalid sibling preferences untouched" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var created = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .working_directory = .always_home });
    defer created.deinit();
    try expectFile(tmp.dir, "{\"terminal\": {\"working_directory\": \"always_home\"}}\n");
    var program = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .shell = .{ .program = .{ .program = "cmd.exe" } } });
    defer program.deinit();
    try t.expectEqualStrings("cmd.exe", program.terminal.shell.program.program);
    try expectFile(tmp.dir, "{\"terminal\": {\"shell\": {\"program\":\"cmd.exe\"}, \"working_directory\": \"always_home\"}}\n");
    const invalid = "{\"terminal\":{\"env\":{\"PATH\":\"a\",\"path\":\"b\"}}}";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = invalid });
    try t.expectError(error.InvalidSettings, Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_size = 18 }));
    try expectFile(tmp.dir, invalid);
}

test "terminal font family saves one JSONC member and resets to inheritance" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const prefix = "\xef\xbb\xbf" ++
        \\// heading
        \\{"buffer_font_family":"Buffer Mono","terminal":{"font\u005ffamily": /* keep */
    ;
    const suffix =
        \\,"font_fallbacks":["Fallback Z", /* keep order */ "Fallback A",],},"unknown":1,}
    ;
    const original = prefix ++ "\"Terminal \\u004dono\"" ++ suffix;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = original });

    var unchanged = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_family = "Terminal Mono" });
    defer unchanged.deinit();
    try expectFile(tmp.dir, original);
    for ([_][]const u8{ "", "A\x00B", "\xff" }) |invalid| {
        try t.expectError(error.InvalidSettings, Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_family = invalid }));
        try expectFile(tmp.dir, original);
    }

    const family = "Noto \"Mono\" 字";
    var saved = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_family = family });
    defer saved.deinit();
    try t.expectEqualStrings(family, saved.terminal.font_family.?);
    try expectFile(tmp.dir, prefix ++ "\"Noto \\\"Mono\\\" 字\"" ++ suffix);
    var reloaded = try Config.load(gpa, t.io, tmp.dir);
    defer reloaded.deinit();
    try t.expectEqualStrings(family, reloaded.terminal.font_family.?);
    try expectFonts(&.{ "Fallback Z", "Fallback A" }, reloaded.terminal.font_fallbacks.?);

    var reset = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_family = null });
    defer reset.deinit();
    try t.expectEqual(null, reset.terminal.font_family);
    try t.expectEqualStrings("Buffer Mono", reset.buffer_font_family.?);
    try expectFile(tmp.dir, prefix ++ "null" ++ suffix);
}

test "terminal display and behavior edits preserve sibling JSONC members" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const source =
        \\{"terminal":{"scrollbar":{"show": /* keep */ null,"other":1,},
        \\"line_height":{"custom":1.7},"detect_venv":{"on":{"directories":[".venv"]}},
        \\"font_features":{"liga":false,"ss01":2},"max_scroll_history_lines":500000}}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "settings.json", .data = source });
    var updated = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .scrollbar = .always });
    defer updated.deinit();
    try t.expect(updated.terminal.scrollbar == .always);
    try t.expectEqual(@as(f32, 1.7), updated.terminal.line_height);
    try t.expectEqualStrings(".venv", updated.terminal.detect_venv.?[0]);
    try t.expectEqual(@as(u32, 2), updated.terminal.font_features[1].value);
    try t.expectEqual(@as(u32, 100_000), updated.terminal.max_scroll_history_lines);
    const expected = try std.mem.replaceOwned(u8, gpa, source, "null", "\"always\"");
    defer gpa.free(expected);
    try expectFile(tmp.dir, expected);
    try t.expectError(error.InvalidSettings, Config.saveTerminal(gpa, t.io, tmp.dir, .{ .font_weight = 99 }));
    try expectFile(tmp.dir, expected);
    var next = try Config.saveTerminal(gpa, t.io, tmp.dir, .{ .breadcrumbs = true });
    defer next.deinit();
    try t.expect(next.terminal.breadcrumbs);
    try t.expect(next.terminal.scrollbar == .always);
}

fn expectFonts(expected: []const []const u8, actual: []const []const u8) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try t.expectEqualStrings(want, got);
}

fn expectFile(dir: std.Io.Dir, expected: []const u8) !void {
    const actual = try dir.readFileAlloc(t.io, "settings.json", gpa, .limited(4096));
    defer gpa.free(actual);
    try t.expectEqualStrings(expected, actual);
}
