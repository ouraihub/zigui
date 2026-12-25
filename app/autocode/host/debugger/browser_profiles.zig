//! Manage browser launch entries without executing them or rewriting unrelated JSONC.
const std = @import("std");
const workspace_editor = @import("../editor/workspace_editor.zig");
const workspace_scan = @import("../workspace/workspace_scan_host.zig");
const Task = @import("autocode_debugger_trace").session.Task;
const App = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");
const files = @import("autocode_project").editor_file;
const picker = @import("picker.zig");
const catalog = @import("catalog.zig");
const paths = @import("paths.zig");
const local_paths = @import("../../platform/windows/build/files.zig");
const uri = @import("../../lsp/protocol/uri.zig");
const Allocator = std.mem.Allocator;
const path = catalog.debug_path;
const View = @import("autocode_shell").Debugger;
const Launcher = @FieldType(View, "launcher");
const Profile = @typeInfo(@FieldType(Launcher, "profile")).optional.child;
const Form = @typeInfo(@FieldType(Profile, "form")).optional.child;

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

pub fn handle(app: *App, launcher: *picker.State, request: @typeInfo(@FieldType(View, "request")).optional.child) bool {
    const view = &app.shell.debugger;
    const editing = view.launcher.profile != null;
    const result: anyerror!?View.Status = switch (request) {
        .edit_browser_profile => begin(app, launcher, true),
        .request_profile_delete => begin(app, launcher, false),
        .delete_browser_profile => change(app, launcher, true),
        .save_browser_profile => if (editing) change(app, launcher, false) else blk: {
            save(app, launcher) catch |err| break :blk err;
            break :blk .profile_saved;
        },
        .cancel_browser_profile => blk: {
            launcher.clear(app);
            break :blk null;
        },
        else => return false,
    };
    view.launcher.notice = result catch |err| blk: {
        if (err == error.ProfileChanged and !editing) launcher.clear(app);
        break :blk @import("../../features/debugger/status.zig").failureForSession(err);
    };
    return true;
}

fn writeRoot(app: *App) ![]const u8 {
    if (!app.shell.debugger.setup or !trust.validateExecutionRoot(app)) return error.Restricted;
    const root = trust.executionRoot(app) orelse return error.Restricted;
    const policy: picker.Policy = .{ .app = app };
    if (!policy.permits(path)) return error.Restricted;
    if (hasDraft(app, path)) return error.ProfileDraft;
    return root;
}

fn begin(app: *App, launcher: *picker.State, editing: bool) !?View.Status {
    const root = try writeRoot(app);
    const state = &app.shell.debugger.launcher;
    if (state.profile != null) return error.InvalidInput;
    if (state.mode != .debug or launcher.mode != .debug) return error.InvalidInput;
    const row = state.choice orelse return error.InvalidInput;
    if (row >= state.rows.len or !state.rows[row].browser_profile) return error.InvalidInput;
    const index = state.rows[row].index orelse return error.InvalidInput;
    const entries = if (launcher.entries) |*entries| entries else return error.InvalidInput;
    const snapshot = try currentSnapshot(app, app.allocator, root, entries.debug_version orelse return error.InvalidInput);
    defer app.allocator.free(snapshot.bytes);
    const item = entries.scenarios[index];
    var selection: Profile = .{ .row = index, .title = item.label };
    if (editing) {
        var form = Form.init(app.allocator);
        errdefer form.deinit();
        const browser = item.browser.?;
        const policy: picker.Policy = .{ .app = app };
        if (!policy.permits(item.source orelse "")) return error.Restricted;
        var line: [10]u8 = undefined;
        const values = .{ item.label, item.program, browser.url, browser.runtime orelse "", browser.adapter_script, item.source orelse "", if (item.breakpoint) |n| std.fmt.bufPrint(&line, "{d}", .{n}) catch unreachable else "" };
        inline for (std.enums.values(Form.Field), values) |key, value| try form.fields.getPtr(key).setText(value);
        const tasks = if (policy.permits(catalog.tasks_path)) entries.tasks else &.{};
        const labels = try launcher.rows.?.allocator().alloc([]const u8, tasks.len);
        for (labels, tasks) |*label, task| label.* = task.label;
        state.server_tasks = labels;
        if (browser.server_task) |label| {
            if (launcher.namedServer(label)) |_| {
                form.server = for (labels, 0..) |name, i| {
                    if (std.mem.eql(u8, name, label)) break i;
                } else null;
            } else |_| {}
            if (form.server == null) form.missing_task = label;
        }
        selection.form = form;
    }
    state.profile = selection;
    return null;
}

