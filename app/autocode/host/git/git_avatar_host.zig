//! UI-thread avatar cache. The worker owns only its request and result.
const std = @import("std");
const ui = @import("zigui_ui");
const base = @import("zigui_base");
const project = @import("autocode_project");
const Workbench = @import("../../workbench.zig").Workbench;
const Source = @import("autocode_shell").GitAvatarSource;
const trust = @import("../workspace/workspace_trust.zig");
const transport = @import("git_avatar_fetch.zig");
const image = @import("../../platform/windows/git_avatar_image.zig");
const Oid = [20]u8;
const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    waker: base.Waker,
    repo: transport.Repo,
    oid: Oid,
    token: base.CancelToken = .{},
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    pixels: ?ui.Pixmap = null,

    fn run(self: *Job) void {
        self.pixels = self.load() catch null;
        self.done.store(true, .release);
        self.waker.wake();
    }

    fn load(self: *Job) !ui.Pixmap {
        const bytes = try transport.fetch(&self.repo, self.oid, self.gpa, self.io, &self.token);
        defer self.gpa.free(bytes);
        try self.token.check(self.io);
        return image.decode(self.gpa, bytes);
    }
};

const Entry = struct {
    oid: Oid,
    // Also caches failed requests, so a paint loop cannot trigger retries.
    pixels: ?ui.Pixmap,
    used: u64,
};

pub const State = struct {
    // ponytail: one request at a time and a small per-project LRU; no disk cache.
    entries: [64]Entry = undefined,
    len: usize = 0,
    frame: u64 = 0,
    repo: ?transport.Repo = null,
    resolved: bool = false,
    clear_pending: bool = false,
    wanted: ?Oid = null,
    job_visible: bool = false,
    job: ?*Job = null,

    /// Called before drawing, when the previous frame's images may be retired.
    pub fn beforeFrame(self: *State, app: *Workbench) void {
        self.frame +%= 1;
        self.wanted = null;
        self.job_visible = false;
        app.shell.git_avatars = null;
        const root = if (enabled(app)) trust.executionRoot(app) else null;
        if (root == null) self.reset(app);
        if (self.clear_pending) self.clear(app.allocator);
        if (self.job) |job| {
            if (job.done.load(.acquire)) {
                if (!job.token.isCanceled()) {
                    self.store(app.allocator, job.oid, job.pixels);
                    job.pixels = null;
                }
                self.join(job);
            }
        }
        const path = root orelse return;
        if (!visible(app)) return;
        if (!self.resolved) {
            self.resolved = true;
            self.repo = resolve(app, path);
        }
        if (self.repo != null) app.shell.git_avatars = Source{ .context = self, .lookup = lookup };
    }

    pub fn afterFrame(self: *State, app: *Workbench) void {
        if (self.job) |job| {
            if (!self.job_visible or !enabled(app) or !visible(app)) job.token.cancel();
            return;
        }
        const oid = self.wanted orelse return;
        if (!enabled(app) or !visible(app) or !trust.validateExecutionRoot(app)) return;
        const repo = self.repo orelse return;
        const job = app.allocator.create(Job) catch return;
        job.* = .{ .gpa = app.allocator, .io = app.io, .waker = app.window.waker(), .repo = repo, .oid = oid };
        job.thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
            app.allocator.destroy(job);
            return;
        };
        self.job = job;
    }

    /// Cancel immediately; keep borrowed pixels alive until the next frame.
    pub fn reset(self: *State, app: *Workbench) void {
        app.shell.git_avatars = null;
        self.resolved = false;
        self.repo = null;
        self.wanted = null;
        self.clear_pending = true;
        if (self.job) |job| job.token.cancel();
    }

    pub fn stop(self: *State) void {
        if (self.job) |job| {
            job.token.cancel();
            self.join(job);
        }
    }

    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.stop();
        self.clear(a);
    }

    fn join(self: *State, job: *Job) void {
        job.thread.join();
        if (job.pixels) |*pixels| pixels.deinit(job.gpa);
        job.gpa.destroy(job);
        self.job = null;
    }

    fn clear(self: *State, a: std.mem.Allocator) void {
        for (self.entries[0..self.len]) |*entry| if (entry.pixels) |*pixels| pixels.deinit(a);
        self.len = 0;
        self.clear_pending = false;
    }

    fn lookup(context: *anyopaque, oid: Oid) ?ui.Image {
        const self: *State = @ptrCast(@alignCast(context));
        for (self.entries[0..self.len]) |*entry| {
            if (!std.mem.eql(u8, &entry.oid, &oid)) continue;
            entry.used = self.frame;
            const pixels = entry.pixels orelse return null;
            return .{ .w = pixels.w, .h = pixels.h, .pixels = pixels.data };
        }
        if (self.job) |job| if (std.mem.eql(u8, &job.oid, &oid)) {
            self.job_visible = true;
            return null;
        };
        if (self.wanted == null) self.wanted = oid;
        return null;
    }

    fn store(self: *State, a: std.mem.Allocator, oid: Oid, pixels: ?ui.Pixmap) void {
        var at = self.len;
        if (self.len == self.entries.len) {
            at = 0;
            for (self.entries[1..], 1..) |entry, i| {
                if (entry.used < self.entries[at].used) at = i;
            }
            if (self.entries[at].pixels) |*old| old.deinit(a);
        } else self.len += 1;
        self.entries[at] = .{ .oid = oid, .pixels = pixels, .used = self.frame };
    }
};

fn enabled(app: *const Workbench) bool {
    const prefs = &app.config.editor;
    return prefs.flag(.git_remote_avatars, null) and !prefs.flag(.git_disable_git, null);
}

fn visible(app: *const Workbench) bool {
    const s = &app.shell;
    // While a modal is up, don't queue work for the list behind it.
    if (s.git_history.open) return switch (s.git_history.view) {
        .branches => false,
        .blame => app.config.editor.flag(.git_blame_show_avatar, null),
        .graph => s.git_history.selected != null,
    };
    return s.git_history_list.open != null or (s.panelSelected(.git) and s.git_dock.tab == .history);
}

fn resolve(app: *Workbench, root: []const u8) ?transport.Repo {
    var model = project.Model.init(app.allocator, app.io, root, .{}) catch return null;
    defer model.deinit();
    if (model.resolver.root_inode != app.workspace_trust.inode) return null;
    var plan = project.git_remote_config.plan(&model, app.allocator) catch return null;
    defer plan.deinit();
    const remote = plan.find("upstream") orelse plan.find("origin") orelse return null;
    return transport.parseRemote(remote.url);
}

test "Git avatar cache avoids duplicate requests and retains failures" {
    const t = std.testing;
    var state: State = .{};
    defer state.deinit(t.allocator);
    const failed: Oid = @splat(1);
    const visible_oid: Oid = @splat(2);
    const other: Oid = @splat(3);
    state.store(t.allocator, failed, null);
    try t.expect(State.lookup(&state, failed) == null);
    try t.expect(state.wanted == null);
    _ = State.lookup(&state, visible_oid);
    _ = State.lookup(&state, other);
    try t.expectEqual(@as(?Oid, visible_oid), state.wanted);
    const pixels = try ui.Pixmap.init(t.allocator, 1, 1);
    state.store(t.allocator, visible_oid, pixels);
    try t.expectEqual(pixels.data.ptr, State.lookup(&state, visible_oid).?.pixels.ptr);
}

test {
    _ = transport;
    _ = image;
}
