//! Capture browser launch inputs without running them or replacing existing scenarios.
const std = @import("std");
const App = @import("../../workbench.zig").Workbench;
const trust = @import("../../workspace_trust.zig");
const files = @import("autocode_project").editor_file;
const picker = @import("debugger_picker.zig");
const catalog = @import("debugger_catalog.zig");
const paths = @import("debugger_paths.zig");
const local_paths = @import("embedded_build_files.zig");
const uri = @import("../../lsp/uri.zig");
const Allocator = std.mem.Allocator;
const path = catalog.debug_path;

const Entry = struct {
    label: []const u8,
    adapter: []const u8 = "browser",
    request: []const u8 = "launch",
    program: []const u8,
    url: []const u8,
    runtime: ?[]const u8,
    adapter_script: []const u8,
    source: ?[]const u8,
    breakpoint: ?u31,
    server_task: ?[]const u8,
};

pub fn save(app: *App, launcher: *const picker.State) !void {
    const view = &app.shell.debugger;
    if (!view.setup or !view.eligible or view.adapter != .browser or view.launcher.mode != .launch or
        !trust.validateExecutionRoot(app)) return error.Restricted;
    const root = trust.executionRoot(app) orelse return error.Restricted;
    const policy: picker.Policy = .{ .app = app };
    if (!policy.permits(path)) return error.Restricted;
    if (hasDraft(app, path)) return error.ProfileDraft;
    var arena: std.heap.ArenaAllocator = .init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target = if (view.target) |*field| std.mem.trim(u8, field.text(), " \t") else "";
    const runtime = view.runtimeExecutable(.browser);
    const script = view.nodeAdapterScript();
    const url = try paths.browserUrl(a, view, null);
    const server = try launcher.selectedServer(app);
    if (server) |task| _ = try launcher.namedServer(task.label);
    const line = try paths.breakpointLine(view);
    const source = if (line != 0) paths.sourcePath(app) orelse return error.InvalidInput else null;
    try paths.validateBrowserProfile(target, url, if (runtime.len == 0) null else runtime, script, server != null);
    const folder = uri.localPath(root) orelse return error.Restricted;
    for ([_][]const u8{ target, runtime, script }) |tool| {
        if (tool.len != 0 and local_paths.within(folder, tool)) return error.InvalidToolSelection;
    }
    const browser = if (std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(target), "msedge.exe")) "Edge" else "Chrome";
    const entry: Entry = .{
        .label = if (source) |name| try a.print("{s}: {s}", .{ browser, name }) else browser,
        .program = target,
        .url = url,
        .runtime = if (runtime.len == 0) null else runtime,
        .adapter_script = script,
        .source = source,
        .breakpoint = if (line == 0) null else line,
        .server_task = if (server) |task| task.label else null,
    };
    persist(app, a, root, policy, entry) catch |err| {
        const reason: enum { conflict, invalid_config, io } = switch (err) {
            error.Conflict, error.PathAlreadyExists => .conflict,
            error.InvalidJson, error.InvalidShape, error.UnsupportedField, error.TooLarge, error.TooManyItems => .invalid_config,
            else => .io,
        };
        app.log.warn("app.debugger.browser_profile_save_failed", .{ .reason = reason });
        return error.ProfileSaveFailed;
    };
}

pub fn serverFor(app: *const App, launcher: *const picker.State, profile: catalog.Scenario.Browser) !?catalog.Task {
    const policy: picker.Policy = .{ .app = app };
    if (!policy.permits(path)) return error.Restricted;
    if (hasDraft(app, path)) return error.ProfileDraft;
    const label = profile.server_task orelse return null;
    if (!policy.permits(catalog.tasks_path)) return error.Restricted;
    if (hasDraft(app, catalog.tasks_path)) return error.ProfileServerMissing;
    const task = try launcher.namedServer(label);
    if (!policy.permits(task.cwd orelse "")) return error.Restricted;
    return task;
}

fn hasDraft(app: *const App, relative: []const u8) bool {
    const index = app.editor.find(relative) orelse return false;
    const buffer = &app.editor.buffers.items[index];
    return buffer.dirty or buffer.revision != buffer.value.revision;
}

