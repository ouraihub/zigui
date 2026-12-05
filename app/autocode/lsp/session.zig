//! The UI submits immutable document snapshots and takes owned results. A writer owns
//! protocol ordering; stdout and stderr are drained independently so neither can block writes.
const std = @import("std");
const base = @import("zigui_base");
const proc = @import("zigui_proc");
const rpc = @import("protocol.zig");
const model = @import("model.zig");
const tracing = @import("tracing.zig");
const inbound_io = @import("inbound.zig");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = model.Options;
pub const Document = model.Document;
pub const Position = rpc.Position;
pub const Range = rpc.Range;
pub const Diagnostic = rpc.Diagnostic;
pub const Location = rpc.Location;
pub const Update = model.Update;
pub const Status = model.Status;
pub const Shutdown = enum { graceful, forced };

pub const Session = struct {
    pub const Options = model.Options;
    pub const Document = model.Document;
    pub const Position = rpc.Position;
    pub const Update = model.Update;

    const Request = struct {
        generation: u64,
        id: i64,
        target: Target,
        span: ?base.log.Span = null,

        fn event(self: Request, comptime name: []const u8) void {
            if (self.span) |span| span.event(.debug, name, .{ .kind = self.target.kind() });
        }

        fn finish(self: *Request, outcome: base.log.Outcome) void {
            if (self.span) |*span| span.finish("app.lsp.request.finished", outcome, .{ .kind = self.target.kind() });
            self.span = null;
        }

        fn finishSlot(slot: *?Request, outcome: base.log.Outcome) void {
            if (slot.*) |*req| req.finish(outcome);
            slot.* = null;
        }

        const Target = union(enum) {
            definition: struct { point: rpc.Position, references: bool = false },
            assistance: State.AssistRequest,

            const Kind = enum { definition, references, hover, signature, completion, hints, lenses, colors, format, actions, highlights, linked, folds, symbols, semantic, pull };

            fn kind(self: Target) Kind {
                return switch (self) {
                    .definition => |query| if (query.references) .references else .definition,
                    .assistance => |request| switch (request.kind) {
                        inline else => |tag| @field(Kind, @tagName(tag)),
                    },
                };
            }

            fn position(self: Target) rpc.Position {
                return switch (self) {
                    .definition => |query| query.point,
                    .assistance => |req| .{ .line = req.position.line, .character = req.position.character },
                };
            }

            fn method(self: Target) []const u8 {
                return switch (self) {
                    .definition => |query| if (query.references) "textDocument/references" else "textDocument/definition",
                    .assistance => |req| switch (req.kind) {
                        .hover => "textDocument/hover",
                        .signature => "textDocument/signatureHelp",
                        .completion => "textDocument/completion",
                        .hints => "textDocument/inlayHint",
                        .lenses => "textDocument/codeLens",
                        .colors => "textDocument/documentColor",
                        .format => if (req.end == null) "textDocument/formatting" else "textDocument/rangeFormatting",
                        .actions => "textDocument/codeAction",
                        .highlights => "textDocument/documentHighlight",
                        .linked => "textDocument/linkedEditingRange",
                        .folds => "textDocument/foldingRange",
                        .symbols => "textDocument/documentSymbol",
                        .semantic => "textDocument/semanticTokens/full",
                        .pull => "textDocument/diagnostic",
                    },
                };
            }
        };
    };
    const Writer = struct { pipe: *Io.Writer, scratch: []u8 };
    const Action = union(enum) { stop, reply: rpc.Reply, select: ?model.OwnedDocument, request: Request };
    const initialize_ms = 10_000;
    const shutdown_ms = 500;

    gpa: Allocator,
    io: Io,
    waker: base.Waker,
    launch: model.Launch,
    trace_config: tracing.Config = .{},
    startup: ?base.log.Span = null,
    startup_phase: tracing.StartupPhase = .launch,
    thread: std.Thread = undefined,
    joined: ?Shutdown = null,

    // Shared state only. No pipe I/O or wake callbacks under this lock. The borrowed
    // wire URI points into the worker's open document and is cleared before freeing it.
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    job: ?*proc.Child = null,
    stopping: bool = false,
    shutdown_sent: bool = false,
    shutdown_response: bool = false,
    shutdown_result: Shutdown = .forced,
    sync: ?rpc.Sync = null,
    capabilities: ?std.EnumSet(State.AssistKind) = null,
    legend: @import("document_features.zig").Legend = .{},
    diagnostic_identifier: ?[]const u8 = null,
    references_supported: bool = false,
    pending_select: bool = false,
    next_document: ?model.OwnedDocument = null,
    generation: ?u64 = null,
    wire: ?model.WireDocument = null,
    next_definition: ?Request = null,
    latest_definition: ?i64 = null,
    outstanding: ?Request = null,
    next_assistance: ?Request = null,
    latest_assistance: ?i64 = null,
    outstanding_assistance: ?Request = null,
    next_background: [State.background_count]?Request = @splat(null),
    latest_background: [State.background_count]?i64 = @splat(null),
    outstanding_background: [State.background_count]?Request = @splat(null),
    next_id: i64 = rpc.first_request_id,
    replies: [8]rpc.Reply = undefined,
    reply_head: usize = 0,
    reply_count: usize = 0,
    update: model.Update = .{},

    /// Startup and all subprocess I/O run on workers. Options are borrowed only for this
    /// call. The allocator must be thread-safe; keep the I/O backend and waker alive until deinit.
    /// On success the worker takes the startup span; on error the caller still owns it.
    pub fn start(gpa: Allocator, io: Io, waker: base.Waker, options: model.Options, trace_config: tracing.Config, startup: *?base.log.Span) !*Session {
        if (comptime @import("builtin").os.tag != .windows) return error.UnsupportedPlatform;
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .waker = waker,
            .launch = try model.Launch.init(gpa, options),
            .trace_config = trace_config,
            .startup = startup.*,
        };
        errdefer self.launch.arena.deinit();
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
        startup.* = null;
        return self;
    }

    /// Each generation identifies an immutable snapshot. Only the latest selection is queued.
    pub fn select(self: *Session, document: ?model.Document) !void {
        var owned = if (document) |doc| try model.OwnedDocument.init(self.gpa, doc) else null;
        defer if (owned) |*doc| doc.arena.deinit();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.requireRunning();
        const generation = if (document) |doc| doc.generation else null;
        if (generation == self.generation) return;
        std.mem.swap(?model.OwnedDocument, &owned, &self.next_document);
        self.generation = generation;
        self.pending_select = true;
        self.invalidateDefinition();
        self.invalidateAssistance();
        for (&self.next_background) |*slot| Request.finishSlot(slot, .{ .failure = .canceled });
        self.latest_background = @splat(null);
        for (&self.update.background) |*slot| {
            if (slot.*) |*event| event.arena.deinit();
            slot.* = null;
        }
        if (self.update.diagnostics) |*event| event.arena.deinit();
        self.update.diagnostics = null;
        self.changed.broadcast(self.io);
    }

    pub fn definition(self: *Session, generation: u64, position: rpc.Position) !void {
        try self.queueRequest(generation, .{ .definition = .{ .point = position } }, null);
    }

    pub fn references(self: *Session, generation: u64, position: rpc.Position) !void {
        try self.queueRequest(generation, .{ .definition = .{ .point = position, .references = true } }, null);
    }

    /// Assistance kinds share one latest-result slot, independent of definition.
    pub fn assist(self: *Session, generation: u64, request: State.AssistRequest) !void {
        try self.assistWithParent(generation, request, null);
    }

    pub fn assistWithParent(self: *Session, generation: u64, request: State.AssistRequest, parent: ?base.log.SpanContext) !void {
        try self.queueRequest(generation, .{ .assistance = request }, parent);
    }

    fn queueRequest(self: *Session, generation: u64, target: Request.Target, parent: ?base.log.SpanContext) !void {
        var req: Request = .{ .generation = generation, .id = undefined, .target = target, .span = if (parent) |context| self.trace_config.child(context) else self.trace_config.start(self.io) };
        const guard = tracing.trace(req.span).associatePanic();
        defer guard.restore();
        req.event("app.lsp.request.submit");
        self.enqueue(&req) catch |err| {
            req.finish(tracing.failure(err, .unavailable));
            return err;
        };
    }

    fn enqueue(self: *Session, req: *Request) !void {
        const target = req.target;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.requireRunning();
        if (self.generation != req.generation) return error.StaleDocument;
        if (target == .assistance) if (self.capabilities) |caps| {
            if (!caps.contains(target.assistance.kind)) return error.UnsupportedRequest;
        };
        if (target == .definition and target.definition.references and !self.references_supported) return error.UnsupportedRequest;
        // LSP integers are signed 32-bit; never wrap a live request ID.
        const position = target.position();
        if (position.line > std.math.maxInt(i32) or position.character > std.math.maxInt(i32)) return error.InvalidPosition;
        if (self.next_id > std.math.maxInt(i32)) return error.RequestLimit;
        req.id = self.next_id;
        switch (target) {
            .definition => {
                self.invalidateDefinition();
                self.latest_definition = req.id;
                self.next_definition = req.*;
            },
            .assistance => |query| if (State.backgroundIndex(query.kind)) |i| {
                Request.finishSlot(&self.next_background[i], .{ .failure = .canceled });
                self.latest_background[i] = req.id;
                self.next_background[i] = req.*;
                if (self.update.background[i]) |*event| event.arena.deinit();
                self.update.background[i] = null;
            } else {
                self.invalidateAssistance();
                self.latest_assistance = req.id;
                self.next_assistance = req.*;
            },
        }
        self.next_id += 1;
        self.changed.broadcast(self.io);
    }

    fn invalidateDefinition(self: *Session) void {
        self.latest_definition = null;
        Request.finishSlot(&self.next_definition, .{ .failure = .canceled });
        if (self.update.definition) |*event| event.arena.deinit();
        self.update.definition = null;
    }

    fn invalidateAssistance(self: *Session) void {
        self.latest_assistance = null;
        Request.finishSlot(&self.next_assistance, .{ .failure = .canceled });
        if (self.update.assistance) |*event| event.arena.deinit();
        self.update.assistance = null;
    }

    fn finishRequestsLocked(self: *Session, outcome: base.log.Outcome) void {
        Request.finishSlot(&self.next_definition, outcome);
        Request.finishSlot(&self.next_assistance, outcome);
        for (&self.next_background) |*slot| Request.finishSlot(slot, outcome);
        self.finishOutstandingLocked(&self.outstanding, self.latest_definition, outcome);
        self.finishOutstandingLocked(&self.outstanding_assistance, self.latest_assistance, outcome);
        for (&self.outstanding_background, self.latest_background) |*slot, latest| self.finishOutstandingLocked(slot, latest, outcome);
    }

    fn finishOutstandingLocked(self: *Session, slot: *?Request, latest: ?i64, outcome: base.log.Outcome) void {
        const req = slot.* orelse return;
        Request.finishSlot(slot, if (self.isCurrent(req, latest)) outcome else .{ .failure = .canceled });
    }

    fn isCurrent(self: *Session, req: Request, latest: ?i64) bool {
        return latest == req.id and self.generation == req.generation;
    }

    fn requireRunning(self: *Session) !void {
        if (self.stopping or self.update.status == .failed) return error.SessionStopped;
    }

    /// Moves the latest results into the returned value. The caller owns `Update.deinit()`.
    pub fn take(self: *Session) model.Update {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const update = self.update;
        self.update.diagnostics = null;
        self.update.diagnostic_refresh = false;
        self.update.definition = null;
        self.update.assistance = null;
        self.update.background = @splat(null);
        return update;
    }

    /// Attempt shutdown/exit, then end the process job and join the workers. Owner thread only.
    pub fn shutdown(self: *Session) Shutdown {
        if (self.joined) |result| return result;
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        tracing.finishStartup(&self.startup, self.startup_phase, .{ .failure = .canceled });
        self.finishRequestsLocked(.{ .failure = .canceled });
        self.changed.broadcast(self.io);
        const deadline = timeout(self.io, shutdown_ms);
        // The owner may terminate the job while stdin is blocked or the server ignores
        // shutdown. All handle lifetime transitions are protected by this same lock.
        while (self.job != null) {
            self.changed.waitTimeout(self.io, &self.mutex, deadline) catch {
                if (self.job) |child| child.terminate();
                break;
            };
        }
        self.mutex.unlock(self.io);
        self.thread.join();
        self.joined = self.shutdown_result;
        return self.shutdown_result;
    }

    pub fn deinit(self: *Session) void {
        _ = self.shutdown();
        if (self.next_document) |*doc| doc.arena.deinit();
        while (self.popReply()) |item| {
            var reply = item;
            reply.arena.deinit();
        }
        self.update.deinit();
        self.launch.arena.deinit();
        self.gpa.destroy(self);
    }

    fn timeout(io: Io, ms: i64) Io.Timeout {
        return .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) }) };
    }

    fn fail(self: *Session, err: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        const report = self.failLocked(err);
        self.mutex.unlock(self.io);
        if (report) self.waker.wake();
    }

    fn failLocked(self: *Session, err: anyerror) bool {
        if (self.stopping or self.update.status == .failed) return false;
        const outcome = tracing.failure(err, .unavailable);
        tracing.finishStartup(&self.startup, self.startup_phase, outcome);
        self.finishRequestsLocked(outcome);
        self.update.deinit();
        self.update = .{ .status = .failed, .failure = err };
        if (self.job) |child| child.terminate();
        self.changed.broadcast(self.io);
        return true;
    }

    fn worker(self: *Session) void {
        self.run() catch |err| self.fail(err);
    }

    fn spawn(self: *Session, child: *proc.Child, options: model.Options) !void {
        const pin = if (options.executable_digest) |digest| blk: {
            if (options.argv.len == 0) return error.InvalidArgument;
            break :blk try @import("launch.zig").verified(
                self.gpa,
                self.io,
                options.argv[0],
                digest,
            );
        } else null;
        defer if (pin) |file| file.close(self.io);
        const cwd_pin = if (options.cwd_inode) |inode| blk: {
            const cwd = options.cwd orelse return error.InvalidRoot;
            const dir = try Io.Dir.openDirAbsolute(self.io, cwd, .{ .follow_symlinks = false });
            errdefer dir.close(self.io);
            const stat = try dir.stat(self.io);
            var path: [Io.Dir.max_path_bytes]u8 = undefined;
            if (stat.kind != .directory or stat.inode != inode or
                !std.mem.eql(u8, cwd, path[0..try dir.realPath(self.io, &path)])) return error.InvalidRoot;
            break :blk dir;
        } else null;
        defer if (cwd_pin) |dir| dir.close(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.SessionStopped;
        child.* = try proc.Child.spawn(self.gpa, .{
            .argv = options.argv,
            .env = options.env,
            .cwd = options.cwd,
        });
        self.job = child;
    }

    fn run(self: *Session) !void {
        const options = self.launch.options;
        const startup_trace = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk tracing.trace(self.startup);
        };
        var child: proc.Child = undefined;
        {
            const guard = startup_trace.associatePanic();
            defer guard.restore();
            try self.spawn(&child, options);
        }
        defer child.deinit();
        var stdout: ?std.Thread = null;
        var stderr: ?std.Thread = null;
        var timer: ?std.Thread = null;
        defer {
            self.mutex.lockUncancelable(self.io);
            child.terminate();
            self.job = null;
            self.changed.broadcast(self.io);
            self.mutex.unlock(self.io);
            if (stdout) |thread| thread.join();
            if (stderr) |thread| thread.join();
            if (timer) |thread| thread.join();
            _ = child.waitTimeout(shutdown_ms) catch null;
        }
        stderr = try std.Thread.spawn(.{}, inbound_io.drainStderr, .{ self.io, child.stderrFile() });
        self.mutex.lockUncancelable(self.io);
        self.startup_phase = .initialize;
        tracing.startupEvent(self.startup, .initialize);
        self.mutex.unlock(self.io);
        stdout = try std.Thread.spawn(.{}, readStdout, .{ self, child.stdoutFile() });
        timer = try std.Thread.spawn(.{}, watchChild, .{ self, &child });
        var buffer: [8192]u8 = undefined;
        var pipe = child.stdinFile().?.writerStreaming(self.io, &buffer);
        const scratch = try self.gpa.alloc(u8, rpc.max_frame_bytes);
        defer self.gpa.free(scratch);
        const tx: Writer = .{ .pipe = &pipe.interface, .scratch = scratch };
        const sync = blk: {
            const guard = startup_trace.associatePanic();
            defer guard.restore();
            break :blk (self.initialize(tx, options) catch |err| {
                self.fail(err);
                return;
            }) orelse return;
        };
        self.dispatch(tx, options, sync) catch |err| {
            self.fail(err);
            return;
        };
        if (self.tryShutdown(tx)) {
            child.closeStdin();
            if ((child.waitTimeout(shutdown_ms) catch null) == 0) self.shutdown_result = .graceful;
        }
    }

    fn watchChild(self: *Session, child: *const proc.Child) void {
        const deadline = timeout(self.io, initialize_ms);
        self.mutex.lockUncancelable(self.io);
        var report = false;
        while (!self.stopping and self.update.status == .starting) {
            self.changed.waitTimeout(self.io, &self.mutex, deadline) catch {
                report = self.update.status == .starting and self.failLocked(error.InitializeTimeout);
                break;
            };
        }
        const watch_exit = !self.stopping and self.update.status == .ready;
        self.mutex.unlock(self.io);
        if (report) self.waker.wake();
        if (watch_exit) {
            _ = child.wait() catch |err| return self.fail(err);
            self.fail(error.ServerDisconnected);
        }
    }

    fn initialize(self: *Session, tx: Writer, options: model.Options) !?rpc.Sync {
        try rpc.initialize(tx.pipe, tx.scratch, options.root_uri, options.initialization_options);
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.stopping and self.update.status != .failed and self.sync == null and self.reply_count == 0)
                self.changed.waitUncancelable(self.io, &self.mutex);
            const running = !self.stopping and self.update.status != .failed;
            const queued = if (running and self.sync == null) self.popReply() else null;
            const sync = if (running) self.sync else null;
            self.mutex.unlock(self.io);
            if (queued) |item| {
                var reply = item;
                defer reply.arena.deinit();
                try reply.send(tx.pipe, tx.scratch, options.configuration, options.settings_key);
                continue;
            }
            if (sync == null) return null;
            try rpc.notify(tx.pipe, tx.scratch, "initialized", struct {}{});
            self.mutex.lockUncancelable(self.io);
            const ready = !self.stopping and self.update.status != .failed;
            if (ready) {
                self.update.status = .ready;
                tracing.finishStartup(&self.startup, .initialize, .success);
                self.changed.broadcast(self.io);
            }
            self.mutex.unlock(self.io);
            if (!ready) return null;
            self.waker.wake();
            return sync;
        }
    }

    fn dispatch(self: *Session, tx: Writer, options: model.Options, sync: rpc.Sync) !void {
        var active: ?model.OwnedDocument = null;
        defer {
            self.setWire(null);
            if (active) |*doc| doc.arena.deinit();
        }
        var version: i32 = 0;
        // ponytail: after 64 distinct URIs, drop ambiguous unversioned reports for new
        // URIs too rather than forgetting a URI and treating a late report as fresh.
        var history_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer history_arena.deinit();
        var opened: std.StringHashMapUnmanaged(void) = .empty;
        while (true) {
            const action = self.nextAction();
            switch (action) {
                .stop => break,
                .reply => |item| {
                    var reply = item;
                    defer reply.arena.deinit();
                    try reply.send(tx.pipe, tx.scratch, options.configuration, options.settings_key);
                },
                .select => |item| {
                    var incoming = item;
                    defer if (incoming) |*doc| doc.arena.deinit();
                    try self.cancelObsolete(tx);
                    self.setWire(null);
                    const replace = sync == .full and active != null and incoming != null and
                        std.mem.eql(u8, active.?.view.uri, incoming.?.view.uri) and
                        std.mem.eql(u8, active.?.view.language_id, incoming.?.view.language_id);
                    if (!replace) if (active) |doc| try rpc.closeDocument(tx.pipe, tx.scratch, doc.view.uri);
                    std.mem.swap(?model.OwnedDocument, &incoming, &active);
                    if (active) |doc| {
                        if (version == std.math.maxInt(i32)) return error.DocumentVersionLimit;
                        version += 1;
                        const view = doc.view;
                        const first = opened.count() < 64 and !opened.contains(view.uri);
                        if (first) {
                            const a = history_arena.allocator();
                            try opened.put(a, try a.dupe(u8, view.uri), {});
                        }
                        self.setWire(.{ .generation = view.generation, .uri = view.uri, .version = version, .unversioned = first });
                        try rpc.publishDocument(tx.pipe, tx.scratch, replace, view.uri, view.language_id, version, view.text);
                    }
                },
                .request => |request| {
                    var req = request;
                    self.cancelObsolete(tx) catch |err| {
                        req.finish(tracing.failure(err, .unavailable));
                        return err;
                    };
                    const doc = active orelse {
                        req.finish(.{ .failure = .canceled });
                        continue;
                    };
                    if (doc.view.generation != req.generation) {
                        req.finish(.{ .failure = .canceled });
                        continue;
                    }
                    try self.sendRequest(tx, doc.view.uri, req);
                },
            }
        }
    }

    fn sendRequest(self: *Session, tx: Writer, uri: []const u8, request: Request) !void {
        var req = request;
        const guard = tracing.trace(req.span).associatePanic();
        defer guard.restore();
        self.mutex.lockUncancelable(self.io);
        const index = if (req.target == .assistance) State.backgroundIndex(req.target.assistance.kind) else null;
        const latest = if (index) |i| self.latest_background[i] else if (req.target == .assistance) self.latest_assistance else self.latest_definition;
        const outstanding = if (index) |i| &self.outstanding_background[i] else if (req.target == .assistance) &self.outstanding_assistance else &self.outstanding;
        if (self.stopping or !self.isCurrent(req, latest)) {
            req.finish(.{ .failure = .canceled });
            self.mutex.unlock(self.io);
            return;
        }
        if (self.update.failure) |err| {
            req.finish(tracing.failure(err, .unavailable));
            self.mutex.unlock(self.io);
            return;
        }
        req.event("app.lsp.request.dispatch");
        outstanding.* = req;
        self.mutex.unlock(self.io);
        // The outstanding slot owns the span, including if writing the request fails.
        try self.writeRequest(tx, uri, req);
    }

    fn writeRequest(self: *Session, tx: Writer, uri: []const u8, req: Request) !void {
        const document = .{ .uri = uri };
        const method = req.target.method();
        if (req.target == .assistance) {
            const query = req.target.assistance;
            const span: State.Range = .{ .start = query.position, .end = query.end orelse query.position };
            const opts = .{ .tabSize = query.tab_size, .insertSpaces = query.insert_spaces };
            switch (query.kind) {
                .hints => return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document, .range = span }),
                .lenses, .colors, .folds, .symbols, .semantic => return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document }),
                .pull => {
                    const identifier = self.diagnostic_identifier;
                    if (identifier) |name| return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document, .identifier = name });
                    return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document });
                },
                .format => if (query.end != null) {
                    return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document, .range = span, .options = opts });
                } else return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document, .options = opts }),
                .actions => return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document, .range = span, .context = .{ .diagnostics = [0]rpc.Value{} } }),
                else => {},
            }
        }
        if (req.target == .definition and req.target.definition.references)
            return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document, .position = req.target.position(), .context = .{ .includeDeclaration = false } });
        try rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document, .position = req.target.position() });
    }

    fn cancelObsolete(self: *Session, tx: Writer) !void {
        self.mutex.lockUncancelable(self.io);
        const definition_id = takeObsolete(&self.outstanding, self.latest_definition);
        const assistance_id = takeObsolete(&self.outstanding_assistance, self.latest_assistance);
        var cancelled: [State.background_count]?i64 = undefined;
        for (&self.outstanding_background, self.latest_background, &cancelled) |*slot, latest, *id| id.* = takeObsolete(slot, latest);
        self.mutex.unlock(self.io);
        for ([_]?i64{ definition_id, assistance_id } ++ cancelled) |obsolete| if (obsolete) |id|
            try rpc.notify(tx.pipe, tx.scratch, "$/cancelRequest", .{ .id = id });
    }

    fn takeObsolete(outstanding: *?Request, latest: ?i64) ?i64 {
        const req = outstanding.* orelse return null;
        if (req.id == latest) return null;
        Request.finishSlot(outstanding, .{ .failure = .canceled });
        return req.id;
    }

    fn setWire(self: *Session, wire: ?model.WireDocument) void {
        self.mutex.lockUncancelable(self.io);
        self.wire = wire;
        self.mutex.unlock(self.io);
    }

    fn popReply(self: *Session) ?rpc.Reply {
        if (self.reply_count == 0) return null;
        const reply = self.replies[self.reply_head];
        self.reply_head = (self.reply_head + 1) % self.replies.len;
        self.reply_count -= 1;
        return reply;
    }

    fn nextAction(self: *Session) Action {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.stopping or self.update.status == .failed) return .stop;
            if (self.popReply()) |reply| return .{ .reply = reply };
            if (self.pending_select) {
                const doc = self.next_document;
                self.pending_select = false;
                self.next_document = null;
                return .{ .select = doc };
            }
            if (self.next_definition) |request| {
                self.next_definition = null;
                return .{ .request = request };
            }
            if (self.next_assistance) |request| {
                self.next_assistance = null;
                return .{ .request = request };
            }
            for (&self.next_background) |*slot| if (slot.*) |request| {
                slot.* = null;
                return .{ .request = request };
            };
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }

    fn tryShutdown(self: *Session, tx: Writer) bool {
        self.mutex.lockUncancelable(self.io);
        const graceful = self.stopping and self.update.status == .ready;
        self.shutdown_sent = graceful;
        self.mutex.unlock(self.io);
        if (!graceful) return false;
        const deadline = timeout(self.io, shutdown_ms);
        rpc.write(tx.pipe, tx.scratch, .{ .jsonrpc = "2.0", .id = rpc.shutdown_id, .method = "shutdown" }) catch return false;
        self.mutex.lockUncancelable(self.io);
        while (!self.shutdown_response) self.changed.waitTimeout(self.io, &self.mutex, deadline) catch break;
        const responded = self.shutdown_response;
        self.mutex.unlock(self.io);
        if (!responded) return false;
        rpc.write(tx.pipe, tx.scratch, .{ .jsonrpc = "2.0", .method = "exit" }) catch return false;
        return true;
    }

    fn readStdout(self: *Session, file: Io.File) void {
        self.receiveFrames(file) catch |err| self.fail(err);
    }

    fn receiveFrames(self: *Session, file: Io.File) !void {
        var buffer: [8192]u8 = undefined;
        var reader = file.readerStreaming(self.io, &buffer);
        var inbound = try inbound_io.Inbound.init(self.gpa, &reader.interface);
        defer inbound.deinit(self.gpa);
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const msg = try inbound.next(arena.allocator());
            self.mutex.lockUncancelable(self.io);
            const wake = self.receiveLocked(msg);
            self.mutex.unlock(self.io);
            if (try wake) self.waker.wake();
        }
    }

    fn receiveLocked(self: *Session, msg: rpc.Value) !bool {
        const id = rpc.get(msg, "id");
        const result = rpc.get(msg, "result");
        const rpc_error = rpc.get(msg, "error");
        if (self.stopping) {
            if (self.shutdown_sent and rpc.integer(id) == rpc.shutdown_id and rpc.get(msg, "method") == null and
                result != null and result.? == .null and rpc_error == null)
            {
                self.shutdown_response = true;
                self.changed.broadcast(self.io);
            }
            return false;
        }
        if (self.update.status == .failed) return false;
        const params = rpc.get(msg, "params");
        if (rpc.get(msg, "method")) |field| {
            const method = rpc.string(field) orelse return error.InvalidJsonRpc;
            if (id) |request_id| {
                if (self.reply_count == self.replies.len) return error.ServerRequestQueueFull;
                const reply = try rpc.Reply.init(self.gpa, request_id, method, params);
                self.replies[(self.reply_head + self.reply_count) % self.replies.len] = reply;
                self.reply_count += 1;
                self.changed.broadcast(self.io);
                if (reply.acknowledged) {
                    self.update.diagnostic_refresh = true;
                    return true;
                }
                return false;
            }
            if (!std.mem.eql(u8, method, "textDocument/publishDiagnostics")) return false;
            const wire = self.wire orelse return false;
            const payload = params orelse return false;
            const uri = rpc.string(rpc.get(payload, "uri")) orelse return false;
            if (!wire.accepts(uri, rpc.get(payload, "version"), self.generation)) return false;
            const list = rpc.get(payload, "diagnostics") orelse return false;
            if (list != .array) return false;
            const event = try model.copyDiagnostics(self.gpa, wire.generation, list.array.items);
            if (self.update.diagnostics) |*old| old.arena.deinit();
            self.update.diagnostics = event;
            return true;
        }
        const response_id = rpc.integer(id) orelse return false;
        if (response_id == rpc.initialize_id) {
            const guard = tracing.trace(self.startup).associatePanic();
            defer guard.restore();
            if (self.sync != null) return false;
            if (rpc_error != null) return error.InitializeRejected;
            self.sync = try rpc.syncKind(result orelse return error.InvalidInitializeResult);
            self.capabilities = @import("document_assistance.zig").capabilities(result.?);
            const caps = rpc.get(result.?, "capabilities").?;
            if (rpc.get(caps, "semanticTokensProvider")) |provider| self.legend = .init(provider);
            if (self.legend.len == 0) self.capabilities.?.remove(.semantic);
            if (rpc.get(caps, "diagnosticProvider")) |provider| {
                if (rpc.string(rpc.get(provider, "identifier"))) |name| {
                    if (name.len > 256 or std.mem.indexOfScalar(u8, name, 0) != null) {
                        self.capabilities.?.remove(.pull);
                    } else self.diagnostic_identifier = try self.launch.arena.allocator().dupe(u8, name);
                }
            }
            if (rpc.get(caps, "referencesProvider")) |v| self.references_supported = v == .object or (v == .bool and v.bool);
            self.changed.broadcast(self.io);
            return false;
        }
        const payload: rpc.Value = if (rpc_error != null) .null else result orelse .null;
        if (self.outstanding) |request| {
            var req = request;
            if (response_id == req.id) {
                self.outstanding = null;
                const guard = tracing.trace(req.span).associatePanic();
                defer guard.restore();
                var outcome = self.response(&req, self.latest_definition, rpc_error, result);
                defer req.finish(outcome);
                if (!self.isCurrent(req, self.latest_definition)) return false;
                const query = req.target.definition;
                const event = model.copyDefinition(self.gpa, req.generation, query.point, query.references, rpc_error == null and result != null, payload) catch |err| {
                    outcome = tracing.failure(err, .unavailable);
                    return err;
                };
                if (self.update.definition) |*old| old.arena.deinit();
                self.update.definition = event;
                return true;
            }
        }
        for (&self.outstanding_background, self.latest_background, &self.update.background) |*slot, latest, *output| {
            var req = slot.* orelse continue;
            if (response_id != req.id) continue;
            slot.* = null;
            const guard = tracing.trace(req.span).associatePanic();
            defer guard.restore();
            var outcome = self.response(&req, latest, rpc_error, result);
            defer req.finish(outcome);
            if (!self.isCurrent(req, latest)) return false;
            if (req.target.assistance.kind == .pull) {
                if (outcome != .success) return false;
                const kind = rpc.string(rpc.get(payload, "kind")) orelse {
                    outcome = .{ .failure = .invalid_input };
                    return false;
                };
                if (std.mem.eql(u8, kind, "unchanged")) return false;
                const items = rpc.get(payload, "items") orelse .null;
                if (!std.mem.eql(u8, kind, "full") or items != .array) {
                    outcome = .{ .failure = .invalid_input };
                    return false;
                }
                const event = model.copyDiagnostics(self.gpa, req.generation, items.array.items) catch |err| {
                    outcome = tracing.failure(err, .unavailable);
                    return err;
                };
                if (self.update.diagnostics) |*old| old.arena.deinit();
                self.update.diagnostics = event;
                return true;
            }
            const event = model.copyAssistance(self.gpa, req.generation, req.target.assistance, payload, &self.legend) catch |err| {
                outcome = tracing.failure(err, .unavailable);
                return err;
            };
            if (output.*) |*old| old.arena.deinit();
            output.* = event;
            return true;
        }
        var req = self.outstanding_assistance orelse return false;
        if (response_id != req.id) return false;
        self.outstanding_assistance = null;
        const guard = tracing.trace(req.span).associatePanic();
        defer guard.restore();
        var outcome = self.response(&req, self.latest_assistance, rpc_error, result);
        defer req.finish(outcome);
        if (!self.isCurrent(req, self.latest_assistance)) return false;
        var event = model.copyAssistance(self.gpa, req.generation, req.target.assistance, payload, &self.legend) catch |err| {
            outcome = tracing.failure(err, .unavailable);
            return err;
        };
        errdefer event.arena.deinit();
        if (req.target.assistance.kind == .actions) {
            const wire = self.wire;
            const actions = event.arena.allocator().alloc(State.CodeAction, event.result.actions.len) catch |err| {
                outcome = tracing.failure(err, .unavailable);
                return err;
            };
            var count: usize = 0;
            for (event.result.actions) |action| {
                const document = wire orelse break;
                if (document.generation != req.generation or !model.sameDocumentUri(action.uri, document.uri)) continue;
                actions[count] = action;
                count += 1;
            }
            event.result.actions = actions[0..count];
        }
        if (self.update.assistance) |*old| old.arena.deinit();
        self.update.assistance = event;
        return true;
    }

    fn response(self: *Session, req: *const Request, latest: ?i64, rpc_error: ?rpc.Value, result: ?rpc.Value) base.log.Outcome {
        req.event("app.lsp.request.response");
        if (!self.isCurrent(req.*, latest)) return .{ .failure = .canceled };
        return tracing.responseOutcome(rpc_error, result != null);
    }
};

