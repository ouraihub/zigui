const std = @import("std");
const builtin = @import("builtin");
const identity = @import("spec.zig");
const paths = @import("global_paths.zig");
const global = @import("global.zig");
const destination = @import("global_destination.zig");
const ownership = @import("global_ownership.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const path = std.fs.path;
const mem = std.mem;
const Map = std.process.Environ.Map;
const Runner = identity.Runner;
const Spec = identity.Spec;
const Manager = global.Manager;
const Tools = global.Tools;
const prepareWith = global.test_api.prepareWith;
const removeWith = global.test_api.removeWith;
const Destination = destination.Destination;
const reportedRoot = destination.reportedRoot;
const pathLine = destination.pathLine;
const prove = ownership.prove;
const shimReferences = ownership.shimReferences;
const absolute = paths.absolute;
const exists = paths.exists;
const isJs = paths.isJs;
const query_timeout = 15_000;
const remove_timeout = 120_000;

const testing = std.testing;
const test_spec: Spec = .{ .id = "fixture", .bin = "fixture", .package = "@example/fixture", .version = "1.0.0" };
const test_manifest =
    \\{"name":"@example/fixture","version":"9.0.0","bin":{"fixture":"./dist/cli.js"}}
;

const Fixture = struct {
    const npm_layout = if (builtin.os.tag == .windows) "node_modules" else "lib/node_modules";
    const npm_bin = if (builtin.os.tag == .windows) "." else "bin";
    const pkg = npm_layout ++ "/@example/fixture";
    const manifest = pkg ++ "/package.json";
    const entry = pkg ++ "/dist/cli.js";
    const shim = npm_bin ++ "/fixture.cmd";
    const shim_target = (if (builtin.os.tag == .windows) "" else "../lib/") ++ "node_modules/@example/fixture/dist/cli.js";
    const shim_contents = "@node \"%~dp0/" ++ shim_target ++ "\" %*\r\n";

    fn populate(tmp: Dir) !void {
        try tmp.createDirPath(testing.io, pkg ++ "/dist");
        try tmp.createDirPath(testing.io, "bin");
        try writeFixture(tmp, manifest, test_manifest);
        try writeFixture(tmp, entry, "#!/usr/bin/env node\n");
        try writeFixture(tmp, shim, shim_contents);
        try writeFixture(tmp, "manager.exe", "synthetic runner, never executed");
        try writeFixture(tmp, "npm-cli.js", "synthetic prefix, never executed");
    }
};

fn writeFixture(dir: Dir, sub_path: []const u8, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
}

fn fixturePath(a: Allocator, tmp: Dir, file: []const u8) ![]const u8 {
    return tmp.realPathFileAlloc(testing.io, file, a);
}

fn fixtureEnv(a: Allocator, tmp: Dir) !Map {
    var env: Map = .init(a);
    errdefer env.deinit();
    try env.put("FIXTURE_DIR", try fixturePath(a, tmp, "."));
    try env.put("FIXTURE_ROOT", try fixturePath(a, tmp, Fixture.npm_layout));
    try env.put("FIXTURE_BIN", try fixturePath(a, tmp, Fixture.npm_bin));
    try env.put("FIXTURE_SHIM", try fixturePath(a, tmp, Fixture.shim));
    try env.put("NODE_OPTIONS", "not inherited");
    try env.put("NPM_CONFIG_PREFIX", "preserved for discovery");
    return env;
}

fn fakeNpm(a: Allocator, io: Io, args: []const []const u8, cwd: ?[]const u8, supplied: ?*const Map, timeout: u32) ![]u8 {
    const env = supplied orelse return error.MissingEnvironment;
    try testing.expect(cwd != null and absolute(cwd.?));
    try testing.expect(env.get("NODE_OPTIONS") == null);
    try testing.expectEqualStrings("preserved for discovery", env.get("NPM_CONFIG_PREFIX").?);
    const root = env.get("FIXTURE_ROOT").?;
    const bin = env.get("FIXTURE_BIN").?;
    const dir = env.get("FIXTURE_DIR").?;
    const first: usize = if (isJs(args[1])) 2 else 1;
    const words = args[first..];
    if (mem.eql(u8, words[0], "--global-dir")) {
        const prefix = path.dirname(root).?;
        try testing.expectEqualStrings(prefix, words[1]);
        try testing.expectEqualStrings("--global-bin-dir", words[2]);
        try testing.expectEqualStrings(bin, words[3]);
        if (timeout == query_timeout) {
            try testing.expectEqual(@as(usize, 6), words.len);
            try testing.expectEqualStrings("-g", words[5]);
            if (mem.eql(u8, words[4], "root")) return a.dupe(u8, root);
            try testing.expectEqualStrings("bin", words[4]);
            return a.dupe(u8, bin);
        }
        try testing.expectEqual(@as(u32, remove_timeout), timeout);
        try testing.expectEqual(@as(usize, 8), words.len);
        for ([_][]const u8{ "remove", "--global", "--ignore-scripts", test_spec.package }, words[4..]) |expected, word| try testing.expectEqualStrings(expected, word);
        return a.dupe(u8, "");
    }
    if (timeout == query_timeout) {
        if (mem.eql(u8, words[0], "bin")) return a.dupe(u8, bin);
        if (mem.eql(u8, words[0], "root")) return a.dupe(u8, root);
        try testing.expectEqual(@as(usize, 4), words.len);
        for ([_][]const u8{ "--global", "--prefix", dir, "root" }, words) |expected, word| try testing.expectEqualStrings(expected, word);
        return a.dupe(u8, env.get("FIXTURE_CHANGED_ROOT") orelse root);
    }
    try testing.expectEqual(@as(u32, remove_timeout), timeout);
    try testing.expectEqual(@as(usize, 6), words.len);
    for ([_][]const u8{ "--global", "--prefix", dir, "uninstall", "--ignore-scripts", test_spec.package }, words) |expected, word| try testing.expectEqualStrings(expected, word);
    if (env.get("FIXTURE_REMOVE") != null) {
        var tmp = try Dir.openDirAbsolute(io, dir, .{});
        defer tmp.close(io);
        try tmp.deleteFile(io, Fixture.entry);
        try tmp.deleteFile(io, Fixture.manifest);
        try tmp.deleteDir(io, Fixture.pkg ++ "/dist");
        try tmp.deleteDir(io, Fixture.pkg);
        try tmp.deleteFile(io, Fixture.shim);
    }
    return a.dupe(u8, "");
}

test "npm confirmation pins scoped package and verifies removal by the manager" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try Fixture.populate(tmp.dir);
    var env = try fixtureEnv(a, tmp.dir);
    defer env.deinit();
    const tool: Runner = .{ .exe = try fixturePath(a, tmp.dir, "manager.exe"), .prefix = try fixturePath(a, tmp.dir, "npm-cli.js") };
    const tools: Tools = .{ .npm = tool };
    const exe = env.get("FIXTURE_SHIM").?;
    const plan = try prepareWith(a, testing.io, tools, &env, test_spec, exe, fakeNpm);
    try testing.expectEqual(Manager.npm, plan.manager);
    try testing.expectEqualStrings(env.get("FIXTURE_ROOT").?, plan.root);
    const args = try plan.command(a);
    try testing.expectEqualStrings(tool.prefix.?, args[1]);
    try testing.expectEqualStrings("--ignore-scripts", args[6]);
    try testing.expectEqualStrings(test_spec.package, args[7]);

    try testing.expectError(error.AmbiguousInstallation, prepareWith(a, testing.io, .{ .npm = tool, .pnpm = tool }, &env, test_spec, exe, fakeNpm));
    try tmp.dir.createDirPath(testing.io, "other/node_modules");
    try env.put("FIXTURE_CHANGED_ROOT", try fixturePath(a, tmp.dir, "other/node_modules"));
    try testing.expectError(error.InstallationChanged, removeWith(a, testing.io, tools, &env, test_spec, plan, fakeNpm));
    _ = env.swapRemove("FIXTURE_CHANGED_ROOT");
    try testing.expectError(error.IncompleteRemoval, removeWith(a, testing.io, tools, &env, test_spec, plan, fakeNpm));
    try env.put("FIXTURE_REMOVE", "yes");
    try removeWith(a, testing.io, tools, &env, test_spec, plan, fakeNpm);
    try testing.expect(!(try exists(testing.io, exe)));
    try testing.expect(try exists(testing.io, plan.root));
}