fn currentSnapshot(app: *const App, a: Allocator, root: []const u8, version: files.Version) !files.Snapshot {
    const snapshot = files.read(a, app.io, root, path) catch |err| switch (err) {
        error.FileNotFound, error.Conflict => return error.ProfileChanged,
        else => return error.ProfileSaveFailed,
    };
    errdefer a.free(snapshot.bytes);
    if (!std.meta.eql(snapshot.version, version)) return error.ProfileChanged;
    return snapshot;
}

fn change(app: *App, launcher: *picker.State, delete: bool) !?View.Status {
    const root = try writeRoot(app);
    const state = &app.shell.debugger.launcher;
    const selection = if (state.profile) |*profile| profile else return error.InvalidInput;
    if (delete != (selection.form == null)) return error.InvalidInput;
    const entries = if (launcher.entries) |*entries| entries else return error.InvalidInput;
    var arena: std.heap.ArenaAllocator = .init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = try currentSnapshot(app, a, root, entries.debug_version orelse return error.InvalidInput);
    const entry = if (selection.form) |*form| try editedEntry(app, launcher, root, form) else null;
    const bytes = splice(a, snapshot.bytes, selection.row, entry) catch |err| return switch (err) {
        error.ProfileNameTaken => err,
        else => error.ProfileSaveFailed,
    };
    _ = files.save(a, app.io, root, path, snapshot.version.hash, snapshot.version, bytes) catch |err| switch (err) {
        error.Conflict, error.FileNotFound => return error.ProfileChanged,
        else => return error.ProfileSaveFailed,
    };
    refreshPreview(app);
    launcher.clear(app);
    state.reset(.debug);
    return if (delete) .profile_deleted else .profile_saved;
}

fn editedEntry(app: *App, launcher: *const picker.State, root: []const u8, form: *const Form) !Entry {
    const policy: picker.Policy = .{ .app = app };
    const source = optional(form.text(.source));
    const line = try paths.parseBreakpoint(form.text(.line));
    if (source) |name| {
        if (!files.validRelative(name) or !policy.permits(name)) return error.Restricted;
    } else if (line != 0) return error.InvalidInput;
    if (form.missing_task != null) return error.ProfileServerMissing;
    const task = if (form.server) |i| blk: {
        if (!policy.permits(catalog.tasks_path) or hasDraft(app, catalog.tasks_path)) return error.ProfileServerMissing;
        const labels = app.shell.debugger.launcher.server_tasks;
        if (i >= labels.len) return error.ProfileServerMissing;
        const selected = try launcher.namedServer(labels[i]);
        if (!policy.permits(selected.cwd orelse "")) return error.Restricted;
        break :blk selected.label;
    } else null;
    const entry: Entry = .{ .label = form.text(.label), .program = form.text(.target), .url = form.text(.url), .runtime = optional(form.text(.runtime)), .adapter_script = form.text(.node_adapter), .source = source, .breakpoint = if (line == 0) null else line, .server_task = task };
    if (entry.label.len == 0) return error.InvalidInput;
    try validateTools(root, entry);
    return entry;
}

fn optional(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else text;
}

fn save(app: *App, launcher: *const picker.State) !void {
    const view = &app.shell.debugger;
    if (!view.eligible or view.adapter != .browser or view.launcher.mode != .launch) return error.Restricted;
    const root = try writeRoot(app);
    const policy: picker.Policy = .{ .app = app };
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
    try validateTools(root, entry);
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

fn validateTools(root: []const u8, entry: Entry) !void {
    try paths.validateBrowserProfile(entry.program, entry.url, entry.runtime, entry.adapter_script, entry.server_task != null);
    const folder = uri.localPath(root) orelse return error.Restricted;
    for ([_][]const u8{ entry.program, entry.runtime orelse "", entry.adapter_script }) |tool| {
        if (tool.len != 0 and local_paths.within(folder, tool)) return error.InvalidToolSelection;
    }
}

pub fn serverFor(app: *const App, launcher: *const picker.State, profile: catalog.Scenario.Browser) !?Task {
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
        if (app.worker) |worker| workspace_scan.configure(app, worker);
    }
    refreshPreview(app);
}

fn refreshPreview(app: *App) void {
    if (app.selected) |selected| {
        if (std.ascii.eqlIgnoreCase(selected, path)) workspace_editor.refreshPreview(app, selected);
    }
}