test "definition drops superseded results" {
    try @import("session_test.zig").definitionFreshness(Session, Session.receiveLocked);
}

test "assistance transport is independent of definition and drops stale results" {
    try @import("session_test.zig").assistanceFreshness(Session, Session.nextAction, Session.sendRequest, Session.cancelObsolete, Session.receiveLocked);
}

test "assistance releases unread results on replacement and deselection" {
    try @import("session_test.zig").assistanceOwnership(Session, Session.receiveLocked);
}

test "document pulls ignore stale generations and related documents" {
    try @import("session_test.zig").pullFreshness(Session, Session.receiveLocked);
}

test "LSP tracing gives each request one private terminal record" {
    const t = std.testing;
    const io = t.io;
    var sink: base.MemorySink = .init(t.allocator, io);
    defer sink.deinit();
    var session: Session = .{
        .gpa = t.allocator,
        .io = io,
        .waker = undefined,
        .launch = undefined,
        .generation = 1,
        .trace_config = .{ .logger = .init(sink.sink(), base.log.ioClock(&io), .debug), .clock = base.log.ioMonotonicClock(&io) },
    };
    defer session.update.deinit();
    const path = "file:///private-source.zig";
    var scratch: [512]u8 = undefined;
    var output: [2048]u8 = undefined;
    var writer: Io.Writer = .fixed(&output);
    const tx: Session.Writer = .{ .pipe = &writer, .scratch = &scratch };
    var parsed: std.heap.ArenaAllocator = .init(t.allocator);
    defer parsed.deinit();
    const a = parsed.allocator();
    const success = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":3,"result":{"uri":"file:///private-source.zig","range":{"start":{"line":14,"character":16},"end":{"line":14,"character":16}}}}
    , a);
    const canceled = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":4,"error":{"code":-32800,"message":"private-server-message"}}
    , a);
    const rejected = try rpc.envelope(
        \\{"jsonrpc":"2.0","id":5,"error":{"code":-32601,"message":"private-server-message"}}
    , a);
    for ([_]rpc.Value{ success, canceled, rejected }) |response| {
        try session.definition(1, .{ .line = 10, .character = 20 });
        try session.sendRequest(tx, path, session.nextAction().request);
        try t.expect(try session.receiveLocked(response));
        try t.expect(!try session.receiveLocked(response));
    }
    // Superseded in the queue, then a failure of the session before the replacement can send.
    try session.definition(1, .{ .line = 0, .character = 0 });
    try session.definition(1, .{ .line = 0, .character = 0 });
    session.startup = session.trace_config.start(io);
    session.startup_phase = .initialize;
    tracing.startupEvent(session.startup, .prepare);
    tracing.startupEvent(session.startup, .initialize);
    try t.expect(session.failLocked(error.InitializeTimeout));
    try t.expect(!session.failLocked(error.ServerDisconnected));

    const Expected = struct { outcome: []const u8, level: []const u8, code: ?[]const u8 = null, events: usize = 0 };
    const expected = [_]Expected{
        .{ .outcome = "ok", .level = "info", .events = 2 },
        .{ .outcome = "canceled", .level = "info", .code = "E0001", .events = 2 },
        .{ .outcome = "failed", .level = "err", .code = "E0010", .events = 2 },
        .{ .outcome = "canceled", .level = "info", .code = "E0001" },
        .{ .outcome = "timeout", .level = "err", .code = "E0002" },
        .{ .outcome = "timeout", .level = "err", .code = "E0002", .events = 1 },
    };
    var traces: [expected.len][]const u8 = undefined;
    var terminal: [expected.len]bool = @splat(false);
    var events: [expected.len]usize = @splat(0);
    var count: usize = 0;
    for (sink.lines.items) |line| {
        const log = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const trace_id = rpc.string(rpc.get(log, "trace")).?;
        try t.expect(!std.mem.eql(u8, trace_id, "0000000000000000"));
        const event = rpc.string(rpc.get(log, "event")).?;
        const start = std.mem.eql(u8, event, "app.lsp.request.submit") or
            std.mem.eql(u8, rpc.string(rpc.get(log, "phase")) orelse "", "prepare");
        if (start) {
            for (traces[0..count]) |other| try t.expect(!std.mem.eql(u8, other, trace_id));
            try t.expect(count < expected.len);
            traces[count] = trace_id;
            count += 1;
        }
        const index = for (traces[0..count], 0..) |id, i| {
            if (std.mem.eql(u8, id, trace_id)) break i;
        } else return error.UncorrelatedLogRecord;
        try t.expect(!terminal[index]);
        if (std.mem.endsWith(u8, event, ".finished")) {
            terminal[index] = true;
            const want = expected[index];
            try t.expectEqualStrings(want.outcome, rpc.string(rpc.get(log, "outcome")).?);
            try t.expectEqualStrings(want.level, rpc.string(rpc.get(log, "level")).?);
            try t.expect(rpc.integer(rpc.get(log, "elapsed_ms")) != null);
            if (want.code) |code| try t.expectEqualStrings(code, rpc.string(rpc.get(log, "code")).?) else try t.expect(rpc.get(log, "code") == null);
        } else if (!start) {
            events[index] += 1;
        }
        try t.expect(std.mem.indexOf(u8, line, "private-") == null);
    }
    try t.expectEqual(expected.len, count);
    for (terminal, events, expected) |finished, got, want| {
        try t.expect(finished);
        try t.expectEqual(want.events, got);
    }
}