fn neverInvoke(_: Allocator, _: Io, _: []const []const u8, _: ?[]const u8, _: ?*const Map, _: u32) ![]u8 {
    return error.UnexpectedManagerCall;
}

test "confirmation invalidates target, manifest, entry, shim and runner changes before a manager call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try Fixture.populate(tmp.dir);
    var env = try fixtureEnv(a, tmp.dir);
    defer env.deinit();
    const tools: Tools = .{ .npm = .{ .exe = try fixturePath(a, tmp.dir, "manager.exe"), .prefix = try fixturePath(a, tmp.dir, "npm-cli.js") } };
    const exe = env.get("FIXTURE_SHIM").?;
    const plan = try prepareWith(a, testing.io, tools, &env, test_spec, exe, fakeNpm);
    var changed = test_spec;
    changed.id = "another";
    try testing.expectError(error.InstallationChanged, removeWith(a, testing.io, tools, &env, changed, plan, neverInvoke));

    for ([_][]const u8{ Fixture.manifest, Fixture.entry, Fixture.shim, "manager.exe", "npm-cli.js" }) |file| {
        const saved = try tmp.dir.readFileAlloc(testing.io, file, a, .limited(4096));
        try writeFixture(tmp.dir, file, "replacement");
        try testing.expectError(error.InstallationChanged, removeWith(a, testing.io, tools, &env, test_spec, plan, neverInvoke));
        try writeFixture(tmp.dir, file, saved);
    }
    const entry = try fixturePath(a, tmp.dir, Fixture.entry);
    _ = try prepareWith(a, testing.io, tools, &env, test_spec, entry, fakeNpm);
    try writeFixture(tmp.dir, Fixture.manifest, "{\"name\":\"@example/fixture\",\"bin\":\"../outside.js\"}");
    try testing.expectError(error.UnverifiedInstallation, prepareWith(a, testing.io, tools, &env, test_spec, exe, fakeNpm));
    try writeFixture(tmp.dir, Fixture.manifest, test_manifest);
    try writeFixture(tmp.dir, Fixture.shim, "@echo \"%~dp0/" ++ Fixture.shim_target ++ "\"\r\n");
    try testing.expectError(error.UnverifiedInstallation, prepareWith(a, testing.io, tools, &env, test_spec, exe, fakeNpm));
    try writeFixture(tmp.dir, Fixture.shim, "@echo unrelated\r\n" ++ Fixture.shim_contents);
    try testing.expectError(error.UnverifiedInstallation, prepareWith(a, testing.io, tools, &env, test_spec, exe, fakeNpm));
}

