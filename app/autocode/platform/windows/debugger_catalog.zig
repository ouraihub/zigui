//! Bounded launcher catalog. Both files are top-level JSONC arrays.
//! Debug entries require label, adapter, request and program. For browser
//! entries, program is the local browser executable and url is required.
//! Tasks require label and command, which is an executable, not a shell line.
const std = @import("std");
const files = @import("autocode_project").editor_file;
const json = @import("autocode_settings").catalog_json;
const Adapter = @import("autocode_shell").Debugger.Adapter;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const debug_path = ".autocode/debug.json";
pub const tasks_path = ".autocode/tasks.json";
pub const max_items = 128;
pub const max_args = 128;
pub const max_field_bytes = 4096;
const max_depth = 8;

pub const Scenario = struct {
    label: []const u8,
    adapter: Adapter,
    program: []const u8,
    source: ?[]const u8 = null,
    breakpoint: ?u31 = null,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    stop_on_entry: bool = false,
    browser: ?Browser = null,

    pub const Browser = struct {
        url: []const u8,
        runtime: ?[]const u8 = null,
        adapter_script: []const u8,
        server_task: ?[]const u8 = null,
    };
};

pub const Task = struct {
    label: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,

    pub fn clone(self: Task, a: Allocator) !Task {
        const args = try a.alloc([]const u8, self.args.len);
        for (args, self.args) |*out, arg| out.* = try a.dupe(u8, arg);
        return .{
            .label = try a.dupe(u8, self.label),
            .command = try a.dupe(u8, self.command),
            .args = args,
            .cwd = if (self.cwd) |dir| try a.dupe(u8, dir) else null,
        };
    }
};

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    scenarios: []const Scenario = &.{},
    tasks: []const Task = &.{},
    debug_version: ?files.Version = null,
    debug_error: ?anyerror = null,
    tasks_error: ?anyerror = null,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Each file is all-or-nothing and independent; missing files are empty.
/// Items borrow the catalog arena, never the workspace file buffer.
pub fn load(gpa: Allocator, io: std.Io, root: []const u8, policy: anytype) !Catalog {
    var result: Catalog = .{ .arena = .init(gpa) };
    errdefer result.deinit();
    const a = result.arena.allocator();
    result.scenarios = readItems(Scenario, a, gpa, io, root, debug_path, policy, &result.debug_version) catch |err| blk: {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        result.debug_error = err;
        break :blk &.{};
    };
    result.tasks = readItems(Task, a, gpa, io, root, tasks_path, policy, null) catch |err| blk: {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        result.tasks_error = err;
        break :blk &.{};
    };
    return result;
}

fn readItems(comptime T: type, a: Allocator, scratch: Allocator, io: std.Io, root: []const u8, path: []const u8, policy: anytype, version: ?*?files.Version) anyerror![]const T {
    if (!policy.permits(path)) return error.RestrictedPath;
    const snapshot = files.read(scratch, io, root, path) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer scratch.free(snapshot.bytes);
    const items = try parseItems(T, a, scratch, snapshot.bytes);
    if (version) |out| out.* = snapshot.version;
    return items;
}

fn parseItems(comptime T: type, a: Allocator, scratch: Allocator, source: []const u8) ![]const T {
    const bytes = try normalize(a, source);
    defer a.free(bytes);
    return decodeItems(T, a, scratch, bytes);
}

pub fn normalize(a: Allocator, source: []const u8) ![]u8 {
    if (source.len > files.max_bytes) return error.TooLarge;
    if (!files.validText(source)) return error.InvalidUtf8;
    const bytes = try json.normalize(a, source);
    errdefer a.free(bytes);
    try checkDepth(bytes);
    return bytes;
}

pub fn decodeScenarios(a: Allocator, scratch: Allocator, normalized: []const u8) ![]const Scenario {
    return decodeItems(Scenario, a, scratch, normalized);
}

