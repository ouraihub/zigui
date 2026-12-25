//! Runs one reviewed `git fetch` / `git pull` / `git push` with the system git on a worker thread.
//! Credentials go through the askpass helper; git's own terminal prompts are disabled.
const std = @import("std");
const project = @import("autocode_project");
const git_remote = @import("autocode_project_contract").git_remote;
const Child = @import("zigui_proc").Child;
const Waker = @import("zigui_base").Waker;
const uri = @import("../../../lsp/protocol/uri.zig");

const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
pub const Request = git_remote.Request;
pub const Outcome = git_remote.Outcome;

const max_capture = 64 * 1024;
const max_message = 300;
const common = [_][]const u8{ "--no-pager", "-c", "core.fsmonitor=false", "-c", "log.showSignature=false", "-c", "color.ui=false" };

/// First absolute PATH entry holding a regular `git.exe` outside `root`, canonicalized so a
/// junction or `..` cannot smuggle in a repository-planted executable. Arena-owned.
pub fn findGit(arena: Allocator, io: Io, env: *const Map, root: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, env.get("PATH") orelse return null, ';');
    while (parts.next()) |part| {
        const dir = std.mem.trim(u8, part, " \t\"");
        if (uri.localPath(dir) == null or uri.within(root, dir)) continue;
        const path = Dir.path.join(arena, &.{ dir, "git.exe" }) catch return null;
        const file = Dir.openFileAbsolute(io, path, .{}) catch continue;
        defer file.close(io);
        const stat = file.stat(io) catch continue;
        if (stat.kind != .file) continue;
        var storage: [Dir.max_path_bytes]u8 = undefined;
        const real = uri.localPath(storage[0 .. file.realPath(io, &storage) catch continue]) orelse continue;
        if (uri.within(root, real)) continue;
        return arena.dupe(u8, real) catch null;
    }
    return null;
}

/// Names are validated, never passed as options: remotes follow `--`, branches become
/// `refs/heads/...` refspecs.
pub fn argv(arena: Allocator, git_path: []const u8, request: Request) (Allocator.Error || error{InvalidName})![]const []const u8 {
    var list: std.ArrayList([]const u8) = try .initCapacity(arena, common.len + 7);
    list.appendAssumeCapacity(git_path);
    list.appendSliceAssumeCapacity(&common);
    switch (request) {
        .fetch => |remote| if (remote) |name| {
            if (!project.git_remote_config.validRemote(name)) return error.InvalidName;
            list.appendSliceAssumeCapacity(&.{ "fetch", "--", name });
        } else list.appendSliceAssumeCapacity(&.{ "fetch", "--all" }),
        .push => |p| {
            if (!project.git_remote_config.validRemote(p.remote)) return error.InvalidName;
            const local = try headRef(arena, p.local);
            const remote = try headRef(arena, p.remote_branch);
            list.appendAssumeCapacity("push");
            if (p.set_upstream) list.appendAssumeCapacity("--set-upstream");
            if (p.force_with_lease) list.appendAssumeCapacity("--force-with-lease");
            const spec = try std.mem.concat(arena, u8, &.{ local, ":", remote });
            list.appendSliceAssumeCapacity(&.{ "--", p.remote, spec });
        },
        .pull => |p| {
            if (!project.git_remote_config.validRemote(p.remote)) return error.InvalidName;
            const branch = try headRef(arena, p.branch);
            list.appendAssumeCapacity("pull");
            // No editor is reachable from the worker, so never open one for the merge message.
            list.appendAssumeCapacity("--no-edit");
            if (p.rebase) list.appendAssumeCapacity("--rebase");
            list.appendSliceAssumeCapacity(&.{ "--", p.remote, branch });
        },
    }
    return list.items;
}

fn headRef(arena: Allocator, branch: []const u8) (Allocator.Error || error{InvalidName})![]const u8 {
    const ref = try std.mem.concat(arena, u8, &.{ "refs/heads/", branch });
    return if (branch.len != 0 and branch[0] != '-' and project.git.validRef(ref)) ref else error.InvalidName;
}

/// Standard output's first and newest bytes; only pull reads them.
pub const Stdout = struct { head: []const u8 = "", tail: []const u8 = "" };

