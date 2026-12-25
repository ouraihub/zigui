//! Validates native file chooser results before updating the launch form.
const std = @import("std");
const workspace_editor = @import("../editor/workspace_editor.zig");
const App = @import("../../workbench.zig").Workbench;
const View = @import("autocode_shell").Debugger;
const trust = @import("../workspace/workspace_trust.zig");
const uri = @import("../../lsp/uri.zig");
const paths = @import("../../platform/windows/embedded_build_files.zig");
const files = @import("autocode_project").editor_file;

pub fn pick(app: *App, field: enum { target, runtime, cwd, node_adapter }) !void {
    const view = &app.shell.debugger;
    const editing = if (view.launcher.profile) |profile| profile.form != null else false;
    const tool = field == .runtime or field == .node_adapter;
    const adapter = if (editing) blk: {
        if (!view.setup or !view.launcher.allowed or field == .cwd) return;
        break :blk View.Adapter.browser;
    } else if (tool) view.runtimePickerAdapter() orelse return else blk: {
        if (!view.setup or !view.eligible or view.launcher.mode != .launch) return;
        break :blk view.adapter;
    };
    if (field == .node_adapter and adapter != .node and adapter != .browser) return;
    const root = try app.allocator.dupe(u8, trust.executionRoot(app) orelse return);
    defer app.allocator.free(root);
    const inode = app.workspace_trust.inode;
    const zh = app.shell.locale == .zh_cn;
    const title = switch (field) {
        .target => if (adapter == .browser)
            (if (zh) "选择 Chrome 或 Edge" else "Select Chrome or Edge")
        else
            (if (zh) "选择调试目标" else "Select debug target"),
        .cwd => if (zh) "选择工作目录" else "Select working directory",
        .node_adapter => if (zh) "选择 js-debug 入口脚本" else "Select js-debug entry script",
        .runtime => switch (adapter) {
            .python => if (zh) "选择 Python 解释器" else "Select Python interpreter",
            .dotnet => if (zh) "选择 NetCoreDbg" else "Select NetCoreDbg",
            .delve => if (zh) "选择 Delve" else "Select Delve",
            .node, .browser => if (zh) "选择 Node.js" else "Select Node.js",
            else => return,
        },
    };
    const folder = uri.localPath(root) orelse return error.InvalidTargetSelection;
    const pattern: [:0]const u16 = if (field == .node_adapter)
        std.unicode.utf8ToUtf16LeStringLiteral("dapDebugServer.js")
    else switch (if (field == .target) adapter else .llvm) {
        .python => std.unicode.utf8ToUtf16LeStringLiteral("*.py"),
        .dotnet => std.unicode.utf8ToUtf16LeStringLiteral("*.dll"),
        .node => std.unicode.utf8ToUtf16LeStringLiteral("*.js;*.mjs;*.cjs"),
        else => std.unicode.utf8ToUtf16LeStringLiteral("*.exe"),
    };
    const picked = try app.window.pickPath(app.allocator, title, if (field == .cwd)
        .{ .folder_at = folder }
    else
        .{ .filtered = .{ .pattern = pattern, .folder = if (field == .target and adapter != .browser) folder else null } }) orelse return;
    defer app.allocator.free(picked);
    if (app.window.closed or !view.open or !view.setup or app.workspace_trust.inode != inode) return;
    if (editing) {
        const profile = if (view.launcher.profile) |*profile| profile else return;
        const form = if (profile.form) |*form| form else return;
        const current = trust.executionRoot(app) orelse return;
        if (!std.mem.eql(u8, current, root)) return;
        const valid = switch (field) {
            .target => validTarget(.browser, picked),
            .runtime => paths.absolute(picked) and std.ascii.endsWithIgnoreCase(picked, ".exe"),
            .node_adapter => paths.absolute(picked) and std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(picked), "dapDebugServer.js"),
            .cwd => unreachable,
        };
        if (!valid or paths.within(folder, picked)) return error.InvalidToolSelection;
        try form.fields.getPtr(switch (field) {
            .target => .target,
            .runtime => .runtime,
            .node_adapter => .node_adapter,
            .cwd => unreachable,
        }).setText(picked);
        return;
    } else if (tool) {
        if (view.runtimePickerAdapter() != adapter) return;
    } else if (!view.eligible or view.adapter != adapter or view.launcher.mode != .launch) return;
    const current = trust.executionRoot(app) orelse return;
    if (!std.mem.eql(u8, current, root)) return;
    const policy: @import("picker.zig").Policy = .{ .app = app };
    switch (field) {
        .target => {
            if (adapter == .browser) {
                if (!validTarget(adapter, picked) or paths.within(folder, picked)) return error.InvalidToolSelection;
                if (view.target) |*buffer| try buffer.setText(picked);
                return;
            }
            const rel = workspaceRelative(current, picked) orelse return error.InvalidTargetSelection;
            if (!validTarget(adapter, rel) or !policy.permits(rel)) return error.InvalidTargetSelection;
            if (view.target) |*buffer| try buffer.setText(rel);
        },
        .cwd => {
            const directory = std.mem.trimEnd(u8, picked, "/\\");
            const at_root = std.os.windows.eqlIgnoreCaseWtf8(directory, std.mem.trimEnd(u8, folder, "/\\"));
            const rel = if (at_root) "." else workspaceRelative(current, picked) orelse return error.InvalidDirectorySelection;
            if (!at_root and (!files.validRelative(rel) or !policy.permits(rel))) return error.InvalidDirectorySelection;
            if (view.cwd) |*buffer| try buffer.setText(rel);
        },
        .node_adapter => {
            if (!paths.absolute(picked) or paths.within(folder, picked) or
                !std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(picked), "dapDebugServer.js"))
                return error.InvalidToolSelection;
            if (view.node_adapter_script) |*buffer| try buffer.setText(picked);
        },
        .runtime => {
            if (!paths.absolute(picked) or !std.ascii.endsWithIgnoreCase(picked, ".exe") or
                paths.within(folder, picked)) return error.InvalidToolSelection;
            const slot = view.runtimeField(adapter) orelse return;
            if (slot.*) |*buffer| try buffer.setText(picked);
        },
    }
}