fn decodeItems(comptime T: type, a: Allocator, scratch: Allocator, bytes: []const u8) ![]const T {
    // Release the intermediate JSON tree even when only one entry is invalid.
    var tree: std.heap.ArenaAllocator = .init(scratch);
    defer tree.deinit();
    const root = try json.parseNormalized(tree.allocator(), bytes);
    if (root != .array) return error.InvalidShape;
    if (root.array.items.len > max_items) return error.TooManyItems;
    const items = try a.alloc(T, root.array.items.len);
    for (root.array.items, items) |value, *item| item.* = try parseItem(T, a, value);
    return items;
}

fn checkDepth(bytes: []const u8) !void {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |ch| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                quoted = false;
            }
        } else {
            switch (ch) {
                '"' => quoted = true,
                '[', '{' => {
                    depth += 1;
                    if (depth > max_depth) return error.TooDeep;
                },
                ']', '}' => {
                    if (depth == 0) return error.InvalidJson;
                    depth -= 1;
                },
                else => {},
            }
        }
    }
}

fn parseItem(comptime T: type, a: Allocator, value: Value) !T {
    if (value != .object) return error.InvalidShape;
    const object = value.object;
    var fields = object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        if (eq(key, "label") or eq(key, "args") or eq(key, "cwd")) continue;
        if (T == Scenario) {
            if (eq(key, "request") or eq(key, "adapter") or eq(key, "program") or
                eq(key, "source") or eq(key, "breakpoint") or eq(key, "stop_on_entry")) continue;
            if (eq(key, "url") or eq(key, "runtime") or eq(key, "adapter_script") or eq(key, "server_task")) continue;
        } else if (eq(key, "command")) continue;
        return error.UnsupportedField;
    }
    var item: T = undefined;
    item.label = try a.dupe(u8, try text(object.get("label"), false));
    if (T == Scenario) {
        if (!eq(try text(object.get("request"), false), "launch")) return error.UnsupportedRequest;
        item.adapter = Adapter.byName(try text(object.get("adapter"), false)) orelse
            return error.UnsupportedAdapter;
        item.browser = null;
        const program = try text(object.get("program"), false);
        item.program = if (item.adapter == .browser) try a.dupe(u8, program) else try relative(a, program, false);
        if (item.adapter == .browser) {
            const paths = @import("debugger_paths.zig");
            const url = try text(object.get("url"), false);
            const script = try text(object.get("adapter_script"), false);
            const runtime = try optionalText(a, object.get("runtime"));
            const server = try optionalText(a, object.get("server_task"));
            try paths.validateBrowserProfile(program, url, runtime, script, server != null);
            if (object.contains("args") or object.contains("cwd") or object.contains("stop_on_entry")) return error.UnsupportedField;
            item.browser = .{ .url = try a.dupe(u8, url), .runtime = runtime, .adapter_script = try a.dupe(u8, script), .server_task = server };
        } else if (object.contains("url") or object.contains("runtime") or object.contains("adapter_script") or object.contains("server_task")) return error.UnsupportedField;
        item.source = try optionalPath(a, object.get("source"), false);
        item.breakpoint = null;
        item.stop_on_entry = false;
        if (object.get("stop_on_entry")) |stop| {
            if (stop != .bool) return error.InvalidShape;
            item.stop_on_entry = stop.bool;
        }
        if (object.get("breakpoint")) |line| {
            if (line != .null) {
                if (line != .integer or line.integer < 1 or line.integer > std.math.maxInt(u31)) return error.InvalidBreakpoint;
                item.breakpoint = @intCast(line.integer);
            }
        }
        if (item.browser != null and item.breakpoint != null and item.source == null) return error.InvalidBreakpoint;
    } else {
        const command = try text(object.get("command"), false);
        try rejectTemplate(command);
        item.command = try a.dupe(u8, command);
    }
    item.cwd = try optionalPath(a, object.get("cwd"), true);
    item.args = &.{};
    if (object.get("args")) |args| {
        if (args != .array) return error.InvalidShape;
        if (args.array.items.len > max_args) return error.TooManyArguments;
        const argv = try a.alloc([]const u8, args.array.items.len);
        for (args.array.items, argv) |arg, *out| {
            const str = try text(arg, true);
            try rejectTemplate(str);
            out.* = try a.dupe(u8, str);
        }
        item.args = argv;
    }
    return item;
}

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn text(input: ?Value, allow_empty: bool) ![]const u8 {
    const value = input orelse return error.MissingField;
    if (value != .string) return error.InvalidShape;
    const str = value.string;
    if (str.len > max_field_bytes) return error.FieldTooLong;
    if (!allow_empty and std.mem.trim(u8, str, " \t\r\n").len == 0) return error.EmptyField;
    for (str) |ch| if (ch < 32 or ch == 127) return error.InvalidText;
    return str;
}