pub fn outcome(arena: Allocator, request: Request, exit_code: u32, stdout: Stdout, stderr: []const u8, canceled_by_user: bool) Allocator.Error!Outcome {
    if (canceled_by_user) return .canceled;
    if (exit_code != 0) return .{ .failed = try failure(arena, stderr, exit_code) };
    return switch (request) {
        .fetch => |remote| if (stderr.len == 0) .up_to_date else .{
            .fetched = if (remote) |name| try arena.dupe(u8, name) else null,
        },
        .push => |p| if (std.mem.endsWith(u8, std.mem.trimEnd(u8, stderr, "\r\n"), "Everything up-to-date"))
            .up_to_date
        else
            .{ .pushed = .{ .branch = try arena.dupe(u8, p.local), .remote = try arena.dupe(u8, p.remote) } },
        .pull => |p| try pulled(arena, p.remote, stdout, stderr),
    };
}

/// Rust remote_output.rs reads pull's stdout: "Already up to date.", "Updating" (fast-forward),
/// "Merge" (merge commit), else "Successfully rebased". Git 2.50 prints the rebase line on
/// stderr, so both streams are checked for it.
fn pulled(arena: Allocator, remote: []const u8, stdout: Stdout, stderr: []const u8) Allocator.Error!Outcome {
    const text = std.mem.trimEnd(u8, stdout.tail, "\r\n");
    if (std.mem.endsWith(u8, text, "Already up to date.")) return .up_to_date;
    const name = try arena.dupe(u8, remote);
    if (std.mem.startsWith(u8, stdout.head, "Updating"))
        return .{ .pulled = .{ .remote = name, .kind = .fast_forward, .files = fileCount(text) } };
    if (std.mem.startsWith(u8, stdout.head, "Merge"))
        return .{ .pulled = .{ .remote = name, .kind = .merged, .files = fileCount(text) } };
    if (std.mem.indexOf(u8, stdout.tail, "Successfully rebased") != null or std.mem.indexOf(u8, stderr, "Successfully rebased") != null)
        return .{ .pulled = .{ .remote = name, .kind = .rebased } };
    return .{ .pulled = .{ .remote = name, .kind = .other } };
}

/// Leading count of git's last summary line ("3 files changed, ..."); null when absent.
fn fileCount(text: []const u8) ?u32 {
    const start = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |at| at + 1 else 0;
    var words = std.mem.tokenizeAny(u8, text[start..], " \t\r");
    return std.fmt.parseInt(u32, words.next() orelse return null, 10) catch null;
}

/// Last meaningful stderr line, with URL credentials removed, control bytes blanked and at most
/// `max_message` bytes of valid UTF-8.
fn failure(arena: Allocator, stderr: []const u8, exit_code: u32) Allocator.Error![]const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, stderr, '\n');
    const line = while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len != 0 and !std.mem.startsWith(u8, trimmed, "hint:")) break trimmed;
    } else return std.fmt.allocPrint(arena, "git exited with code {d}", .{exit_code});
    var out: std.ArrayList(u8) = try .initCapacity(arena, @min(line.len, max_message + 4));
    var i: usize = 0;
    while (i < line.len and out.items.len <= max_message) {
        if (std.mem.startsWith(u8, line[i..], "://")) {
            try out.appendSlice(arena, "://");
            i += 3;
            const end = i + (std.mem.indexOfAny(u8, line[i..], "/ \t'\"") orelse line.len - i);
            if (std.mem.lastIndexOfScalar(u8, line[i..end], '@')) |at| i += at + 1;
            continue;
        }
        try out.append(arena, if (line[i] < 0x20 or line[i] == 0x7f) ' ' else line[i]);
        i += 1;
    }
    var len = @min(out.items.len, max_message);
    while (len < out.items.len and len > 0 and out.items[len] & 0xc0 == 0x80) len -= 1;
    const text = out.items[0..len];
    if (!std.unicode.utf8ValidateSlice(text)) for (text) |*c| {
        if (c.* >= 0x80) c.* = '?';
    };
    return text;
}

