//! User-pinned, standalone Prettier CLI. No shell, workspace metadata, or external plugins.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const E = @import("autocode_settings_contract").editor;
const Waker = @import("zigui_base").Waker;
const TraceId = @import("zigui_base").TraceId;
const Child = @import("zigui_proc").Child;
const launch = @import("../../../lsp/server/launch.zig");
const uri = @import("../../../lsp/protocol/uri.zig");
const max_bytes = @import("autocode_project").editor_file.max_bytes;
const max_stderr_bytes = 64 * 1024;
pub const timeout_ms = 2000;
const max_args_bytes = 4096 + 1024;

const Option = struct {
    key: []const u8,
    cli: []const u8,
    kind: union(enum) { flag, number: u16, choice: []const []const u8 },
};
const options: []const Option = &.{
    .{ .key = "printWidth", .cli = "print-width", .kind = .{ .number = 4096 } },
    .{ .key = "tabWidth", .cli = "tab-width", .kind = .{ .number = 32 } },
    .{ .key = "useTabs", .cli = "use-tabs", .kind = .flag },
    .{ .key = "semi", .cli = "semi", .kind = .flag },
    .{ .key = "singleQuote", .cli = "single-quote", .kind = .flag },
    .{ .key = "jsxSingleQuote", .cli = "jsx-single-quote", .kind = .flag },
    .{ .key = "bracketSpacing", .cli = "bracket-spacing", .kind = .flag },
    .{ .key = "bracketSameLine", .cli = "bracket-same-line", .kind = .flag },
    .{ .key = "singleAttributePerLine", .cli = "single-attribute-per-line", .kind = .flag },
    .{ .key = "vueIndentScriptAndStyle", .cli = "vue-indent-script-and-style", .kind = .flag },
    .{ .key = "arrowParens", .cli = "arrow-parens", .kind = .{ .choice = &.{ "always", "avoid" } } },
    .{ .key = "trailingComma", .cli = "trailing-comma", .kind = .{ .choice = &.{ "all", "es5", "none" } } },
    .{ .key = "proseWrap", .cli = "prose-wrap", .kind = .{ .choice = &.{ "always", "never", "preserve" } } },
    .{ .key = "quoteProps", .cli = "quote-props", .kind = .{ .choice = &.{ "as-needed", "consistent", "preserve" } } },
    .{ .key = "htmlWhitespaceSensitivity", .cli = "html-whitespace-sensitivity", .kind = .{ .choice = &.{ "css", "strict", "ignore" } } },
    .{ .key = "embeddedLanguageFormatting", .cli = "embedded-language-formatting", .kind = .{ .choice = &.{ "auto", "off" } } },
};

const Parser = struct { name: []const u8, extensions: []const []const u8 = &.{} };
const parsers: []const Parser = &.{
    .{ .name = "babel", .extensions = &.{ ".js", ".jsx", ".mjs", ".cjs" } },
    .{ .name = "typescript", .extensions = &.{ ".ts", ".tsx", ".mts", ".cts" } },
    .{ .name = "json", .extensions = &.{".json"} },
    .{ .name = "jsonc", .extensions = &.{".jsonc"} },
    .{ .name = "json5", .extensions = &.{".json5"} },
    .{ .name = "markdown", .extensions = &.{ ".md", ".markdown" } },
    .{ .name = "mdx", .extensions = &.{".mdx"} },
    .{ .name = "yaml", .extensions = &.{ ".yaml", ".yml" } },
    .{ .name = "css", .extensions = &.{".css"} },
    .{ .name = "scss", .extensions = &.{".scss"} },
    .{ .name = "less", .extensions = &.{".less"} },
    .{ .name = "html", .extensions = &.{ ".html", ".htm" } },
    .{ .name = "vue", .extensions = &.{".vue"} },
    .{ .name = "graphql", .extensions = &.{ ".graphql", ".gql" } },
    .{ .name = "angular" },
    .{ .name = "flow" },
    .{ .name = "babel-flow" },
    .{ .name = "babel-ts" },
    .{ .name = "json-stringify" },
    .{ .name = "glimmer" },
    .{ .name = "acorn" },
    .{ .name = "espree" },
    .{ .name = "meriyah" },
    .{ .name = "lwc" },
};

