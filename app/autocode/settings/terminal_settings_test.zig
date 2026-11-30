const std = @import("std");
const Config = @import("root.zig").Config;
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

fn expectFile(dir: std.Io.Dir, expected: []const u8) !void {
    const actual = try dir.readFileAlloc(t.io, "settings.json", gpa, .limited(4096));
    defer gpa.free(actual);
    try t.expectEqualStrings(expected, actual);
}
