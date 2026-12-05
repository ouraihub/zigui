//! UI-thread policy for the selected document. The session owns protocol I/O.
const std = @import("std");
const base = @import("zigui_base");
const settings = @import("autocode_settings");
const View = @import("autocode_language_contract").State;
const launch = @import("launch.zig");
const protocol = @import("protocol.zig");
const grants = @import("grants.zig");
const uri = @import("uri.zig");
const lsp = @import("session.zig");
const tracing = @import("tracing.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;

pub const Position = View.Position;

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

    fn run(self: *Preparation, io: Io, waker: base.Waker, runtime: Runtime, root: []const u8, server: settings.server_registry.Resolved) void {
        const guard = self.trace.associatePanic();
        defer guard.restore();
        self.result = prepare(self.arena.allocator(), io, runtime, root, server);
        self.done.store(true, .release);
        waker.wake();
    }

    fn prepare(a: Allocator, io: Io, runtime: Runtime, root_path: []const u8, server: settings.server_registry.Resolved) !Plan {
        const root_dir = try Dir.openDirAbsolute(io, root_path, .{ .follow_symlinks = false });
        defer root_dir.close(io);
        var path: [Dir.max_path_bytes]u8 = undefined;
        const root = try a.dupe(u8, path[0..try root_dir.realPath(io, &path)]);
        const candidate = try launch.resolve(a, io, runtime.env, runtime.config, runtime.exe, server.path orelse server.definition.command);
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

pub const Navigation = struct {
    targets: []const Target,
    references: bool,
    pub const Target = struct { path: []const u8, point: View.Position };
};

pub const Controller = struct {
    runtime: ?Runtime = null,
    preparation: ?*Preparation = null,
    startup: ?base.log.Span = null,
    plan: ?Plan = null,
    session: ?*lsp.Session = null,
    diagnostics: ?lsp.Update.Diagnostics = null,
    assistance: ?lsp.Update.Assistance = null,
    background: [View.document_count + 1]?lsp.Update.Assistance = @splat(null),
    navigation: [protocol.max_locations]Navigation.Target = undefined,
    pull_generation: ?u64 = null,
    pull_due: u64 = 0,
    unnecessary: [protocol.max_diagnostics]View.Range = undefined,
    diagnostic_lines: [protocol.max_diagnostics]View.Diagnostic = undefined,
    diagnostic_serial: u64 = 0,
    diagnostic_policy: DiagnosticPolicy = .{},
    offered: ?*const settings.server_registry.Definition = null,
    synced: ?u64 = null,

    pub fn reset(self: *Controller, view: *View, gpa: Allocator) void {
        self.stop(view, gpa);
        self.offered = null;
        view.* = .{};
    }

    pub fn revoke(self: *Controller, view: *View, gpa: Allocator, io: Io, source: []const u8) !void {
        const runtime = self.runtime orelse return error.NoConfiguration;
        try grants.revoke(gpa, io, runtime.config, source);
        if (self.offered) |server| if (std.mem.eql(u8, server.source_id, source)) self.reset(view, gpa);
    }

    fn stop(self: *Controller, view: *View, gpa: Allocator) void {
        if (self.session) |session| session.deinit();
        self.session = null;
        tracing.finishStartup(&self.startup, if (self.plan != null) .approval else .prepare, .{ .failure = .canceled });
        self.plan = null;
        self.synced = null;
        self.pull_generation = null;
        view.details = "";
        self.clearDiagnostics(view);
        self.clearEditorResults(view);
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

    fn clearDiagnostics(self: *Controller, view: *View) void {
        view.diagnostics = "";
        view.unnecessary = &.{};
        view.diagnostic_lines = &.{};
        view.diagnostic_publication = null;
        if (self.diagnostics) |*d| d.arena.deinit();
        self.diagnostics = null;
    }

    const DiagnosticPolicy = struct {
        max_severity: settings.editor.DiagnosticSeverity = .all,
        include_warnings: bool = true,

        fn allows(self: DiagnosticPolicy, severity: @FieldType(View.Diagnostic, "severity")) bool {
            if (severity == .warning and !self.include_warnings) return false;
            const minimum: @FieldType(View.Diagnostic, "severity") = switch (self.max_severity) {
                .off => return false,
                .@"error" => .@"error",
                .warning => .warning,
                .info => .information,
                .hint => .hint,
                .all => .unknown,
            };
            return @backingInt(severity) >= @backingInt(minimum);
        }
    };

    fn projectDiagnostics(self: *Controller, view: *View, items: []const protocol.Diagnostic) void {
        var count: usize = 0;
        var unnecessary_count: usize = 0;
        view.diagnostics = "";
        for (items) |item| {
            const severity: @FieldType(View.Diagnostic, "severity") = switch (item.severity) {
                .@"error" => .@"error",
                .warning => .warning,
                .information => .information,
                .hint => .hint,
                .unknown => .unknown,
            };
            if (!self.diagnostic_policy.allows(severity)) continue;
            if (view.diagnostics.len == 0) view.diagnostics = item.message;
            const first_line = item.message[0 .. std.mem.indexOfAny(u8, item.message, "\r\n") orelse item.message.len];
            self.diagnostic_lines[count] = .{
                .line = item.range.start.line,
                .severity = severity,
                .message = protocol.textPrefix(first_line, 192),
            };
            count += 1;
            if (!item.unnecessary) continue;
            self.unnecessary[unnecessary_count] = .{
                .start = .{ .line = item.range.start.line, .character = item.range.start.character },
                .end = .{ .line = item.range.end.line, .character = item.range.end.character },
            };
            unnecessary_count += 1;
        }
        const lines = self.diagnostic_lines[0..count];
        std.mem.sort(View.Diagnostic, lines, {}, struct {
            fn less(_: void, a: View.Diagnostic, b: View.Diagnostic) bool {
                return a.line < b.line or (a.line == b.line and @backingInt(a.severity) > @backingInt(b.severity));
            }
        }.less);
        view.diagnostic_lines = lines;
        view.unnecessary = self.unnecessary[0..unnecessary_count];
    }

    fn clearEditorResults(self: *Controller, view: *View) void {
        self.clearAssistance(view);
        for (&self.background) |*slot| {
            if (slot.*) |*event| event.arena.deinit();
            slot.* = null;
        }
        view.document_results = @splat(null);
        view.format_result = null;
    }

    fn clearAssistance(self: *Controller, view: *View) void {
        view.assist_result = null;
        if (self.assistance) |*event| event.arena.deinit();
        self.assistance = null;
    }

    fn schedulePull(self: *Controller, view: *View, ctx: Context) void {
        if (!ctx.diagnostics_pull or view.status != .ready or self.synced != ctx.generation or self.pull_generation == ctx.generation) return;
        if (ctx.now_ms < self.pull_due) {
            view.wake_after_ms = @intCast(self.pull_due - ctx.now_ms);
            return;
        }
        const session = self.session orelse return;
        self.pull_generation = ctx.generation;
        session.assist(ctx.generation, .{ .kind = .pull, .position = .{}, .token = ctx.generation, .revision = ctx.revision orelse 0 }) catch return;
    }

    pub fn deselect(self: *Controller, view: *View) void {
        // Reopening a document retries a failed executable lookup or startup.
        // Denials stay in force and an approved running server is reused.
        if (view.status == .failed) {
            self.offered = null;
            view.status = .hidden;
        }
        self.clearDiagnostics(view);
        self.clearEditorResults(view);
        view.definition = null;
        view.assist_request = null;
        view.apply_action = null;
        view.document_requests = @splat(null);
        view.format_request = null;
        view.notice = null;
        view.target = null;
        view.reveal = null;
        self.sync(view, null);
    }

    pub const Context = struct {
        gpa: Allocator,
        io: Io,
        waker: base.Waker,
        logger: base.Logger = .disabled,
        trace_clock: ?base.log.MonotonicClock = null,
        format_trace: ?struct { token: u64, parent: base.log.SpanContext } = null,
        allowed: bool,
        root: ?[]const u8,
        root_inode: Io.File.INode,
        server: ?settings.server_registry.Resolved,
        path: ?[]const u8,
        text: ?[]const u8,
        generation: u64,
        revision: ?u64 = null,
        diagnostics_max_severity: settings.editor.DiagnosticSeverity = .all,
        diagnostics_include_warnings: bool = true,
        diagnostics_pull: bool = false,
        diagnostics_pull_ms: u32 = 50,
        now_ms: u64 = 0,
        definition_fallback: bool = false,
    };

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
                    tracing.finishStartup(&self.startup, .prepare, tracing.failure(err, .unavailable));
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
        if (self.synced != ctx.generation) {
            self.clearDiagnostics(view);
            self.clearEditorResults(view);
            view.notice = null;
            view.target = null;
            view.reveal = null;
            self.pull_due = ctx.now_ms +| ctx.diagnostics_pull_ms;
            self.send(ctx, server.?) catch {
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
        if (ctx.diagnostics_pull and update.diagnostic_refresh) {
            self.pull_generation = null;
            self.pull_due = ctx.now_ms +| ctx.diagnostics_pull_ms;
        }
        self.schedulePull(view, ctx);
        const policy: DiagnosticPolicy = .{ .max_severity = ctx.diagnostics_max_severity, .include_warnings = ctx.diagnostics_include_warnings };
        const policy_changed = !std.meta.eql(self.diagnostic_policy, policy);
        self.diagnostic_policy = policy;
        if (update.diagnostics != null and update.diagnostics.?.generation == self.synced) {
            const event = update.diagnostics.?;
            self.clearDiagnostics(view);
            self.diagnostics = event;
            update.diagnostics = null;
            self.diagnostic_serial +%= 1;
            view.diagnostic_publication = .{ .serial = self.diagnostic_serial, .revision = ctx.revision };
            self.projectDiagnostics(view, event.items);
        } else if (policy_changed) {
            if (self.diagnostics) |event| self.projectDiagnostics(view, event.items);
        }
        if (update.assistance) |event| if (event.generation == self.synced and
            event.result.request.revision == ctx.revision)
        {
            self.clearAssistance(view);
            self.assistance = event;
            update.assistance = null;
            view.assist_result = event.result;
        };
        for (update.background[0..self.background.len], &self.background, 0..) |*incoming, *slot, index| {
            const event = incoming.* orelse continue;
            if (event.generation != self.synced or event.result.request.revision != ctx.revision) continue;
            if (slot.*) |*previous| previous.arena.deinit();
            slot.* = event;
            incoming.* = null;
            if (index < view.document_results.len) view.document_results[index] = event.result else view.format_result = event.result;
        }
        const event = update.definition orelse return null;
        if (event.generation != self.synced) return null;
        if (!event.references and event.empty and ctx.definition_fallback) {
            if (session.references(event.generation, event.point)) |_| return null else |_| {}
        }
        const root = self.plan.?.root;
        var scratch: [protocol.max_uri_bytes]u8 = undefined;
        var used: usize = 0;
        var count: usize = 0;
        for (event.locations) |location| {
            const path = uri.relative(root, location.uri, &scratch) orelse continue;
            if (path.len > storage.len - used) continue;
            const point: View.Position = .{ .line = location.position.line, .character = location.position.character };
            for (self.navigation[0..count]) |old| {
                if (std.meta.eql(old.point, point) and std.os.windows.eqlIgnoreCaseWtf8(old.path, path)) break;
            } else {
                @memcpy(storage[used..][0..path.len], path);
                self.navigation[count] = .{ .path = storage[used..][0..path.len], .point = point };
                used += path.len;
                count += 1;
            }
        }
        if (count == 0) {
            view.notice = if (event.locations.len > 0) .outside else .no_definition;
            return null;
        }
        return .{ .targets = self.navigation[0..count], .references = event.references };
    }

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
                    grants.save(ctx.gpa, ctx.io, runtime.config, plan.key, if (intent == .approve) .allow else .deny) catch |err| {
                        tracing.finishStartup(&self.startup, .approval, tracing.failure(err, .storage));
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
        const foreground = view.assist_request;
        const format = view.format_request;
        const document = view.document_requests;
        view.assist_request = null;
        view.format_request = null;
        view.document_requests = @splat(null);
        if (self.session) |session| if (ctx.revision != null and ctx.text != null and view.status == .ready) {
            if (self.synced != ctx.generation) {
                const server = ctx.server orelse return;
                self.clearDiagnostics(view);
                self.clearEditorResults(view);
                self.pull_due = ctx.now_ms +| ctx.diagnostics_pull_ms;
                self.send(ctx, server) catch {
                    for ([_]?View.AssistRequest{ foreground, format } ++ document) |item| {
                        if (item) |request| if (ctx.revision == request.revision) self.assistFailed(view, request);
                    }
                    ctx.waker.wake();
                    return;
                };
                if (ctx.diagnostics_pull) ctx.waker.wake();
            }
            for ([_]?View.AssistRequest{ foreground, format } ++ document) |item| {
                const request = item orelse continue;
                if (ctx.revision != request.revision) continue;
                const parent = if (request.kind == .format) blk: {
                    const pending = ctx.format_trace orelse break :blk null;
                    break :blk if (pending.token == request.token) pending.parent else null;
                } else null;
                session.assistWithParent(ctx.generation, request, parent) catch {
                    self.assistFailed(view, request);
                    ctx.waker.wake();
                };
            }
        };
        const point = view.definition orelse return;
        view.definition = null;
        const session = self.session orelse return;
        const gen = self.synced orelse return;
        if (ctx.generation != gen) return;
        view.notice = null;
        session.definition(gen, .{ .line = point.line, .character = point.character }) catch {
            view.notice = .failed;
        };
        ctx.waker.wake();
    }

    fn assistFailed(self: *Controller, view: *View, request: View.AssistRequest) void {
        const result: View.AssistResult = .{ .request = request };
        if (View.documentIndex(request.kind)) |index| {
            view.document_results[index] = result;
        } else if (request.kind == .format) {
            view.format_result = result;
        } else {
            self.clearAssistance(view);
            view.assist_result = result;
        }
    }

    fn begin(self: *Controller, view: *View, ctx: Context, runtime: Runtime, server: settings.server_registry.Resolved) !void {
        if (self.preparation != null) return;
        self.startup = (tracing.Config{ .logger = ctx.logger, .clock = ctx.trace_clock }).start(ctx.io);
        const trace = tracing.trace(self.startup);
        const guard = trace.associatePanic();
        defer guard.restore();
        tracing.startupEvent(self.startup, .prepare);
        const root = ctx.root orelse return error.InvalidRoot;
        const p = try ctx.gpa.create(Preparation);
        errdefer ctx.gpa.destroy(p);
        p.* = .{ .arena = .init(ctx.gpa), .trace = trace };
        errdefer p.arena.deinit();
        p.worker = try std.Thread.spawn(.{}, Preparation.run, .{ p, ctx.io, ctx.waker, runtime, root, server });
        self.preparation = p;
        view.status = .preparing;
    }

    fn finish(self: *Controller, view: *View, ctx: Context, runtime: Runtime, p: *Preparation, server: ?settings.server_registry.Resolved) !void {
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

    fn start(self: *Controller, view: *View, ctx: Context, server: settings.server_registry.Resolved) !void {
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

    fn send(self: *Controller, ctx: Context, server: settings.server_registry.Resolved) !void {
        const path = ctx.path orelse return;
        const text = ctx.text orelse return;
        const absolute = try Dir.path.join(ctx.gpa, &.{ self.plan.?.root, path });
        defer ctx.gpa.free(absolute);
        const url = try uri.fromPath(ctx.gpa, absolute);
        defer ctx.gpa.free(url);
        try self.session.?.select(.{ .uri = url, .text = text, .language_id = server.language_id, .generation = ctx.generation });
        self.synced = ctx.generation;
    }

    fn sync(self: *Controller, view: *View, doc: ?lsp.Document) void {
        const session = self.session orelse return;
        self.synced = null;
        session.select(doc) catch {
            failed(view, .failed);
        };
    }

    fn failed(view: *View, notice: View.Notice) void {
        view.status = .failed;
        view.notice = notice;
    }
};

test "diagnostic presentation filters severity, warnings and unnecessary ranges" {
    var controller: Controller = .{};
    var view: View = .{};
    const point: protocol.Position = .{ .line = 1, .character = 0 };
    const items = [_]protocol.Diagnostic{
        .{ .range = .{ .start = point, .end = point }, .severity = .warning, .message = "warning", .unnecessary = true },
        .{ .range = .{ .start = point, .end = point }, .severity = .@"error", .message = "error\r\nmore details" },
        .{ .range = .{ .start = point, .end = point }, .severity = .information, .message = "info" },
    };
    controller.projectDiagnostics(&view, &items);
    try std.testing.expectEqualStrings("warning", view.diagnostics);
    try std.testing.expectEqualStrings("error", view.diagnostic_lines[0].message);
    try std.testing.expectEqual(@as(usize, 1), view.unnecessary.len);
    controller.diagnostic_policy = .{ .max_severity = .warning, .include_warnings = false };
    controller.projectDiagnostics(&view, &items);
    try std.testing.expectEqualStrings("error\r\nmore details", view.diagnostics);
    try std.testing.expectEqual(@as(usize, 1), view.diagnostic_lines.len);
    try std.testing.expectEqual(@as(usize, 0), view.unnecessary.len);
    controller.diagnostic_policy.max_severity = .off;
    controller.projectDiagnostics(&view, &items);
    try std.testing.expectEqual(@as(usize, 0), view.diagnostic_lines.len);
}
