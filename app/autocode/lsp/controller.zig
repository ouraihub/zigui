//! UI-thread policy for the selected document. The session owns protocol I/O.
const std = @import("std");
const base = @import("zigui_base");
const settings = @import("autocode_settings");
const View = @import("autocode_language_contract").State;
const launch = @import("launch.zig");
const grants = @import("grants.zig");
const uri = @import("uri.zig");
const lsp = @import("session.zig");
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

    fn run(self: *Preparation, io: Io, waker: base.Waker, runtime: Runtime, root: []const u8, server: settings.server_registry.Resolved) void {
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

pub const Navigation = struct { path: []const u8, point: View.Position };

pub const Controller = struct {
    runtime: ?Runtime = null,
    preparation: ?*Preparation = null,
    plan: ?Plan = null,
    session: ?*lsp.Session = null,
    diagnostics: ?lsp.Update.Diagnostics = null,
    assistance: ?lsp.Update.Assistance = null,
    background: [4]?lsp.Update.Assistance = @splat(null),
    unnecessary: [@import("protocol.zig").max_diagnostics]View.Range = undefined,
    diagnostic_lines: [@import("protocol.zig").max_diagnostics]View.Diagnostic = undefined,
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
        if (self.offered) |server| if (std.mem.eql(u8, server.source_id, source)) {
            self.stop(view, gpa);
            view.status = .idle;
            view.notice = null;
        };
    }

    fn stop(self: *Controller, view: *View, gpa: Allocator) void {
        if (self.session) |session| session.deinit();
        self.session = null;
        self.plan = null;
        self.synced = null;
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
        if (self.diagnostics) |*d| d.arena.deinit();
        self.diagnostics = null;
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

    pub fn deselect(self: *Controller, view: *View) void {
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
        allowed: bool,
        root: ?[]const u8,
        root_inode: Io.File.INode,
        server: ?settings.server_registry.Resolved,
        path: ?[]const u8,
        text: ?[]const u8,
        generation: u64,
        revision: ?u64 = null,
    };

    pub fn beforeFrame(self: *Controller, view: *View, ctx: Context, storage: []u8) ?Navigation {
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
                self.begin(view, ctx, runtime, s) catch failed(view, .unavailable);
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
        if (update.diagnostics) |event| if (event.generation == self.synced) {
            self.clearDiagnostics(view);
            self.diagnostics = event;
            update.diagnostics = null;
            if (event.items.len != 0) view.diagnostics = event.items[0].message;
            var count: usize = 0;
            for (event.items, 0..) |item, i| {
                self.diagnostic_lines[i] = .{
                    .line = item.range.start.line,
                    .severity = switch (item.severity) {
                        .@"error" => .@"error",
                        .warning => .warning,
                        .information => .information,
                        .hint => .hint,
                        .unknown => .unknown,
                    },
                };
                if (!item.unnecessary) continue;
                self.unnecessary[count] = .{
                    .start = .{ .line = item.range.start.line, .character = item.range.start.character },
                    .end = .{ .line = item.range.end.line, .character = item.range.end.character },
                };
                count += 1;
            }
            view.unnecessary = self.unnecessary[0..count];
            view.diagnostic_lines = self.diagnostic_lines[0..event.items.len];
        };
        if (update.assistance) |event| if (event.generation == self.synced and
            event.result.request.revision == ctx.revision)
        {
            self.clearAssistance(view);
            self.assistance = event;
            update.assistance = null;
            view.assist_result = event.result;
        };
        for (&update.background, &self.background, 0..) |*incoming, *slot, index| {
            const event = incoming.* orelse continue;
            if (event.generation != self.synced or event.result.request.revision != ctx.revision) continue;
            if (slot.*) |*previous| previous.arena.deinit();
            slot.* = event;
            incoming.* = null;
            if (index < view.document_results.len) view.document_results[index] = event.result else view.format_result = event.result;
        }
        const event = update.definition orelse return null;
        if (event.generation != self.synced) return null;
        const location = event.location orelse {
            view.notice = .no_definition;
            return null;
        };
        const path = uri.relative(self.plan.?.root, location.uri, storage) orelse {
            view.notice = .outside;
            return null;
        };
        return .{ .path = path, .point = .{ .line = location.position.line, .character = location.position.character } };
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
                .prepare => {
                    const server = ctx.server orelse return;
                    self.begin(view, ctx, runtime, server) catch failed(view, .unavailable);
                },
                .approve, .decline => {
                    if (view.status != .approval) return;
                    const plan = self.plan orelse return;
                    grants.save(ctx.gpa, ctx.io, runtime.config, plan.key, if (intent == .approve) .allow else .deny) catch {
                        self.stop(view, ctx.gpa);
                        failed(view, .failed);
                        return;
                    };
                    if (intent == .approve) {
                        self.start(view, ctx, ctx.server orelse return) catch {
                            self.stop(view, ctx.gpa);
                            failed(view, .failed);
                        };
                    } else {
                        self.stop(view, ctx.gpa);
                        view.status = .denied;
                    }
                },
                .stop => {
                    self.stop(view, ctx.gpa);
                    view.status = .idle;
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
                self.send(ctx, server) catch {
                    for ([_]?View.AssistRequest{ foreground, format } ++ document) |item| {
                        if (item) |request| if (ctx.revision == request.revision) self.assistFailed(view, request);
                    }
                    ctx.waker.wake();
                    return;
                };
            }
            for ([_]?View.AssistRequest{ foreground, format } ++ document) |item| {
                const request = item orelse continue;
                if (ctx.revision != request.revision) continue;
                session.assist(ctx.generation, request) catch {
                    self.assistFailed(view, request);
                    ctx.waker.wake();
                };
            }
        };
        const point = view.definition orelse return;
        view.definition = null;
        const session = self.session orelse return;
        const gen = self.synced orelse return;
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
        const root = ctx.root orelse return error.InvalidRoot;
        if (self.preparation != null) return;
        const p = try ctx.gpa.create(Preparation);
        errdefer ctx.gpa.destroy(p);
        p.* = .{ .arena = .init(ctx.gpa) };
        p.worker = try std.Thread.spawn(.{}, Preparation.run, .{ p, ctx.io, ctx.waker, runtime, root, server });
        self.preparation = p;
        view.status = .preparing;
    }

    fn finish(self: *Controller, view: *View, ctx: Context, runtime: Runtime, p: *Preparation, server: ?settings.server_registry.Resolved) !void {
        const matching = server orelse return;
        const plan = try p.result;
        self.plan = plan;
        switch (try grants.lookup(ctx.gpa, ctx.io, runtime.config, plan.key) orelse {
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
        const plan = &self.plan.?;
        if (!std.mem.eql(u8, plan.root, ctx.root orelse return error.InvalidRoot)) return error.InvalidRoot;
        self.session = try lsp.Session.start(ctx.gpa, ctx.io, ctx.waker, .{
            .argv = plan.argv,
            .executable_digest = plan.candidate.sha256,
            .env = &plan.env,
            .cwd = plan.root,
            .cwd_inode = ctx.root_inode,
            .root_uri = plan.root_uri,
            .configuration = server.configuration,
            .initialization_options = server.initialization_options,
            .settings_key = server.definition.settings_key,
        });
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