fn persist(app: *App, a: Allocator, root: []const u8, policy: picker.Policy, entry: Entry) !void {
    const existing = files.read(a, app.io, root, path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const bytes = (try append(a, if (existing) |snapshot| snapshot.bytes else "[\n]\n", entry)) orelse return;
    if (existing) |snapshot| {
        _ = try files.save(a, app.io, root, path, snapshot.version.hash, snapshot.version, bytes);
    } else {
        try picker.ensureConfigDirectory(app, root, policy);
        try files.saveCopy(app.io, root, path, bytes);
        if (app.worker) |worker| @import("../../workspace_scan_host.zig").configure(app, worker);
    }
    if (app.selected) |selected| {
        if (std.ascii.eqlIgnoreCase(selected, path)) @import("../../workspace_editor.zig").refreshPreview(app, selected);
    }
}

/// Preserve comments, whitespace and other entries; insert only the new entry and a separator.
fn append(a: Allocator, raw: []const u8, entry: Entry) !?[]const u8 {
    const normalized = try catalog.normalize(a, raw);
    const scenarios = try catalog.decodeScenarios(a, a, normalized);
    for (scenarios) |item| {
        const browser = item.browser orelse continue;
        if (std.ascii.eqlIgnoreCase(item.program, entry.program) and
            eq(browser.url, entry.url) and eq(browser.adapter_script, entry.adapter_script) and
            eq(browser.runtime, entry.runtime) and eq(browser.server_task, entry.server_task) and
            eq(item.source, entry.source) and item.breakpoint == entry.breakpoint) return null;
    }
    if (scenarios.len >= catalog.max_items) return error.TooManyItems;
    var copy = entry;
    var suffix: usize = 2;
    while (labelTaken(scenarios, copy.label)) : (suffix += 1) copy.label = try a.print("{s} ({d})", .{ entry.label, suffix });
    const object = try std.json.Stringify.valueAlloc(a, copy, .{ .emit_null_optional_fields = false });
    const whitespace = " \t\r\n";
    const close = std.mem.trimEnd(u8, normalized, whitespace).len - 1;
    const last = std.mem.trimEnd(u8, normalized[0..close], whitespace).len;
    const eol = if (std.mem.indexOf(u8, raw, "\r\n") != null) "\r\n" else "\n";
    // Normalize the prefix without its closing bracket to retain a trailing comma.
    const prefix = try @import("autocode_settings").catalog_json.normalize(a, raw[0..close]);
    const separator = if (scenarios.len > 0 and !std.mem.endsWith(u8, std.mem.trimEnd(u8, prefix, whitespace), ",")) "," else "";
    const bytes = try std.mem.concat(a, u8, &.{ raw[0..last], separator, raw[last..close], eol, "  ", object, eol, raw[close..] });
    _ = try catalog.decodeScenarios(a, a, try catalog.normalize(a, bytes));
    return bytes;
}

fn eq(left: ?[]const u8, right: ?[]const u8) bool {
    return if (left) |l| std.mem.eql(u8, l, right orelse return false) else right == null;
}

fn labelTaken(scenarios: []const catalog.Scenario, label: []const u8) bool {
    for (scenarios) |item| if (std.mem.eql(u8, item.label, label)) return true;
    return false;
}

test "catalog appends browser profile without rewriting JSONC or duplicating an identical launch" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "\xef\xbb\xbf[\r\n  {\"label\":\"Chrome\",\"adapter\":\"LLDB\",\"request\":\"launch\",\"program\":\"bin/app.exe\"}, // keep this comment\r\n]\r\n";
    const entry: Entry = .{ .label = "Chrome", .program = "C:\\Tools\\chrome.exe", .url = "http://127.0.0.1:5173/", .runtime = null, .adapter_script = "C:\\Tools\\dapDebugServer.js", .source = "src/main.ts", .breakpoint = 7, .server_task = "Dev" };
    const bytes = (try append(a, old, entry)).?;
    try t.expect(std.mem.startsWith(u8, bytes, old[0..std.mem.lastIndexOfScalar(u8, old, ']').?]));
    try t.expect(std.mem.endsWith(u8, bytes, "\r\n]\r\n"));
    const decoded = try catalog.decodeScenarios(a, a, try catalog.normalize(a, bytes));
    try t.expectEqualStrings("bin/app.exe", decoded[0].program);
    try t.expectEqualStrings("Chrome (2)", decoded[1].label);
    try t.expectEqualStrings("Dev", decoded[1].browser.?.server_task.?);
    try t.expectEqual(@as(?u31, 7), decoded[1].breakpoint);
    try t.expectEqual(null, try append(a, bytes, entry));
    try t.expectError(error.InvalidJson, append(a, "[broken]", entry));
    const empty = (try append(a, "[ // empty, with comment\n]", entry)).?;
    try t.expect(std.mem.startsWith(u8, empty, "[ // empty, with comment\n"));
    const no_trailing = "[{\"label\":\"Native\",\"adapter\":\"LLDB\",\"request\":\"launch\",\"program\":\"bin/app.exe\"} // comment, not separator\n]";
    try t.expect((try append(a, no_trailing, entry)) != null);
}