fn fakeBun(a: Allocator, _: Io, args: []const []const u8, _: ?[]const u8, supplied: ?*const Map, timeout: u32) ![]u8 {
    const env = supplied.?;
    const bin = env.get("FIXTURE_BIN").?;
    const prefix = path.dirname(env.get("FIXTURE_ROOT").?).?;
    if (env.get("BUN_INSTALL_GLOBAL_DIR")) |pinned| {
        try testing.expectEqualStrings(prefix, pinned);
        try testing.expectEqualStrings(bin, env.get("BUN_INSTALL_BIN").?);
    } else try testing.expectEqual(@as(u32, query_timeout), timeout);
    if (timeout == query_timeout) {
        try testing.expectEqual(@as(usize, 4), args.len);
        try testing.expectEqualStrings("pm", args[1]);
        try testing.expectEqualStrings("-g", args[3]);
        if (mem.eql(u8, args[2], "ls")) return std.fmt.allocPrint(a, "{s} node_modules (1)\n", .{prefix});
        try testing.expectEqualStrings("bin", args[2]);
        return a.dupe(u8, bin);
    }
    try testing.expectEqual(@as(u32, remove_timeout), timeout);
    try testing.expectEqual(@as(usize, 5), args.len);
    for ([_][]const u8{ "remove", "-g", "--ignore-scripts", test_spec.package }, args[1..]) |expected, word| try testing.expectEqualStrings(expected, word);
    return a.dupe(u8, "");
}