pub const Options = struct {
    /// From `findGit`.
    git: []const u8,
    /// Trusted workspace root; git's working directory.
    root: []const u8,
    /// Parent environment; cloned.
    env: *const Map,
    askpass_exe: []const u8,
    pipe_name: []const u8,
    /// Copied; may borrow from the reviewed Plan.
    request: Request,
    /// Woken once `done` is set.
    waker: ?Waker = null,
};

/// One git invocation on its own thread. Poll `done`; `outcome` is valid once it is set.
pub const Run = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    waker: ?Waker,
    root: []const u8,
    argv: []const []const u8,
    env: Map,
    request: Request,
    thread: std.Thread = undefined,
    stderr: Capture = .{},
    stdout: Capture = .{},
    canceled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .canceled,

    pub fn start(gpa: Allocator, io: Io, options: Options) !*Run {
        const self = try gpa.create(Run);
        errdefer gpa.destroy(self);
        // Built in place: the env map and every string keep pointers into this arena.
        self.* = .{ .gpa = gpa, .arena = .init(gpa), .io = io, .waker = options.waker, .root = undefined, .argv = undefined, .env = undefined, .request = undefined };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.request = switch (options.request) {
            .fetch => |remote| .{ .fetch = if (remote) |name| try a.dupe(u8, name) else null },
            .push => |p| .{ .push = .{
                .remote = try a.dupe(u8, p.remote),
                .local = try a.dupe(u8, p.local),
                .remote_branch = try a.dupe(u8, p.remote_branch),
                .set_upstream = p.set_upstream,
                .force_with_lease = p.force_with_lease,
            } },
            .pull => |p| .{ .pull = .{
                .remote = try a.dupe(u8, p.remote),
                .branch = try a.dupe(u8, p.branch),
                .rebase = p.rebase,
            } },
        };
        self.argv = try argv(a, try a.dupe(u8, options.git), self.request);
        self.root = try a.dupe(u8, options.root);
        self.env = try options.env.clone(a);
        // Operate on `root`, not on a repository the app's own launcher pointed at.
        for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE" }) |key| _ = self.env.swapRemove(key);
        for ([_][2][]const u8{
            .{ "GIT_ASKPASS", options.askpass_exe },
            .{ "SSH_ASKPASS", options.askpass_exe },
            .{ "SSH_ASKPASS_REQUIRE", "force" },
            .{ "GIT_TERMINAL_PROMPT", "0" },
            .{ "AUTOCODE_ASKPASS_PIPE", options.pipe_name },
            .{ "LC_ALL", "C" },
        }) |pair| try self.env.put(pair[0], pair[1]);
        self.thread = try std.Thread.spawn(.{}, work, .{self});
        return self;
    }

    /// Also the response to a dismissed credential prompt. The worker terminates the process
    /// tree within one 50 ms poll and reports `.canceled`; Child calls stay on that thread.
    pub fn cancel(self: *Run) void {
        self.canceled.store(true, .release);
    }

    /// Cancels a run still in flight, then waits for its thread.
    pub fn deinit(self: *Run) void {
        self.cancel();
        self.thread.join();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn work(self: *Run) void {
        self.outcome = self.execute() catch |err| switch (err) {
            error.FileNotFound, error.InvalidExecutable => .git_missing,
            else => .{ .failed = @errorName(err) },
        };
        self.done.store(true, .release);
        if (self.waker) |waker| waker.wake();
    }

    fn execute(self: *Run) !Outcome {
        const a = self.arena.allocator();
        var child = try Child.spawn(a, .{ .argv = self.argv, .env = &self.env, .cwd = self.root });
        defer child.deinit();
        child.closeStdin();
        // Terminating the job closes every write end, so both readers finish before joining.
        const code: ?u32 = blk: {
            const out = try std.Thread.spawn(.{}, Capture.read, .{ &self.stdout, self.io, child.stdoutFile() });
            defer {
                child.terminate();
                out.join();
            }
            const err = try std.Thread.spawn(.{}, Capture.read, .{ &self.stderr, self.io, child.stderrFile() });
            defer {
                child.terminate();
                err.join();
            }
            while (!self.canceled.load(.acquire)) {
                if (try child.waitTimeout(50)) |status| break :blk status;
            }
            break :blk null;
        };
        const stdout: Stdout = .{ .head = self.stdout.head[0..self.stdout.head_len], .tail = self.stdout.slice() };
        return outcome(a, self.request, code orelse return .canceled, stdout, self.stderr.slice(), self.canceled.load(.acquire));
    }
};