fn addArg(args: *Io.Writer, value: []const u8) !void {
    try args.writeAll(value);
    try args.writeByte(0);
}

/// Builds only fixed switches and validated values. No path or filename from the document
/// enters the process. Editor save settings, not the CLI, own line endings.
fn arguments(args: *Io.Writer, executable: []const u8, parser: []const u8, raw: std.json.Value) !void {
    for ([_][]const u8{ executable, "--no-config", "--no-editorconfig", "--end-of-line=lf", "--parser", parser }) |arg| try addArg(args, arg);
    if (raw == .null) return;
    if (raw != .object or raw.object.count() > options.len) return error.UnsupportedOption;
    var seen: usize = 0;
    // Fixed order also makes the options independent of JSON key ordering.
    for (options) |opt| {
        const value = raw.object.get(opt.key) orelse continue;
        seen += 1;
        var buf: [80]u8 = undefined;
        const arg = switch (opt.kind) {
            .flag => if (value == .bool)
                try std.fmt.bufPrint(&buf, "--{s}{s}", .{ if (value.bool) "" else "no-", opt.cli })
            else
                return error.UnsupportedOption,
            .number => |max| if (value == .integer and value.integer >= 1 and value.integer <= max)
                try std.fmt.bufPrint(&buf, "--{s}={d}", .{ opt.cli, value.integer })
            else
                return error.UnsupportedOption,
            .choice => |choices| blk: {
                if (value == .string) for (choices) |choice| {
                    if (std.mem.eql(u8, choice, value.string))
                        break :blk try std.fmt.bufPrint(&buf, "--{s}={s}", .{ opt.cli, choice });
                };
                return error.UnsupportedOption;
            },
        };
        try addArg(args, arg);
    }
    if (seen != raw.object.count()) return error.UnsupportedOption;
}

const Plan = struct { executable: E.FormatterExecutable, parser: []const u8, options: std.json.Value };

fn plan(prefs: *const E.Settings, path: []const u8, lang: ?[]const u8, root: []const u8) ?Plan {
    if (!prefs.flag(.prettier_allowed, lang)) return null;
    const exe = (prefs.get(.prettier_executable, null) orelse return null).formatter_executable;
    const local = uri.localPath(exe.path) orelse return null;
    if (!std.ascii.endsWithIgnoreCase(local, ".exe") or local.len != exe.path.len or local[2] != '\\') return null;
    var components = std.mem.splitScalar(u8, local[3..], '\\');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.indexOfAny(u8, component, ":/~") != null or
            component[component.len - 1] == '.' or component[component.len - 1] == ' ') return null;
    }
    // Compare the canonical names with Windows case folding. Neither workspace-local
    // executables nor a PATH/npm launcher are authorized by the workspace grant.
    const base = std.mem.trimEnd(u8, uri.localPath(root) orelse return null, "\\/");
    // Compare whole prefixes ending at separators: Unicode case variants can
    // occupy different byte counts, and a sliced byte prefix could be invalid UTF-8.
    var cursor: usize = 2;
    while (std.mem.indexOfScalarPos(u8, local, cursor, '\\')) |end| : (cursor = end + 1) {
        if (std.os.windows.eqlIgnoreCaseWtf8(base, local[0..end])) return null;
    }
    if (std.os.windows.eqlIgnoreCaseWtf8(base, local)) return null;
    if (prefs.get(.prettier_plugins, lang)) |plugins| if (plugins.names.len != 0) return null;
    const explicit = if (prefs.get(.prettier_parser, lang)) |parser| parser.text else null;
    const parser = selectParser(path, explicit) orelse return null;
    const raw = if (prefs.get(.prettier_options, lang)) |value| value.json else .null;
    return .{ .executable = exe, .parser = parser, .options = raw };
}

fn selectParser(path: []const u8, setting: ?[]const u8) ?[]const u8 {
    const explicit = if (setting != null and setting.?.len != 0) setting else null;
    const extension = Io.Dir.path.extension(path);
    for (parsers) |p| {
        if (explicit) |name| {
            if (std.mem.eql(u8, p.name, name)) return p.name;
        } else for (p.extensions) |ext| {
            if (std.ascii.eqlIgnoreCase(extension, ext)) return p.name;
        }
    }
    return null;
}

