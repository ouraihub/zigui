//! UI-thread policy for the selected document. The session owns protocol I/O.
const std = @import("std");
const base = @import("zigui_base");
const settings = @import("autocode_settings");
const View = @import("autocode_language_contract").State;
const launch = @import("launch.zig");
const grants = @import("grants.zig");
const uri = @import("uri.zig");
const lsp = @import("session.zig");
const tracing = @import("tracing.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;
const Results = @import("controller_results.zig").Results;
const requests = @import("controller_requests.zig");

/// Definition destinations borrowed from this frame's controller and path storage.
pub const Navigation = @import("controller_results.zig").Navigation;
/// A language service location in editor coordinates.
pub const Position = View.Position;

/// Host environment and directories borrowed for the controller's lifetime.
pub const Runtime = struct {
    env: *const std.process.Environ.Map,
    config: Dir,
    exe: Dir,
};

const Plan = struct {
    candidate: launch.Candidate,
    root: []const u8,
    root_uri: []const u8,
    argv: []const []const u8,
    env: std.process.Environ.Map,
    key: grants.Key,
    details: []const u8,
};

const Preparation = struct {
    arena: std.heap.ArenaAllocator,
    worker: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Plan = error.PreparationFailed,
    trace: base.TraceId = .none,

    fn run(
        self: *Preparation,
        io: Io,
        waker: base.Waker,
        runtime: Runtime,
        root: []const u8,
        server: settings.server_registry.Resolved,
    ) void {
        const guard = self.trace.associatePanic();
        defer guard.restore();
        self.result = prepare(self.arena.allocator(), io, runtime, root, server);
        self.done.store(true, .release);
        waker.wake();
    }

    fn prepare(
        a: Allocator,
        io: Io,
        runtime: Runtime,
        root_path: []const u8,
        server: settings.server_registry.Resolved,
    ) !Plan {
        const root_dir = try Dir.openDirAbsolute(io, root_path, .{ .follow_symlinks = false });
        defer root_dir.close(io);
        var path: [Dir.max_path_bytes]u8 = undefined;
        const root = try a.dupe(u8, path[0..try root_dir.realPath(io, &path)]);
        const candidate = try launch.resolve(
            a,
            io,
            runtime.env,
            runtime.config,
            runtime.exe,
            server.path orelse server.definition.command,
        );
        const argv = try a.alloc([]const u8, server.args.len + 1);
        argv[0] = candidate.path;
        @memcpy(argv[1..], server.args);
        var env = try launch.environment(a, runtime.env);
        for (server.definition.env) |item| try env.put(item.name, item.value);
        const invocation = try std.json.Stringify.valueAlloc(a, .{
            .args = server.args,
            .env = server.definition.env,
        }, .{});
        var hash: launch.Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(invocation, &hash, .{});
        const details = try std.fmt.allocPrint(a, "{s} / {s}\n{s}\n{s}\n{s}", .{
            server.definition.source_id, server.definition.name, root, candidate.path, invocation,
        });
        return .{
            .candidate = candidate,
            .root = root,
            .root_uri = try uri.fromPath(a, root),
            .argv = argv,
            .env = env,
            .details = details,
            .key = .{
                .source = server.definition.source_id,
                .server = server.definition.id,
                .workspace = root,
                .program = candidate.path,
                .sha256 = std.fmt.bytesToHex(candidate.sha256, .lower),
                .invocation = std.fmt.bytesToHex(hash, .lower),
            },
        };
    }
};

/// UI-thread lifecycle, approval decisions and coordination of the selected server.
pub const Controller = struct {
    runtime: ?Runtime = null,
    preparation: ?*Preparation = null,
    startup: ?base.log.Span = null,
    plan: ?Plan = null,
    session: ?*lsp.Session = null,
    offered: ?*const settings.server_registry.Definition = null,
    document: requests.Document = .{},
    results: Results = .{},

    /// Join any workers and revoke all view borrows before replacing the language state.
    pub fn reset(self: *Controller, view: *View, gpa: Allocator) void {
        self.stop(view, gpa);
        self.offered = null;
        view.* = .{};
    }

    /// Forget grants for this source and stop its server if currently selected.
    pub fn revoke(
        self: *Controller,
        view: *View,
        gpa: Allocator,
        io: Io,
        source: []const u8,
    ) !void {
        const runtime = self.runtime orelse return error.NoConfiguration;
        try grants.revoke(gpa, io, runtime.config, source);
        if (self.offered) |server| {
            if (std.mem.eql(u8, server.source_id, source)) self.reset(view, gpa);
        }
    }

    fn stop(self: *Controller, view: *View, gpa: Allocator) void {
        if (self.session) |session| session.deinit();
        self.session = null;
        const phase: tracing.StartupPhase = if (self.plan != null) .approval else .prepare;
        tracing.finishStartup(&self.startup, phase, .{ .failure = .canceled });
        self.plan = null;
        self.document.synced = null;
        self.document.pull_generation = null;
        view.details = "";
        self.results.clear(view);
        view.assist_request = null;
        view.apply_action = null;
        view.document_requests = @splat(null);
        view.format_request = null;
        if (self.preparation) |p| {
            p.worker.join();
            p.arena.deinit();
            gpa.destroy(p);
        }
        self.preparation = null;
    }

    /// Close the selected document without discarding a running server or denial.
    pub fn deselect(self: *Controller, view: *View) void {
        // Reopening a document retries a failed executable lookup or startup.
        // Denials stay in force and an approved running server is reused.
        if (view.status == .failed) {
            self.offered = null;
            view.status = .hidden;
        }
        self.results.clear(view);
        view.definition = null;
        view.assist_request = null;
        view.apply_action = null;
        view.document_requests = @splat(null);
        view.format_request = null;
        view.notice = null;
        view.target = null;
        view.reveal = null;
        const session = self.session orelse return;
        self.document.synced = null;
        session.select(null) catch {
            failed(view, .failed);
        };
    }

    /// Frame inputs borrowed from the workbench.
    pub const Context = requests.Frame;

    /// Advance startup and publish fresh results. Navigation paths borrow storage.
    pub fn beforeFrame(self: *Controller, view: *View, ctx: Context, storage: []u8) ?Navigation {
        view.wake_after_ms = null;
        if (!ctx.allowed) {
            self.reset(view, ctx.gpa);
            return null;
        }
        const runtime = self.runtime orelse return null;
        if (ctx.text == null) return null;
        const server = ctx.server;
        if (server) |s| {
            if (self.offered != s.definition) {
                self.reset(view, ctx.gpa);
                self.offered = s.definition;
                self.begin(view, ctx, runtime, s) catch |err| {
                    const outcome = tracing.failure(err, .unavailable);
                    tracing.finishStartup(&self.startup, .prepare, outcome);
                    failed(view, .unavailable);
                };
            }
        }
        if (server == null) {
            if (self.offered != null) self.reset(view, ctx.gpa);
            return null;
        }
        if (self.preparation) |p| if (self.plan == null and p.done.load(.acquire)) {
            self.finish(view, ctx, runtime, p, server) catch {
                self.stop(view, ctx.gpa);
                failed(view, .unavailable);
            };
        };
        const session = self.session orelse return null;
        if (self.document.synced != ctx.generation) {
            view.notice = null;
            view.target = null;
            view.reveal = null;
            self.document.send(
                &self.results,
                view,
                ctx,
                server.?,
                session,
                self.plan.?.root,
            ) catch {
                self.stop(view, ctx.gpa);
                failed(view, .failed);
                return null;
            };
        }
        var update = session.take();
        defer update.deinit();
        if (update.status == .failed) {
            self.stop(view, ctx.gpa);
            const cause = update.failure orelse error.SessionStopped;
            failed(view, if (cause == error.ExecutableChanged) .changed else .failed);
            return null;
        }
        view.status = if (update.status == .ready) .ready else .starting;
        self.document.schedulePull(view, ctx, session, update.diagnostic_refresh);
        self.results.publish(
            view,
            &update,
            self.document.synced,
            ctx.revision,
            ctx.diagnostics_max_severity,
            ctx.diagnostics_include_warnings,
        );
        const event = update.definition orelse return null;
        if (event.generation != self.document.synced) return null;
        if (!event.references and event.empty and ctx.definition_fallback) {
            if (session.references(event.generation, event.point)) |_| return null else |_| {}
        }
        return self.results.navigate(view, event, self.plan.?.root, storage);
    }

    /// Apply approval intent before submitting requests for the current revision.
    pub fn afterFrame(self: *Controller, view: *View, ctx: Context) void {
        if (!ctx.allowed) {
            self.reset(view, ctx.gpa);
            return;
        }
        const runtime = self.runtime orelse return;
        if (view.intent) |intent| {
            view.intent = null;
            defer ctx.waker.wake();
            view.notice = null;
            switch (intent) {
                .approve, .decline => {
                    if (view.status != .approval) return;
                    const server = ctx.server orelse return;
                    if (self.offered != server.definition or ctx.text == null) return;
                    const plan = self.plan orelse return;
                    const guard = tracing.trace(self.startup).associatePanic();
                    defer guard.restore();
                    tracing.startupEvent(self.startup, .approval);
                    const decision: grants.Decision = if (intent == .approve) .allow else .deny;
                    grants.save(ctx.gpa, ctx.io, runtime.config, plan.key, decision) catch |err| {
                        const outcome = tracing.failure(err, .storage);
                        tracing.finishStartup(&self.startup, .approval, outcome);
                        self.stop(view, ctx.gpa);
                        failed(view, .failed);
                        return;
                    };
                    if (intent == .approve) {
                        self.start(view, ctx, server) catch {
                            self.stop(view, ctx.gpa);
                            failed(view, .failed);
                        };
                    } else {
                        self.stop(view, ctx.gpa);
                        view.status = .denied;
                    }
                },
            }
        }
        self.document.submit(
            &self.results,
            view,
            ctx,
            self.session,
            if (self.plan) |plan| plan.root else null,
        );
    }

    fn begin(
        self: *Controller,
        view: *View,
        ctx: Context,
        runtime: Runtime,
        server: settings.server_registry.Resolved,
    ) !void {
        if (self.preparation != null) return;
        const config: tracing.Config = .{ .logger = ctx.logger, .clock = ctx.trace_clock };
        self.startup = config.start(ctx.io);
        const trace = tracing.trace(self.startup);
        const guard = trace.associatePanic();
        defer guard.restore();
        tracing.startupEvent(self.startup, .prepare);
        const root = ctx.root orelse return error.InvalidRoot;
        const p = try ctx.gpa.create(Preparation);
        errdefer ctx.gpa.destroy(p);
        p.* = .{ .arena = .init(ctx.gpa), .trace = trace };
        errdefer p.arena.deinit();
        p.worker = try std.Thread.spawn(.{}, Preparation.run, .{
            p, ctx.io, ctx.waker, runtime, root, server,
        });
        self.preparation = p;
        view.status = .preparing;
    }

    fn finish(
        self: *Controller,
        view: *View,
        ctx: Context,
        runtime: Runtime,
        p: *Preparation,
        server: ?settings.server_registry.Resolved,
    ) !void {
        const matching = server orelse return;
        const guard = tracing.trace(self.startup).associatePanic();
        defer guard.restore();
        const plan = p.result catch |err| {
            tracing.finishStartup(&self.startup, .prepare, tracing.failure(err, .unavailable));
            return err;
        };
        self.plan = plan;
        tracing.startupEvent(self.startup, .approval);
        const decision = grants.lookup(ctx.gpa, ctx.io, runtime.config, plan.key) catch |err| {
            tracing.finishStartup(&self.startup, .approval, tracing.failure(err, .storage));
            return err;
        };
        switch (decision orelse {
            view.status = .approval;
            view.details = plan.details;
            return;
        }) {
            .allow => try self.start(view, ctx, matching),
            .deny => {
                self.stop(view, ctx.gpa);
                view.status = .denied;
            },
        }
    }

    fn start(
        self: *Controller,
        view: *View,
        ctx: Context,
        server: settings.server_registry.Resolved,
    ) !void {
        tracing.startupEvent(self.startup, .launch);
        const plan = &self.plan.?;
        if (!std.mem.eql(u8, plan.root, ctx.root orelse "")) {
            tracing.finishStartup(&self.startup, .launch, .{ .failure = .invalid_input });
            return error.InvalidRoot;
        }
        self.session = lsp.Session.start(ctx.gpa, ctx.io, ctx.waker, .{
            .argv = plan.argv,
            .executable_digest = plan.candidate.sha256,
            .env = &plan.env,
            .cwd = plan.root,
            .cwd_inode = ctx.root_inode,
            .root_uri = plan.root_uri,
            .configuration = server.configuration,
            .initialization_options = server.initialization_options,
            .settings_key = server.definition.settings_key,
        }, .{ .logger = ctx.logger, .clock = ctx.trace_clock }, &self.startup) catch |err| {
            tracing.finishStartup(&self.startup, .launch, tracing.failure(err, .unavailable));
            return err;
        };
        view.status = .starting;
        view.details = "";
    }

    fn failed(view: *View, notice: View.Notice) void {
        view.status = .failed;
        view.notice = notice;
    }
};