/// Keeps the newest bytes, which classification reads, plus the first few for pull's prefix.
const Capture = struct {
    bytes: [max_capture]u8 = undefined,
    len: usize = 0,
    head: [16]u8 = undefined,
    head_len: usize = 0,

    fn read(self: *Capture, io: Io, file: Io.File) void {
        while (true) {
            if (self.len == self.bytes.len) {
                const keep = self.bytes.len / 2;
                std.mem.copyForwards(u8, self.bytes[0..keep], self.bytes[self.bytes.len - keep ..]);
                self.len = keep;
            }
            const n = file.readStreaming(io, &.{self.bytes[self.len..]}) catch return;
            if (n == 0) return;
            const first = @min(n, self.head.len - self.head_len);
            @memcpy(self.head[self.head_len..][0..first], self.bytes[self.len..][0..first]);
            self.head_len += first;
            self.len += n;
        }
    }

    fn slice(self: *const Capture) []const u8 {
        return self.bytes[0..self.len];
    }
};

test "Git remote argv places validated names after options and refspecs as full refs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const git = "C:\\Git\\cmd\\git.exe";
    const cases = [_]struct { request: Request, tail: []const []const u8 }{
        .{ .request = .{ .fetch = "origin" }, .tail = &.{ "fetch", "--", "origin" } },
        .{ .request = .{ .fetch = null }, .tail = &.{ "fetch", "--all" } },
        .{ .request = .{ .push = .{ .remote = "origin", .local = "feature/x", .remote_branch = "main", .set_upstream = false, .force_with_lease = false } }, .tail = &.{ "push", "--", "origin", "refs/heads/feature/x:refs/heads/main" } },
        .{ .request = .{ .push = .{ .remote = "up", .local = "a", .remote_branch = "a", .set_upstream = true, .force_with_lease = true } }, .tail = &.{ "push", "--set-upstream", "--force-with-lease", "--", "up", "refs/heads/a:refs/heads/a" } },
        .{ .request = .{ .pull = .{ .remote = "origin", .branch = "main", .rebase = false } }, .tail = &.{ "pull", "--no-edit", "--", "origin", "refs/heads/main" } },
        .{ .request = .{ .pull = .{ .remote = "up", .branch = "feature/x", .rebase = true } }, .tail = &.{ "pull", "--no-edit", "--rebase", "--", "up", "refs/heads/feature/x" } },
    };
    for (cases) |case| {
        const got = try argv(a, git, case.request);
        const want = try std.mem.concat(a, []const u8, &.{ &.{git}, &common, case.tail });
        try t.expectEqual(want.len, got.len);
        for (want, got) |x, y| try t.expectEqualStrings(x, y);
    }
    for ([_][]const u8{ "-u", "--upload-pack=evil", "a b", "a:b", "", "a\x01", "../x", "o/" }) |bad| {
        try t.expectError(error.InvalidName, argv(a, git, .{ .fetch = bad }));
        try t.expectError(error.InvalidName, argv(a, git, .{ .push = .{ .remote = bad, .local = "a", .remote_branch = "a", .set_upstream = false, .force_with_lease = false } }));
        try t.expectError(error.InvalidName, argv(a, git, .{ .pull = .{ .remote = bad, .branch = "a", .rebase = false } }));
    }
    for ([_][]const u8{ "-f", "a:b", "a..b", "a b", "", "x.lock", "a@{1}", "a^" }) |bad| {
        try t.expectError(error.InvalidName, argv(a, git, .{ .push = .{ .remote = "origin", .local = bad, .remote_branch = "a", .set_upstream = false, .force_with_lease = false } }));
        try t.expectError(error.InvalidName, argv(a, git, .{ .push = .{ .remote = "origin", .local = "a", .remote_branch = bad, .set_upstream = false, .force_with_lease = false } }));
        try t.expectError(error.InvalidName, argv(a, git, .{ .pull = .{ .remote = "origin", .branch = bad, .rebase = false } }));
    }
}