/// Validate the page URL for either browser request. Attach also checks the selected image name.
pub fn browserUrl(a: std.mem.Allocator, view: *const View, image: ?[]const u8) ![]const u8 {
    if (image) |path| if (!chromiumImage(path)) return error.AttachUnsupported;
    const field = if (view.browser_url) |*value| value else return error.InvalidInput;
    const url = std.mem.trim(u8, field.text(), " \t");
    try validateBrowserUrl(url);
    return a.dupe(u8, url);
}

pub fn validateBrowserProfile(program: []const u8, url: []const u8, runtime: ?[]const u8, script: []const u8, managed: bool) !void {
    if (!validTarget(.browser, program) or !paths.absolute(script) or
        !std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(script), "dapDebugServer.js")) return error.InvalidToolSelection;
    if (runtime) |exe| if (!paths.absolute(exe) or !std.ascii.endsWithIgnoreCase(exe, ".exe")) return error.InvalidToolSelection;
    if (managed) _ = try serverPort(url) else try validateBrowserUrl(url);
}

pub fn breakpointLine(view: *const View) !u31 {
    const field = if (view.line) |*value| value else return 0;
    const text = field.text();
    return parseBreakpoint(text);
}

pub fn parseBreakpoint(text: []const u8) !u31 {
    if (text.len == 0) return 0;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidInput;
    return std.fmt.parseInt(u31, text, 10) catch error.InvalidInput;
}

pub fn sourcePath(app: *const App) ?[]const u8 {
    const path = app.selected orelse return null;
    if (app.shell.workspace.preview != .lines or app.shell.workspace.linked_preview or app.shell.workspace.edit_dirty or
        !files.validRelative(path) or app.config.matchLanguage(path) == null) return null;
    const policy: @import("picker.zig").Policy = .{ .app = app };
    return if (policy.permits(path) and !workspace_editor.hasUnsavedSelection(app)) path else null;
}
fn chromiumImage(image: []const u8) bool {
    const name = std.Io.Dir.path.basename(image);
    return std.ascii.eqlIgnoreCase(name, "chrome.exe") or std.ascii.eqlIgnoreCase(name, "msedge.exe");
}

fn validateBrowserUrl(url: []const u8) !void {
    for (url) |ch| if (ch <= 32 or ch == 127 or ch == '*' or ch == '\\')
        return error.InvalidInput;
    const parsed = std.Uri.parse(url) catch return error.InvalidInput;
    if ((!std.mem.eql(u8, parsed.scheme, "http") and !std.mem.eql(u8, parsed.scheme, "https")) or
        parsed.user != null or parsed.password != null) return error.InvalidInput;
    const host = switch (parsed.host orelse return error.InvalidInput) {
        .raw, .percent_encoded => |value| value,
    };
    if (!std.ascii.eqlIgnoreCase(host, "localhost") and !std.mem.eql(u8, host, "127.0.0.1"))
        return error.InvalidInput;
}

