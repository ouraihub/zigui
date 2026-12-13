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
const Exchange = @import("session_exchange.zig").Exchange;
const Request = @import("session_request.zig").Request;
const Writer = @import("session_request.zig").Writer;

pub const Options = model.Options;
pub const Document = model.Document;
pub const Position = rpc.Position;
pub const Range = rpc.Range;
pub const Diagnostic = rpc.Diagnostic;
pub const Location = rpc.Location;
pub const Update = model.Update;
pub const Status = model.Status;
pub const Shutdown = enum { graceful, forced };

/// Owns the server process, workers and synchronized protocol exchange.
pub const Session = struct {
    pub const Options = model.Options;
    pub const Document = model.Document;
    pub const Position = rpc.Position;
    pub const Update = model.Update;

    const initialize_ms = 10_000;
    const shutdown_ms = 500;

    gpa: Allocator,
    waker: base.Waker,
    launch: model.Launch,
    trace_config: tracing.Config = .{},
    startup: ?base.log.Span = null,
    startup_phase: tracing.StartupPhase = .launch,
    thread: std.Thread = undefined,
    joined: ?Shutdown = null,

    // One mutex for job lifetime, initialization, requests, and response publication.
    exchange: Exchange,
    job: ?*proc.Child = null,
    shutdown_sent: bool = false,
    shutdown_response: bool = false,
    shutdown_result: Shutdown = .forced,
    sync: ?rpc.Sync = null,

    /// Startup and all subprocess I/O run on workers. Options are borrowed only for this
    /// call. The allocator must be thread-safe; keep the I/O backend and waker alive until deinit.
    /// On success the worker takes the startup span; on error the caller still owns it.
    pub fn start(
        gpa: Allocator,
        io: Io,
        waker: base.Waker,
        options: model.Options,
        trace_config: tracing.Config,
        startup: *?base.log.Span,
    ) !*Session {
        if (comptime @import("builtin").os.tag != .windows) return error.UnsupportedPlatform;
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .waker = waker,
            .exchange = .{ .io = io },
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
        try self.exchange.select(&owned);
    }

    /// Submit a definition query for the selected generation.
    pub fn definition(self: *Session, generation: u64, position: rpc.Position) !void {
        try self.queueRequest(generation, .{ .definition = .{ .point = position } }, null);
    }

    /// Submit a references query in the same stream as definitions.
    pub fn references(self: *Session, generation: u64, position: rpc.Position) !void {
        try self.queueRequest(generation, .{
            .definition = .{ .point = position, .references = true },
        }, null);
    }

    /// Foreground assistance shares a stream; background requests have separate slots.
    pub fn assist(self: *Session, generation: u64, request: State.AssistRequest) !void {
        try self.assistWithParent(generation, request, null);
    }

    /// Link the request trace to its caller without transferring the parent's ownership.
    pub fn assistWithParent(
        self: *Session,
        generation: u64,
        request: State.AssistRequest,
        parent: ?base.log.SpanContext,
    ) !void {
        try self.queueRequest(generation, .{ .assistance = request }, parent);
    }

    fn queueRequest(
        self: *Session,
        generation: u64,
        target: Request.Target,
        parent: ?base.log.SpanContext,
    ) !void {
        var req: Request = .{
            .generation = generation,
            .id = undefined,
            .target = target,
            .span = if (parent) |context|
                self.trace_config.child(context)
            else
                self.trace_config.start(self.exchange.io),
        };
        const guard = tracing.trace(req.span).associatePanic();
        defer guard.restore();
        req.event("app.lsp.request.submit");
        self.exchange.enqueue(&req) catch |err| {
            req.finish(tracing.failure(err, .unavailable));
            return err;
        };
    }

    /// Moves the latest results into the returned value. The caller owns `Update.deinit()`.
    pub fn take(self: *Session) model.Update {
        return self.exchange.take();
    }

    /// Attempt shutdown/exit, then end the process job and join the workers. Owner thread only.
    pub fn shutdown(self: *Session) Shutdown {
        const channel = &self.exchange;
        if (self.joined) |result| return result;
        channel.mutex.lockUncancelable(channel.io);
        channel.stopping = true;
        tracing.finishStartup(&self.startup, self.startup_phase, .{ .failure = .canceled });
        channel.queue.finish(.{ .failure = .canceled });
        channel.changed.broadcast(channel.io);
        const deadline = timeout(channel.io, shutdown_ms);
        // The owner may terminate the job while stdin is blocked or the server ignores
        // shutdown. All handle lifetime transitions are protected by this same lock.
        while (self.job != null) {
            channel.changed.waitTimeout(channel.io, &channel.mutex, deadline) catch {
                if (self.job) |child| child.terminate();
                break;
            };
        }
        channel.mutex.unlock(channel.io);
        self.thread.join();
        self.joined = self.shutdown_result;
        return self.shutdown_result;
    }

    /// Shut down if necessary and release all session-owned resources.
    pub fn deinit(self: *Session) void {
        _ = self.shutdown();
        self.exchange.deinit();
        self.launch.arena.deinit();
        self.gpa.destroy(self);
    }

    fn timeout(io: Io, ms: i64) Io.Timeout {
        return .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) }) };
    }

    fn fail(self: *Session, err: anyerror) void {
        const channel = &self.exchange;
        channel.mutex.lockUncancelable(channel.io);
        const report = self.failLocked(err);
        channel.mutex.unlock(channel.io);
        if (report) self.waker.wake();
    }

    fn failLocked(self: *Session, err: anyerror) bool {
        const channel = &self.exchange;
        if (channel.stopping or channel.update.status == .failed) return false;
        const outcome = tracing.failure(err, .unavailable);
        tracing.finishStartup(&self.startup, self.startup_phase, outcome);
        channel.queue.finish(outcome);
        channel.update.deinit();
        channel.update = .{ .status = .failed, .failure = err };
        if (self.job) |child| child.terminate();
        channel.changed.broadcast(channel.io);
        return true;
    }

    fn worker(self: *Session) void {
        self.run() catch |err| self.fail(err);
    }

    fn spawn(self: *Session, child: *proc.Child, options: model.Options) !void {
        const channel = &self.exchange;
        const pin = if (options.executable_digest) |digest| blk: {
            if (options.argv.len == 0) return error.InvalidArgument;
            break :blk try @import("launch.zig").verified(
                self.gpa,
                channel.io,
                options.argv[0],
                digest,
            );
        } else null;
        defer if (pin) |file| file.close(channel.io);
        const cwd_pin = if (options.cwd_inode) |inode| blk: {
            const cwd = options.cwd orelse return error.InvalidRoot;
            const dir = try Io.Dir.openDirAbsolute(channel.io, cwd, .{
                .follow_symlinks = false,
            });
            errdefer dir.close(channel.io);
            const stat = try dir.stat(channel.io);
            var path: [Io.Dir.max_path_bytes]u8 = undefined;
            if (stat.kind != .directory or stat.inode != inode or
                !std.mem.eql(u8, cwd, path[0..try dir.realPath(channel.io, &path)]))
                return error.InvalidRoot;
            break :blk dir;
        } else null;
        defer if (cwd_pin) |dir| dir.close(channel.io);
        channel.mutex.lockUncancelable(channel.io);
        defer channel.mutex.unlock(channel.io);
        if (channel.stopping) return error.SessionStopped;
        child.* = try proc.Child.spawn(self.gpa, .{
            .argv = options.argv,
            .env = options.env,
            .cwd = options.cwd,
        });
        self.job = child;
    }

    fn run(self: *Session) !void {
        const channel = &self.exchange;
        const options = self.launch.options;
        const startup_trace = blk: {
            channel.mutex.lockUncancelable(channel.io);
            defer channel.mutex.unlock(channel.io);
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
            channel.mutex.lockUncancelable(channel.io);
            child.terminate();
            self.job = null;
            channel.changed.broadcast(channel.io);
            channel.mutex.unlock(channel.io);
            if (stdout) |thread| thread.join();
            if (stderr) |thread| thread.join();
            if (timer) |thread| thread.join();
            _ = child.waitTimeout(shutdown_ms) catch null;
        }
        stderr = try std.Thread.spawn(.{}, inbound_io.drainStderr, .{
            channel.io,
            child.stderrFile(),
        });
        channel.mutex.lockUncancelable(channel.io);
        self.startup_phase = .initialize;
        tracing.startupEvent(self.startup, .initialize);
        channel.mutex.unlock(channel.io);
        stdout = try std.Thread.spawn(.{}, readStdout, .{ self, child.stdoutFile() });
        timer = try std.Thread.spawn(.{}, watchChild, .{ self, &child });
        var buffer: [8192]u8 = undefined;
        var pipe = child.stdinFile().?.writerStreaming(channel.io, &buffer);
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
        channel.dispatch(self.gpa, tx, options, sync) catch |err| {
            self.fail(err);
            return;
        };
        if (self.tryShutdown(tx)) {
            child.closeStdin();
            if ((child.waitTimeout(shutdown_ms) catch null) == 0) self.shutdown_result = .graceful;
        }
    }

    fn watchChild(self: *Session, child: *const proc.Child) void {
        const channel = &self.exchange;
        const deadline = timeout(channel.io, initialize_ms);
        channel.mutex.lockUncancelable(channel.io);
        var report = false;
        while (!channel.stopping and channel.update.status == .starting) {
            channel.changed.waitTimeout(channel.io, &channel.mutex, deadline) catch {
                report = channel.update.status == .starting and
                    self.failLocked(error.InitializeTimeout);
                break;
            };
        }
        const watch_exit = !channel.stopping and channel.update.status == .ready;
        channel.mutex.unlock(channel.io);
        if (report) self.waker.wake();
        if (watch_exit) {
            _ = child.wait() catch |err| return self.fail(err);
            self.fail(error.ServerDisconnected);
        }
    }

    fn initialize(self: *Session, tx: Writer, options: model.Options) !?rpc.Sync {
        const channel = &self.exchange;
        try rpc.initialize(tx.pipe, tx.scratch, options.root_uri, options.initialization_options);
        while (true) {
            channel.mutex.lockUncancelable(channel.io);
            while (!channel.stopping and channel.update.status != .failed and
                self.sync == null and channel.reply_count == 0)
                channel.changed.waitUncancelable(channel.io, &channel.mutex);
            const running = !channel.stopping and channel.update.status != .failed;
            const queued = if (running and self.sync == null) channel.popReply() else null;
            const sync = if (running) self.sync else null;
            channel.mutex.unlock(channel.io);
            if (queued) |item| {
                var reply = item;
                defer reply.arena.deinit();
                try reply.send(tx.pipe, tx.scratch, options.configuration, options.settings_key);
                continue;
            }
            if (sync == null) return null;
            try rpc.notify(tx.pipe, tx.scratch, "initialized", struct {}{});
            channel.mutex.lockUncancelable(channel.io);
            const ready = !channel.stopping and channel.update.status != .failed;
            if (ready) {
                channel.update.status = .ready;
                tracing.finishStartup(&self.startup, .initialize, .success);
                channel.changed.broadcast(channel.io);
            }
            channel.mutex.unlock(channel.io);
            if (!ready) return null;
            self.waker.wake();
            return sync;
        }
    }

    fn tryShutdown(self: *Session, tx: Writer) bool {
        const channel = &self.exchange;
        channel.mutex.lockUncancelable(channel.io);
        const graceful = channel.stopping and channel.update.status == .ready;
        self.shutdown_sent = graceful;
        channel.mutex.unlock(channel.io);
        if (!graceful) return false;
        const deadline = timeout(channel.io, shutdown_ms);
        rpc.write(tx.pipe, tx.scratch, .{
            .jsonrpc = "2.0",
            .id = rpc.shutdown_id,
            .method = "shutdown",
        }) catch return false;
        channel.mutex.lockUncancelable(channel.io);
        while (!self.shutdown_response)
            channel.changed.waitTimeout(channel.io, &channel.mutex, deadline) catch break;
        const responded = self.shutdown_response;
        channel.mutex.unlock(channel.io);
        if (!responded) return false;
        rpc.write(tx.pipe, tx.scratch, .{ .jsonrpc = "2.0", .method = "exit" }) catch return false;
        return true;
    }

    fn readStdout(self: *Session, file: Io.File) void {
        self.receiveFrames(file) catch |err| self.fail(err);
    }

    fn receiveFrames(self: *Session, file: Io.File) !void {
        const channel = &self.exchange;
        var buffer: [8192]u8 = undefined;
        var reader = file.readerStreaming(channel.io, &buffer);
        var inbound = try inbound_io.Inbound.init(self.gpa, &reader.interface);
        defer inbound.deinit(self.gpa);
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const msg = try inbound.next(arena.allocator());
            channel.mutex.lockUncancelable(channel.io);
            const wake = self.receiveLocked(msg);
            channel.mutex.unlock(channel.io);
            if (try wake) self.waker.wake();
        }
    }

    fn receiveLocked(self: *Session, msg: rpc.Value) !bool {
        const channel = &self.exchange;
        const id = rpc.get(msg, "id");
        const result = rpc.get(msg, "result");
        const rpc_error = rpc.get(msg, "error");
        if (channel.stopping) {
            if (self.shutdown_sent and rpc.integer(id) == rpc.shutdown_id and
                rpc.get(msg, "method") == null and
                result != null and result.? == .null and rpc_error == null)
            {
                self.shutdown_response = true;
                channel.changed.broadcast(channel.io);
            }
            return false;
        }
        if (channel.update.status == .failed) return false;
        if (rpc.get(msg, "method") == null and rpc.integer(id) == rpc.initialize_id) {
            const guard = tracing.trace(self.startup).associatePanic();
            defer guard.restore();
            if (self.sync != null) return false;
            if (rpc_error != null) return error.InitializeRejected;
            self.sync = try rpc.syncKind(result orelse return error.InvalidInitializeResult);
            channel.capabilities = @import("document_assistance.zig").capabilities(result.?);
            const caps = rpc.get(result.?, "capabilities").?;
            if (rpc.get(caps, "semanticTokensProvider")) |provider|
                channel.legend = .init(provider);
            if (channel.legend.len == 0) channel.capabilities.?.remove(.semantic);
            if (rpc.get(caps, "diagnosticProvider")) |provider| {
                if (rpc.string(rpc.get(provider, "identifier"))) |name| {
                    if (name.len > 256 or std.mem.indexOfScalar(u8, name, 0) != null) {
                        channel.capabilities.?.remove(.pull);
                    } else {
                        const a = self.launch.arena.allocator();
                        channel.diagnostic_identifier = try a.dupe(u8, name);
                    }
                }
            }
            if (rpc.get(caps, "referencesProvider")) |v|
                channel.references_supported = v == .object or (v == .bool and v.bool);
            channel.changed.broadcast(channel.io);
            return false;
        }
        return channel.receiveLocked(self.gpa, msg);
    }
};

test "definition drops superseded results" {
    try @import("session_test.zig").definitionFreshness(Session, Session.receiveLocked);
}

test "assistance transport is independent of definition and drops stale results" {
    try @import("session_test.zig").assistanceFreshness(
        Session,
        Exchange.nextAction,
        Exchange.sendRequest,
        Exchange.cancelObsolete,
        Session.receiveLocked,
    );
}

test "assistance releases unread results on replacement and deselection" {
    try @import("session_test.zig").assistanceOwnership(Session, Session.receiveLocked);
}

test "document pulls ignore stale generations and related documents" {
    try @import("session_test.zig").pullFreshness(Session, Session.receiveLocked);
}

test "LSP tracing gives each request one private terminal record" {
    try @import("session_trace_test.zig").traceTerminals(
        Session,
        Session.receiveLocked,
        Session.failLocked,
    );
}

test "LSP tracing inherits a save trace while owning its own terminal" {
    try @import("session_trace_test.zig").parentTrace(Session);
}