/// Worker borrows no document, settings, or project pointers. The UI keeps the waker
/// alive until join, and checks the buffer generation/revision before using the result.
pub const Job = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    waker: Waker,
    trace: TraceId,
    args: []const u8,
    digest: launch.Digest,
    input: []const u8,
    deadline: Io.Timestamp,
    thread: std.Thread,
    canceled: std.atomic.Value(bool) = .init(false),
    complete: std.atomic.Value(bool) = .init(false),
    result: anyerror![]const u8 = error.FormatFailed,

    pub fn start(gpa: Allocator, io: Io, waker: Waker, prefs: *const E.Settings, path: []const u8, lang: ?[]const u8, root: []const u8, input: []const u8, trace: TraceId) !?*Job {
        if (comptime builtin.os.tag != .windows) return null;
        const spec = plan(prefs, path, lang, root) orelse return null;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var storage: [max_args_bytes]u8 = undefined;
        var command = Io.Writer.fixed(&storage);
        try arguments(&command, spec.executable.path, spec.parser, spec.options);
        const args = try a.dupe(u8, command.buffered());
        const snapshot = try a.dupe(u8, input);
        job.* = .{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .waker = waker,
            .trace = trace,
            .args = args,
            .digest = spec.executable.sha256,
            .input = snapshot,
            .deadline = Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(timeout_ms)),
            .thread = undefined,
        };
        job.thread = try std.Thread.spawn(.{}, run, .{job});
        return job;
    }

    /// Recheck effective authorization and invocation against current settings before saving.
    pub fn stillAllowed(self: *const Job, prefs: *const E.Settings, path: []const u8, lang: ?[]const u8, root: []const u8) bool {
        const spec = plan(prefs, path, lang, root) orelse return false;
        if (!std.mem.eql(u8, &self.digest, &spec.executable.sha256)) return false;
        var storage: [max_args_bytes]u8 = undefined;
        var command = Io.Writer.fixed(&storage);
        arguments(&command, spec.executable.path, spec.parser, spec.options) catch return false;
        return std.mem.eql(u8, self.args, command.buffered());
    }

    pub fn cancel(self: *Job) void {
        self.canceled.store(true, .release);
    }

    pub fn deinit(self: *Job) void {
        self.thread.join();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn run(self: *Job) void {
        const guard = self.trace.associatePanic();
        defer guard.restore();
        self.result = self.format();
        self.complete.store(true, .release);
        self.waker.wake();
    }

    fn format(self: *Job) ![]const u8 {
        try self.checkDeadline();
        const a = self.arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        var args = std.mem.splitScalar(u8, self.args[0 .. self.args.len - 1], 0);
        while (args.next()) |arg| try argv.append(a, arg);
        var env = std.process.Environ.Map.init(a);
        var system_wide: [260]u16 = undefined;
        const len = GetSystemDirectoryW(&system_wide, system_wide.len);
        if (len == 0 or len >= system_wide.len) return error.NoSystemDirectory;
        const cwd = try std.unicode.wtf16LeToWtf8Alloc(a, system_wide[0..len]);
        if (Io.Dir.path.dirname(cwd)) |system_root| {
            try env.put("SystemRoot", system_root);
            try env.put("WINDIR", system_root);
        }
        // Reject redirected network drives and non-fixed volumes before taking the pin.
        const local = uri.localPath(argv.items[0]) orelse return error.InvalidExecutable;
        const drive: [3:0]u16 = .{ local[0], ':', '\\' };
        if (GetDriveTypeW(&drive) != 3) return error.InvalidExecutable;
        var child = blk: {
            const pin = try launch.verified(a, self.io, argv.items[0], self.digest);
            defer pin.close(self.io);
            try self.checkDeadline();
            // The pin protects only the executable bytes, not arbitrary DLLs/scripts.
            // It must be a trusted self-contained installation in a protected directory.
            break :blk try Child.spawn(a, .{ .argv = argv.items, .env = &env, .cwd = cwd });
        };
        defer child.deinit();

        // Main worker waits with a wall-clock deadline while separate threads do all
        // potentially blocking pipe IO. Terminate the job before joining either pipe.
        const out = try a.alloc(u8, max_bytes);
        var overflow = std.atomic.Value(bool).init(false);
        var output: Output = .{ .bytes = out, .overflow = &overflow };
        var written: bool = false;
        const code = blk: {
            const writer = try std.Thread.spawn(.{}, writeInput, .{ self.io, &child, self.input, &written });
            defer {
                child.terminate();
                writer.join();
            }
            const reader = try std.Thread.spawn(.{}, Output.read, .{ self.io, child.stdoutFile(), &output });
            defer {
                child.terminate();
                reader.join();
            }
            const stderr = try std.Thread.spawn(.{}, discardStderr, .{ self.io, child.stderrFile(), &overflow });
            defer {
                child.terminate();
                stderr.join();
            }
            while (true) {
                try self.checkDeadline();
                if (overflow.load(.acquire)) return error.InvalidFormatterOutput;
                if (try child.waitTimeout(20)) |status| break :blk status;
            }
        };
        try self.checkDeadline();
        if (code != 0 or !written) return error.FormatFailed;
        if (overflow.load(.acquire)) return error.InvalidFormatterOutput;
        const bytes = out[0 .. output.len orelse return error.InvalidFormatterOutput];
        if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfAny(u8, bytes, "\x00\r") != null or
            std.mem.startsWith(u8, bytes, "\xef\xbb\xbf") or
            (bytes.len == 0 and std.mem.trim(u8, self.input, " \t\n\r").len != 0)) return error.InvalidFormatterOutput;
        return bytes;
    }

    fn checkDeadline(self: *const Job) !void {
        if (self.canceled.load(.acquire)) return error.FormatCanceled;
        if (Io.Timestamp.now(self.io, .awake).nanoseconds >= self.deadline.nanoseconds) return error.FormatTimedOut;
    }
};