/// Find the selected object's span on offset-preserving JSONC, then splice the original.
fn splice(a: Allocator, raw: []const u8, row: usize, entry: ?Entry) ![]const u8 {
    const normalized = try catalog.normalize(a, raw);
    const scenarios = try catalog.decodeScenarios(a, a, normalized);
    if (row >= scenarios.len or scenarios[row].browser == null) return error.InvalidInput;
    var scanner = std.json.Scanner.initCompleteInput(a, normalized);
    defer scanner.deinit();
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    _ = try scanner.next();
    var start: usize = 0;
    var end: usize = @intCast(diagnostics.getByteOffset());
    var prev_end: usize = end;
    for (0..row + 1) |_| {
        prev_end = end;
        _ = try scanner.peekNextTokenType();
        start = @intCast(diagnostics.getByteOffset());
        try scanner.skipValue();
        end = @intCast(diagnostics.getByteOffset());
    }
    const bytes = if (entry) |value| blk: {
        if (!std.mem.eql(u8, scenarios[row].label, value.label) and labelTaken(scenarios, value.label)) return error.ProfileNameTaken;
        const object = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
        break :blk try std.mem.concat(a, u8, &.{ raw[0..start], object, raw[end..] });
    } else blk: {
        const next = try scanner.peekNextTokenType();
        const next_start: usize = @intCast(diagnostics.getByteOffset());
        // The normalizer masked a trailing comma before the closing bracket.
        const gap = if (next == .array_end)
            try @import("autocode_settings").catalog_json.normalize(a, raw[end..next_start])
        else
            normalized[end..next_start];
        if (std.mem.indexOfScalar(u8, gap, ',')) |offset| {
            const comma = end + offset;
            break :blk try std.mem.concat(a, u8, &.{ raw[0..start], raw[end..comma], raw[comma + 1 ..] });
        }
        if (std.mem.indexOfScalar(u8, normalized[prev_end..start], ',')) |offset| {
            const comma = prev_end + offset;
            break :blk try std.mem.concat(a, u8, &.{ raw[0..comma], raw[comma + 1 .. start], raw[end..] });
        }
        break :blk try std.mem.concat(a, u8, &.{ raw[0..start], raw[end..] });
    };
    _ = try catalog.decodeScenarios(a, a, try catalog.normalize(a, bytes));
    return bytes;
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

test "catalog replaces or removes a specific browser row and keeps surrounding JSONC" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const browser = "{\"label\":\"Duplicate\",\"adapter\":\"browser\",\"request\":\"launch\",\"program\":\"C:\\\\chrome.exe\",\"url\":\"http://localhost/\",\"adapter_script\":\"C:\\\\dapDebugServer.js\"}";
    const native = "{\"label\":\"Native\",\"adapter\":\"LLDB\",\"request\":\"launch\",\"program\":\"bin/app.exe\"}";
    const original = "\xef\xbb\xbf[" ++ browser ++ ", /* keep */ " ++ native ++ ",\r\n " ++ browser ++ " // keep trailing, too\r\n]\r\n";
    var entry: Entry = .{ .label = "Renamed", .program = "C:\\chrome.exe", .url = "http://localhost:5173/", .runtime = null, .adapter_script = "C:\\dapDebugServer.js", .source = null, .breakpoint = null, .server_task = null };
    const changed = try splice(a, original, 2, entry);
    try t.expect(std.mem.startsWith(u8, changed, "\xef\xbb\xbf[" ++ browser ++ ", /* keep */ " ++ native ++ ",\r\n "));
    try t.expect(std.mem.endsWith(u8, changed, " // keep trailing, too\r\n]\r\n"));
    const parsed = try catalog.decodeScenarios(a, a, try catalog.normalize(a, changed));
    try t.expectEqualStrings("Renamed", parsed[2].label);
    try t.expectEqualStrings(entry.url, parsed[2].browser.?.url);
    entry.label = "Native";
    try t.expectError(error.ProfileNameTaken, splice(a, original, 2, entry));
    try t.expectEqualStrings("\xef\xbb\xbf[ /* keep */ " ++ native ++ ",\r\n " ++ browser ++ " // keep trailing, too\r\n]\r\n", try splice(a, original, 0, null));
    try t.expectEqualStrings("\xef\xbb\xbf[" ++ browser ++ ", /* keep */ " ++ native ++ "\r\n  // keep trailing, too\r\n]\r\n", try splice(a, original, 2, null));
    try t.expectEqualStrings("[ /* keep */ ]", try splice(a, "[" ++ browser ++ ", /* keep */ ]", 0, null));
    try t.expectError(error.InvalidInput, splice(a, original, 1, null));
}
