//! Workbench boundary for Fetch / Pull / Push: refreshes the remote plan, starts one reviewed git
//! run in a trusted project, relays credential prompts, and reports the outcome.
const std = @import("std");
const project = @import("autocode_project");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../workspace/workspace_trust.zig");
const runner = @import("../../platform/windows/git_remote_run.zig");
const askpass = @import("../../platform/windows/git_askpass.zig");

pub const State = struct {
    run: ?*runner.Run = null,
    server: ?*askpass.Server = null,
    prompt_title: [64]u8 = undefined,
    prompt_text: [askpass.max_message]u8 = undefined,

    /// Drives only explicit requests; the history worker publishes the read-only plan.
    pub fn handle(self: *State, app: *Workbench) void {
        const view = &app.shell.git_remote;
        const allowed = trust.executionRoot(app) != null and !app.config.editor.flag(.git_disable_git, null);
        if (!allowed) {
            self.stop(app);
            view.request = null;
            view.cancel_requested = false;
            return;
        }
        if (view.cancel_requested) {
            view.cancel_requested = false;
            if (self.run) |run| run.cancel();
        }
        self.relayPrompt(app);
        if (self.run) |run| if (run.done.load(.acquire)) self.finish(app, run);
        if (view.request) |request| {
            view.request = null;
            if (self.run == null) self.start(app, request);
        }
    }

    fn start(self: *State, app: *Workbench, request: runner.Request) void {
        const view = &app.shell.git_remote;
        view.outcome = null;
        if (!trust.validateExecutionRoot(app)) return;
        const root = trust.executionRoot(app) orelse return;
        // Re-read the reviewed targets before spawning Git, in case a checkout or config edit
        // raced the worker's snapshot. Do not do ancestry or ref scans on the UI thread.
        const reviewed = view.plan orelse return;
        var model = project.Model.init(app.allocator, app.io, root, .{}) catch return self.failStart(app);
        defer model.deinit();
        if (model.resolver.root_inode != app.workspace_trust.inode) return self.failStart(app);
        var latest = project.git_remote_config.plan(&model, app.allocator) catch return self.failStart(app);
        defer latest.deinit();
        if (!reviewed.sameTargets(&latest)) {
            view.outcome = .plan_changed;
            app.shell.git_dock.refresh_requested = true;
            return;
        }
        const env = app.terminal_env orelse return;
        var arena: std.heap.ArenaAllocator = .init(app.allocator);
        defer arena.deinit();
        const git = runner.findGit(arena.allocator(), app.io, env, root) orelse {
            view.outcome = .git_missing;
            return;
        };
        const exe = std.process.executablePathAlloc(app.io, arena.allocator()) catch return self.failStart(app);
        const server = askpass.Server.create(app.allocator, app.io, app.window.waker()) catch return self.failStart(app);
        const run = runner.Run.start(app.allocator, app.io, .{
            .git = git,
            .root = root,
            .env = env,
            .askpass_exe = exe,
            .pipe_name = server.name(),
            .request = request,
            .waker = app.window.waker(),
        }) catch {
            server.destroy(app.allocator);
            return self.failStart(app);
        };
        self.server = server;
        self.run = run;
        view.running = switch (request) {
            .fetch => .fetch,
            .pull => .pull,
            .push => .push,
        };
    }

    fn failStart(_: *State, app: *Workbench) void {
        app.shell.git_remote.outcome = .{ .failed = "could not start git" };
    }

    fn relayPrompt(self: *State, app: *Workbench) void {
        const view = &app.shell.git_remote;
        const server = self.server orelse return;
        if (view.reply) |reply| {
            switch (reply) {
                .answer => |text| server.answer(text),
                .cancel => server.cancel(),
            }
            view.clearReply();
            return;
        }
        if (view.prompt != null) return;
        const question = server.prompt() orelse return;
        const text = question.slice();
        @memcpy(self.prompt_text[0..text.len], text);
        const title = if (self.run) |run| switch (run.request) {
            .fetch => |remote| std.fmt.bufPrint(&self.prompt_title, "git fetch {s}", .{remote orelse "--all"}),
            .pull => |p| std.fmt.bufPrint(&self.prompt_title, "git pull {s} {s}", .{ p.remote, p.branch }),
            .push => |p| std.fmt.bufPrint(&self.prompt_title, "git push {s}", .{p.remote}),
        } catch "git" else "git";
        view.prompt = .{ .title = title, .text = self.prompt_text[0..text.len], .secret = question.secret };
    }

    fn finish(self: *State, app: *Workbench, run: *runner.Run) void {
        const view = &app.shell.git_remote;
        const canceled = if (self.server) |server| server.canceledByUser() else false;
        // Outcome strings live in the run's arena; copy into the plan-independent shell buffer.
        view.outcome = if (canceled) .canceled else copyOutcome(view, run.outcome);
        view.running = null;
        view.prompt = null;
        view.clearReply();
        self.release(app);
        // Fetch moves remote-tracking refs, pull rewrites the worktree and push may set an
        // upstream: refresh local Git views.
        app.shell.git_dock.refresh_requested = true;
    }

    fn release(self: *State, app: *Workbench) void {
        if (self.run) |run| run.deinit();
        self.run = null;
        if (self.server) |server| server.destroy(app.allocator);
        self.server = null;
    }

    /// Cancels a running operation; used when trust is revoked, the workspace changes, or on exit.
    pub fn stop(self: *State, app: *Workbench) void {
        if (self.run == null) return;
        if (self.server) |server| server.cancel();
        if (self.run) |run| run.cancel();
        self.release(app);
        const view = &app.shell.git_remote;
        view.running = null;
        view.prompt = null;
        view.clearReply();
        view.outcome = .canceled;
    }

    pub fn deinit(self: *State, app: *Workbench) void {
        self.stop(app);
    }
};

fn copyOutcome(view: *@import("autocode_shell").GitRemote, outcome: runner.Outcome) runner.Outcome {
    view.resetKept();
    return switch (outcome) {
        .failed => |text| .{ .failed = view.keep(text) },
        .fetched => |name| .{ .fetched = if (name) |n| view.keep(n) else null },
        .pushed => |p| .{ .pushed = .{ .branch = view.keep(p.branch), .remote = view.keep(p.remote) } },
        .pulled => |p| .{ .pulled = .{ .remote = view.keep(p.remote), .kind = p.kind, .files = p.files } },
        else => outcome,
    };
}