/// Managed servers are observed on IPv4 loopback; avoid localhost's IPv6 fallback.
pub fn serverPort(url: []const u8) !u16 {
    validateBrowserUrl(url) catch return error.ServerUrlInvalid;
    const parsed = std.Uri.parse(url) catch return error.InvalidInput;
    const host = switch (parsed.host orelse return error.InvalidInput) {
        .raw, .percent_encoded => |value| value,
    };
    if (!std.mem.eql(u8, host, "127.0.0.1")) return error.ServerUrlInvalid;
    const port = parsed.port orelse return error.ServerUrlInvalid;
    return if (port != 0) port else error.ServerUrlInvalid;
}

test "attach browser requires an explicit IPv4 loopback port for a managed server" {
    const t = std.testing;
    try t.expectEqual(@as(u16, 5173), try serverPort("http://127.0.0.1:5173/app"));
    for ([_][]const u8{ "http://localhost:5173/", "http://127.0.0.1/", "http://127.0.0.1:0/" }) |url|
        try t.expectError(error.ServerUrlInvalid, serverPort(url));
}

test "attach browser rejects ambiguous or nonlocal page URLs" {
    try validateBrowserUrl("http://127.0.0.1:3000/index.html");
    try validateBrowserUrl("https://localhost:8443/");
    for ([_][]const u8{
        "https://example.org/", "http://localhost@127.0.0.1/",    "http://localhost/*",
        "http://local%68ost/",  "http://127.0.0.1\\example.org/", "file:///C:/index.html",
    }) |url| try std.testing.expectError(error.InvalidInput, validateBrowserUrl(url));
}

pub fn workspaceRelative(root: []const u8, picked: []u8) ?[]const u8 {
    const base = uri.localPath(root) orelse return null;
    const path = uri.localPath(picked) orelse return null;
    if (!paths.within(base, path)) return null;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var root_parts = std.mem.tokenizeAny(u8, base, "/\\");
    while (root_parts.next() != null) _ = parts.next();
    const start = parts.next() orelse return null;
    const rel = picked[@intFromPtr(start.ptr) - @intFromPtr(picked.ptr) ..];
    std.mem.replaceScalar(u8, rel, '\\', '/');
    return rel;
}

pub fn validTarget(adapter: View.Adapter, path: []const u8) bool {
    if (adapter == .browser) return paths.absolute(path) and chromiumImage(path);
    if (adapter == .node) return files.validRelative(path) and
        (std.ascii.endsWithIgnoreCase(path, ".js") or std.ascii.endsWithIgnoreCase(path, ".mjs") or
            std.ascii.endsWithIgnoreCase(path, ".cjs"));
    const extension: []const u8 = switch (adapter) {
        .python => ".py",
        .dotnet => ".dll",
        else => ".exe",
    };
    return std.ascii.endsWithIgnoreCase(path, extension) and files.validRelative(path);
}

test "debug target paths from the picker stay in the workspace" {
    const t = std.testing;
    var selected = "c:/work/工程\\bin\\Debug\\Demo.dll".*;
    try t.expectEqualStrings("bin/Debug/Demo.dll", workspaceRelative("C:\\Work\\工程", &selected).?);
    var outside = "C:\\Work\\工程2\\Demo.dll".*;
    try t.expect(workspaceRelative("C:\\Work\\工程", &outside) == null);
    var escape = "C:\\Work\\工程\\..\\Other\\Demo.dll".*;
    try t.expect(!validTarget(.dotnet, workspaceRelative("C:\\Work\\工程", &escape).?));
}

test "debug target accepts only ordinary workspace-relative executables" {
    const expect = std.testing.expect;
    try expect(validTarget(.llvm, "bin/test app.exe"));
    try expect(validTarget(.python, "examples/test app.py"));
    try expect(validTarget(.dotnet, "bin/Debug/net8.0/Demo.dll"));
    try expect(validTarget(.browser, "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe"));
    try expect(validTarget(.browser, "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe"));
    try expect(!validTarget(.browser, "chrome.exe"));
    try expect(!validTarget(.browser, "C:\\tools\\node.exe"));
    for ([_][]const u8{ "../app.exe", "C:/app.exe", "bin\\app.exe", "app.cmd", "app.exe:payload", "NUL.exe" }) |path|
        try expect(!validTarget(.llvm, path));
    try expect(!validTarget(.python, "../outside.py"));
    try expect(!validTarget(.dotnet, "bin/app.exe"));
}