fn writeInput(io: Io, child: *Child, input: []const u8, written: *bool) void {
    defer child.closeStdin();
    child.stdinFile().?.writeStreamingAll(io, input) catch return;
    written.* = true;
}

fn discardStderr(io: Io, file: Io.File, overflow: *std.atomic.Value(bool)) void {
    var buffer: [4096]u8 = undefined;
    var remaining: usize = max_stderr_bytes;
    while (true) {
        const n = file.readStreaming(io, &.{&buffer}) catch return;
        if (n == 0) return;
        if (n > remaining) {
            overflow.store(true, .release);
            return;
        }
        remaining -= n;
    }
}

const Output = struct {
    bytes: []u8,
    overflow: *std.atomic.Value(bool),
    len: ?usize = null,

    fn read(io: Io, file: Io.File, self: *Output) void {
        var pos: usize = 0;
        var extra: [1]u8 = undefined;
        while (true) {
            const got = file.readStreaming(io, &.{if (pos == self.bytes.len) &extra else self.bytes[pos..]}) catch |err| switch (err) {
                error.EndOfStream => 0,
                else => return,
            };
            if (got == 0) {
                self.len = pos;
                return;
            }
            if (pos == self.bytes.len) {
                self.overflow.store(true, .release);
                return;
            }
            pos += got;
        }
    }
};

extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;
extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;

test "Prettier selects builtin parsers and only passes bounded formatting options" {
    const t = std.testing;
    try t.expectEqualStrings("typescript", selectParser("nested/x.TSX", null).?);
    try t.expectEqualStrings("babel", selectParser("x.js", "").?);
    try t.expectEqualStrings("jsonc", selectParser("custom", "jsonc").?);
    try t.expect(selectParser("x.unknown", null) == null);
    try t.expect(selectParser("x.js", "external-plugin") == null);
    var storage: [max_args_bytes]u8 = undefined;
    var args = Io.Writer.fixed(&storage);
    const raw = try std.json.parseFromSlice(std.json.Value, t.allocator, "{\"printWidth\":88,\"semi\":false,\"trailingComma\":\"none\"}", .{});
    defer raw.deinit();
    try arguments(&args, "tool.exe", "babel", raw.value);
    try t.expectEqualStrings("tool.exe\x00--no-config\x00--no-editorconfig\x00--end-of-line=lf\x00--parser\x00babel\x00--print-width=88\x00--no-semi\x00--trailing-comma=none\x00", args.buffered());
    for ([_][]const u8{ "{\"plugins\":[\"evil\"]}", "{\"config\":\"./script.js\"}", "{\"printWidth\":9000}", "{\"trailingComma\":\"--plugin=bad\"}" }) |source| {
        const bad = try std.json.parseFromSlice(std.json.Value, t.allocator, source, .{});
        defer bad.deinit();
        try t.expectError(error.UnsupportedOption, arguments(&args, "tool.exe", "babel", bad.value));
    }
}