test "Bun companion uniquely proves a native launcher; shell and companion contents are read only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try Fixture.populate(tmp.dir);
    try writeFixture(tmp.dir, Fixture.npm_bin ++ "/fixture.exe", "stand-in for Bun's native launcher");
    const companion = Fixture.npm_bin ++ "/fixture.bunx";
    const units = std.unicode.utf8ToUtf16LeStringLiteral(Fixture.shim_target ++ "\"\x00bun\x00");
    try writeFixture(tmp.dir, companion, mem.sliceAsBytes(units[0..units.len]));
    const exe = try fixturePath(a, tmp.dir, Fixture.npm_bin ++ "/fixture.exe");
    const root = try fixturePath(a, tmp.dir, Fixture.npm_layout);
    const bin = try fixturePath(a, tmp.dir, Fixture.npm_bin);
    const prefix = path.dirname(root).?;
    const dest: Destination = .{ .root = root, .bin = bin, .prefix = prefix };
    const tool: Runner = .{ .exe = try fixturePath(a, tmp.dir, "manager.exe") };
    var env = try fixtureEnv(a, tmp.dir);
    defer env.deinit();
    const tools: Tools = .{ .bun = tool };
    const plan = try prepareWith(a, testing.io, tools, &env, test_spec, exe, fakeBun);
    try testing.expectEqual(Manager.bun, plan.manager);
    try testing.expectError(error.IncompleteRemoval, removeWith(a, testing.io, tools, &env, test_spec, plan, fakeBun));
    const args = try plan.command(a);
    try testing.expectEqualStrings("--ignore-scripts", args[3]);
    try testing.expect((try prove(a, testing.io, test_spec, exe, prefix, .npm, tool, dest)) == null);
    try writeFixture(tmp.dir, companion, "invalid");
    try testing.expectError(error.InstallationChanged, removeWith(a, testing.io, tools, &env, test_spec, plan, neverInvoke));
    const entry = try fixturePath(a, tmp.dir, Fixture.entry);
    try testing.expect(try shimReferences(a, testing.io, "#!/bin/sh\nbasedir=`dirname \"$0\"`\nexec node \"$basedir/" ++ Fixture.shim_target ++ "\" \"$@\"\n", false, bin, entry));
    const listing = try std.fmt.allocPrint(a, "{s} node_modules (1)\n└── @example/fixture@9.0.0\n", .{prefix});
    try testing.expectEqualStrings(root, try reportedRoot(a, testing.io, .bun, listing));
    const ambiguous = try std.fmt.allocPrint(a, "{s}\n{s}\n", .{ root, bin });
    try testing.expectError(error.InvalidManagerOutput, pathLine(ambiguous));
}

test "pnpm checks pinned root and bin before removing the confirmed package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try Fixture.populate(tmp.dir);
    var env = try fixtureEnv(a, tmp.dir);
    defer env.deinit();
    const tools: Tools = .{ .pnpm = .{ .exe = try fixturePath(a, tmp.dir, "manager.exe") } };
    const plan = try prepareWith(a, testing.io, tools, &env, test_spec, env.get("FIXTURE_SHIM").?, fakeNpm);
    try testing.expectEqual(Manager.pnpm, plan.manager);
    // The injected manager leaves the files intact, which must not count as success.
    try testing.expectError(error.IncompleteRemoval, removeWith(a, testing.io, tools, &env, test_spec, plan, fakeNpm));
}