test "LSP tracing inherits a save trace while owning its own terminal" {
    const t = std.testing;
    const io = t.io;
    var sink = base.MemorySink.init(t.allocator, io);
    defer sink.deinit();
    const logger = base.Logger.init(sink.sink(), base.log.ioClock(&io), .debug);
    const clock = base.log.ioMonotonicClock(&io);
    const parent = base.log.Span.start(logger, clock, @fromBackingInt(0x123));
    var session: Session = .{ .gpa = t.allocator, .io = io, .waker = undefined, .launch = undefined, .generation = 1, .trace_config = .{ .logger = logger, .clock = clock } };
    try session.assistWithParent(1, .{ .kind = .format, .position = .{}, .revision = 1, .token = 1 }, parent.context());
    Session.Request.finishSlot(&session.next_background[State.format_slot], .{ .failure = .canceled });
    try t.expectEqual(@as(usize, 2), sink.lines.items.len);
    const Wire = struct { trace: []const u8, span: []const u8, parent_span: []const u8, outcome: ?[]const u8 = null };
    const begin = try std.json.parseFromSlice(Wire, t.allocator, sink.lines.items[0], .{ .ignore_unknown_fields = true });
    defer begin.deinit();
    const end = try std.json.parseFromSlice(Wire, t.allocator, sink.lines.items[1], .{ .ignore_unknown_fields = true });
    defer end.deinit();
    try t.expectEqualStrings("0000000000000123", end.value.trace);
    try t.expectEqual(@backingInt(parent.context().span), try std.fmt.parseInt(u64, end.value.parent_span, 16));
    try t.expectEqualStrings(begin.value.span, end.value.span);
    try t.expect(!std.mem.eql(u8, end.value.span, end.value.parent_span));
    try t.expectEqualStrings("canceled", end.value.outcome.?);
}