fn optionalText(a: Allocator, input: ?Value) !?[]const u8 {
    const value = input orelse return null;
    if (value == .null) return null;
    return try a.dupe(u8, try text(value, false));
}

fn rejectTemplate(str: []const u8) !void {
    if (std.mem.indexOf(u8, str, "${") != null or std.mem.indexOf(u8, str, "$ZED_") != null)
        return error.UnsupportedTemplate;
}

fn optionalPath(a: Allocator, field: ?Value, allow_root: bool) !?[]const u8 {
    const value = field orelse return null;
    if (value == .null) return null;
    return try relative(a, try text(value, false), allow_root);
}

fn relative(a: Allocator, raw: []const u8, allow_root: bool) ![]const u8 {
    try rejectTemplate(raw);
    var path = raw;
    while (path.len >= 2 and path[0] == '.' and (path[1] == '/' or path[1] == '\\')) path = path[2..];
    if (allow_root and (path.len == 0 or eq(path, "."))) return ".";
    const normalized = try a.dupe(u8, path);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    if (!files.validRelative(normalized)) return error.InvalidPath;
    return normalized;
}

test "catalog decodes a flat launch and structured task from JSONC" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const launch = (try parseItems(Scenario, a, t.allocator, "\xef\xbb\xbf" ++
        \\[ // flat Rust DebugScenario plus local breakpoint fields
        \\  {"label":"Debug", "adapter":"LLDB", "request":"launch", "program":"./bin\\app.exe",
        \\   "source":"./src/main.zig", "breakpoint":15, "args":["///*", "",], "cwd":"./subdir",},
        \\]
    ))[0];
    try t.expectEqual(Adapter.llvm, launch.adapter);
    try t.expectEqualStrings("bin/app.exe", launch.program);
    try t.expectEqualStrings("src/main.zig", launch.source.?);
    try t.expectEqual(@as(?u31, 15), launch.breakpoint);
    try t.expectEqualStrings("subdir", launch.cwd.?);
    try t.expectEqualStrings("///*", launch.args[0]);
    try t.expectEqualStrings("", launch.args[1]);
    const task = (try parseItems(Task, a, t.allocator,
        \\[{"label":"Build", "command":"C:\\Program Files\\tool.exe", "args":["a b", "&"], /* root */ "cwd":"./"}]
    ))[0];
    try t.expectEqualStrings("C:\\Program Files\\tool.exe", task.command);
    try t.expectEqualStrings("a b", task.args[0]);
    try t.expectEqualStrings("&", task.args[1]);
    try t.expectEqualStrings(".", task.cwd.?);
}