test "Git remote outcome classifies git output and redacts credentials from failures" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const push: Request = .{ .push = .{ .remote = "origin", .local = "dev", .remote_branch = "dev", .set_upstream = false, .force_with_lease = false } };
    const none: Stdout = .{};
    try t.expect(try outcome(a, .{ .fetch = "origin" }, 0, none, "", false) == .up_to_date);
    try t.expectEqualStrings("origin", (try outcome(a, .{ .fetch = "origin" }, 0, none, "From x\n * branch\n", false)).fetched.?);
    try t.expect((try outcome(a, .{ .fetch = null }, 0, none, "Fetching origin\n", false)).fetched == null);
    try t.expect(try outcome(a, push, 0, none, "Everything up-to-date\n", false) == .up_to_date);
    const pushed = (try outcome(a, push, 0, none, "To x\n   1..2  dev -> dev\n", false)).pushed;
    try t.expectEqualStrings("dev", pushed.branch);
    try t.expectEqualStrings("origin", pushed.remote);
    try t.expect(try outcome(a, push, 128, none, "fatal: x\n", true) == .canceled);
    const stderr = "remote: Invalid username or token.\nfatal: Authentication failed for 'https://bob:ghp_secret@github.com/o/r.git/'\nhint: try again\n\n";
    try t.expectEqualStrings("fatal: Authentication failed for 'https://github.com/o/r.git/'", (try outcome(a, push, 128, none, stderr, false)).failed);
    try t.expectEqualStrings("git exited with code 1", (try outcome(a, push, 1, none, "hint: only hints\n", false)).failed);
    var long: [407]u8 = undefined;
    @memcpy(long[0..7], "fatal: ");
    for (0..200) |i| @memcpy(long[7 + 2 * i ..][0..2], "\xc3\xa9");
    const clipped = (try outcome(a, .{ .fetch = null }, 1, none, &long, false)).failed;
    try t.expect(clipped.len <= 300 and std.unicode.utf8ValidateSlice(clipped));
}

test "Git pull outcome follows Rust remote_output from real git 2.50 streams" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pull: Request = .{ .pull = .{ .remote = "origin", .branch = "main", .rebase = false } };
    const fetch_noise = "From C:/up\n * branch            main       -> FETCH_HEAD\n";
    const out = struct {
        fn of(text: []const u8) Stdout {
            return .{ .head = text[0..@min(text.len, 16)], .tail = text };
        }
    }.of;
    try t.expect(try outcome(a, pull, 0, out("Already up to date.\n"), fetch_noise, false) == .up_to_date);
    const merged = (try outcome(a, pull, 0, out("Merge made by the 'ort' strategy.\n f1 | 1 +\n f2 | 1 +\n 3 files changed, 3 insertions(+)\n"), fetch_noise, false)).pulled;
    try t.expect(merged.kind == .merged and merged.files.? == 3);
    try t.expectEqualStrings("origin", merged.remote);
    // Git ends a fast-forward with "create mode" lines; Rust then reports no file count.
    const ff = (try outcome(a, pull, 0, out("Updating 71d3930..a7d207e\nFast-forward\n b | 1 +\n 1 file changed, 1 insertion(+)\n create mode 100644 b\n"), fetch_noise, false)).pulled;
    try t.expect(ff.kind == .fast_forward and ff.files == null);
    const ff_one = (try outcome(a, pull, 0, out("Updating 1..2\nFast-forward\n a | 2 +-\n 1 file changed, 1 insertion(+), 1 deletion(-)\n"), fetch_noise, false)).pulled;
    try t.expect(ff_one.files.? == 1);
    // Rebase reports on stderr with stdout empty.
    const rebased = (try outcome(a, pull, 0, out(""), fetch_noise ++ "Rebasing (1/1)\nSuccessfully rebased and updated refs/heads/main.\n", false)).pulled;
    try t.expect(rebased.kind == .rebased);
    try t.expect((try outcome(a, pull, 0, out(""), fetch_noise, false)).pulled.kind == .other);
    // A dirty worktree makes git refuse; the last stderr line is shown.
    try t.expectEqualStrings("Merge with strategy ort failed.", (try outcome(a, pull, 2, out(""), "error: Your local changes would be overwritten by merge:\nPlease commit your changes or stash them before you merge.\nAborting\nMerge with strategy ort failed.\n", false)).failed);
}