test "Prettier requires user consent and rejects workspace tools and external plugins" {
    const t = std.testing;
    const root = "C:\\Workspace";
    var prefs: E.Settings = .{};
    const gate = @backingInt(E.Id.prettier_allowed);
    const tool = @backingInt(E.Id.prettier_executable);
    prefs.global[tool] = .{ .formatter_executable = .{ .path = "C:\\Tools\\prettier.exe", .sha256 = @splat(0) } };
    try t.expect(plan(&prefs, "nested/file.js", null, root) == null);
    prefs.global[gate] = .{ .flag = true };
    try t.expectEqualStrings("babel", plan(&prefs, "nested/file.js", null, root).?.parser);
    try t.expect(plan(&prefs, "nested/file.json", null, "c:\\tools") == null);
    prefs.global[@backingInt(E.Id.prettier_plugins)] = .{ .names = &.{"./plugin.js"} };
    try t.expect(plan(&prefs, "file.js", null, root) == null);
    prefs.global[@backingInt(E.Id.prettier_plugins)] = .{ .names = &.{} };
    prefs.global[tool].?.formatter_executable.path = "prettier.exe";
    try t.expect(plan(&prefs, "file.js", null, root) == null);
}

test "formatter output must fit the exact stdout budget" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "stdout", .data = "abcd" });
    for ([_]usize{ 3, 4, 5 }) |capacity| {
        const file = try tmp.dir.openFile(t.io, "stdout", .{});
        defer file.close(t.io);
        var overflow = std.atomic.Value(bool).init(false);
        var bytes: [5]u8 = undefined;
        var output: Output = .{ .bytes = bytes[0..capacity], .overflow = &overflow };
        Output.read(t.io, file, &output);
        try t.expectEqual(capacity < 4, overflow.load(.acquire));
        if (capacity >= 4) try t.expectEqualStrings("abcd", bytes[0..output.len.?]) else try t.expect(output.len == null);
    }
}

test "[integration] a changed Prettier executable is rejected before process creation" {
    const policy = @import("test_policy");
    if (comptime builtin.os.tag != .windows)
        return policy.missing("Prettier executable change", "requires Windows");
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "prettier.exe", .data = "changed bytes" });
    var storage: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = blk: {
        const file = try tmp.dir.openFile(t.io, "prettier.exe", .{});
        defer file.close(t.io);
        break :blk storage[0..try file.realPath(t.io, &storage)];
    };
    const local = uri.localPath(path) orelse
        return policy.missing("Prettier executable change", "requires a local temporary path");
    const drive: [3:0]u16 = .{ local[0], ':', '\\' };
    switch (GetDriveTypeW(&drive)) {
        3 => {}, // DRIVE_FIXED
        2, 4, 5, 6 => return policy.missing("Prettier executable change", "requires fixed disk"),
        else => return error.UnknownFixtureDrive,
    }
    var prefs: E.Settings = .{};
    prefs.global[@backingInt(E.Id.prettier_allowed)] = .{ .flag = true };
    prefs.global[@backingInt(E.Id.prettier_executable)] = .{ .formatter_executable = .{ .path = path, .sha256 = @splat(0) } };
    const Noop = struct {
        fn wake(_: *anyopaque) void {}
    };
    const job = (try Job.start(t.allocator, t.io, .{ .ptr = &storage, .wakeFn = Noop.wake }, &prefs, "file.js", null, "C:\\ProtectedProject", "let x=3", .none)) orelse return error.UnexpectedDisallowedFormatter;
    defer job.deinit();
    const deadline = Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(3));
    while (!job.complete.load(.acquire)) {
        if (Io.Timestamp.now(t.io, .awake).nanoseconds >= deadline.nanoseconds) return error.TestFormatterTimedOut;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    try t.expectError(error.ExecutableChanged, job.result);
}