test "catalog rejects ambiguous shapes and unsupported execution semantics" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "[{\"label\":\"Debug\",\"adapter\":\"CodeLLDB\",\"request\":\"launch\",\"program\":\"main.exe\"";
    try t.expectError(error.UnsupportedField, parseItems(Scenario, a, t.allocator, prefix ++ ",\"build\":\"Build\"}]"));
    try t.expectError(error.UnsupportedField, parseItems(Scenario, a, t.allocator, prefix ++ ",\"env\":{}}]"));
    try t.expectError(error.UnsupportedField, parseItems(Scenario, a, t.allocator, prefix ++ ",\"tcp_connection\":{}}]"));
    try t.expectError(error.InvalidBreakpoint, parseItems(Scenario, a, t.allocator, prefix ++ ",\"breakpoint\":0}]"));
    try t.expectError(error.InvalidBreakpoint, parseItems(Scenario, a, t.allocator, prefix ++ ",\"breakpoint\":2147483648}]"));
    try t.expectError(error.InvalidPath, parseItems(Scenario, a, t.allocator, prefix ++ ",\"source\":\"../secret.zig\"}]"));
    try t.expectError(error.UnsupportedRequest, parseItems(Scenario, a, t.allocator, "[{\"label\":\"Attach\",\"adapter\":\"lldb\",\"request\":\"attach\"}]"));
    try t.expectError(error.InvalidShape, parseItems(Task, a, t.allocator, "{\"tasks\":[]}"));
    try t.expectError(error.InvalidJson, parseItems(Task, a, t.allocator, "[{\"label\":\"x\",\"command\":\"one\",\"command\":\"two\"}]"));
    try t.expectError(error.UnsupportedField, parseItems(Task, a, t.allocator, "[{\"label\":\"x\",\"command\":\"one\",\"shell\":\"cmd\"}]"));
    try t.expectError(error.UnsupportedTemplate, parseItems(Task, a, t.allocator, "[{\"label\":\"x\",\"command\":\"one\",\"args\":[\"${ZED_FILE}\"]}]"));
    try t.expectError(error.InvalidText, parseItems(Task, a, t.allocator, "[{\"label\":\"x\",\"command\":\"one\\u0000two\"}]"));
}

test "catalog bounds bytes, nesting, array length and field length" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const large = try a.alloc(u8, files.max_bytes + 1);
    @memset(large, ' ');
    try t.expectError(error.TooLarge, parseItems(Task, a, t.allocator, large));
    try t.expectError(error.TooDeep, parseItems(Task, a, t.allocator, "[[[[[[[[[0]]]]]]]]]"));
    const items = try std.mem.concat(a, u8, &.{ "[", try repeat(a, "null,", max_items), "null]" });
    try t.expectError(error.TooManyItems, parseItems(Task, a, t.allocator, items));
    const args = try std.mem.concat(a, u8, &.{ "[{\"label\":\"x\",\"command\":\"tool\",\"args\":[", try repeat(a, "\"x\",", max_args), "\"x\"]}]" });
    try t.expectError(error.TooManyArguments, parseItems(Task, a, t.allocator, args));
    const long = try std.mem.concat(a, u8, &.{ "[{\"label\":\"", try repeat(a, "x", max_field_bytes + 1), "\",\"command\":\"tool\"}]" });
    try t.expectError(error.FieldTooLong, parseItems(Task, a, t.allocator, long));
}

fn repeat(a: Allocator, chunk: []const u8, count: usize) ![]const u8 {
    const out = try a.alloc(u8, chunk.len * count);
    for (0..count) |i| @memcpy(out[i * chunk.len ..][0..chunk.len], chunk);
    return out;
}

test "workspace catalog isolates missing, invalid and restricted files" {
    const t = std.testing;
    const Policy = struct {
        deny_debug: bool = false,

        pub fn permits(self: @This(), path: []const u8) bool {
            return !(self.deny_debug and eq(path, debug_path));
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = storage[0..try tmp.dir.realPath(t.io, &storage)];
    {
        var missing = try load(t.allocator, t.io, root, Policy{});
        defer missing.deinit();
        try t.expect(missing.debug_error == null and missing.scenarios.len == 0);
        try t.expect(missing.tasks_error == null and missing.tasks.len == 0);
    }
    try tmp.dir.createDir(t.io, ".autocode", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = debug_path, .data = "{" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = tasks_path, .data = "[{\"label\":\"Build\",\"command\":\"zig\"}]" });
    var catalog = try load(t.allocator, t.io, root, Policy{});
    defer catalog.deinit();
    try t.expect((catalog.debug_error orelse return error.MissingDiagnostic) == error.InvalidJson and catalog.scenarios.len == 0);
    try t.expectEqualStrings("zig", catalog.tasks[0].command);

    var restricted = try load(t.allocator, t.io, root, Policy{ .deny_debug = true });
    defer restricted.deinit();
    try t.expect((restricted.debug_error orelse return error.MissingDiagnostic) == error.RestrictedPath and restricted.scenarios.len == 0);
    try t.expectEqualStrings("Build", restricted.tasks[0].label);
}
