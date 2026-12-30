//! Starts only explicit conversation requests. All process and pipe I/O runs off the UI thread.
const std = @import("std");
const base = @import("zigui_base");
const events = @import("autocode_agent_events");
const Chat = @import("autocode_shell").Conversation;
const Turn = @import("../../agents/execution/turn.zig").Turn;
const prefs_host = @import("agent_chat_host.zig");

pub const Controller = struct {
    env: ?*const std.process.Environ.Map = null,
    config: ?std.Io.Dir = null,
    engine_operation: bool = false,
    worker: ?*Turn = null,
    catalog_worker: ?*Turn = null,
    reducer_failed: bool = false,
    logger: base.Logger = .disabled,
    trace_clock: ?base.log.MonotonicClock = null,

    pub fn receive(self: *Controller, chat: *Chat, prefs: *const @import("autocode_settings_contract").editor.Settings, audible: bool) void {
        if (self.catalog_worker) |catalog| chat.native_models = catalog.catalog();
        const worker = self.worker orelse return;
        const run = chat.running.?;
        var queue: [Turn.capacity]events.Event = undefined;
        const batch = worker.take(&queue);
        const guard = batch.trace.associatePanic();
        defer guard.restore();
        for (queue[0..batch.len]) |event| {
            defer Turn.release(chat.allocator, event);
            if (run.stopping or self.reducer_failed) continue;
            if (event == .native_id) {
                chat.setNativeId(run.session, event.native_id) catch {};
                continue;
            }
            chat.apply(run, event) catch {
                self.reducer_failed = true;
                worker.reductionFailed();
                worker.stop();
                chat.running.?.stopping = true;
                continue;
            };
            if (event == .permission_requested) {
                const id = event.permission_requested.id;
                if (chat.sessionAt(run.session).deny_requests) {
                    if (worker.reply(id, .deny)) chat.markReply(run, .{ .turn = run.turn, .id = id, .decision = .deny });
                } else if (audible) prefs_host.sound(prefs, .input);
            }
        }
        if (batch.result) |result| {
            const outcome = if (self.reducer_failed) .failed else if (run.stopping and result.outcome == .completed) .canceled else result.outcome;
            const reason = if (outcome == .failed and !self.reducer_failed and result.failure != null) result.failure.?.reason else null;
            chat.finish(run, outcome, reason == .missing_engine);
            if (audible) switch (outcome) {
                .completed => prefs_host.sound(prefs, .done),
                .failed, .timed_out => prefs_host.sound(prefs, .failed),
                .canceled => {},
            };
            if (reason == .selection) chat.modelRejected(run.session);
            if (reason == .credential) chat.sourceFailed(run.session);
            worker.finish(outcome);
            self.deinit();
        }
    }

    /// Queries the OMP catalog only on explicit picker demand, using the native home.
    pub fn refreshCatalog(self: *Controller, chat: *Chat, root: ?[]const u8, io: std.Io, wake: base.Waker) void {
        if (!chat.model_refresh) return;
        chat.model_refresh = false;
        if (chat.native_models == .loading) return;
        defer wake.wake();
        const env = self.env orelse {
            chat.native_models = .failed;
            return;
        };
        const home = root orelse {
            chat.native_models = .failed;
            return;
        };
        chat.native_models = .idle;
        self.closeCatalog();
        self.catalog_worker = Turn.discover(chat.allocator, io, wake, env, home, self.config) catch {
            chat.native_models = .failed;
            return;
        };
        chat.native_models = .loading;
    }

    /// Joins an outstanding catalog worker before the window's wake target disappears.
    pub fn closeCatalog(self: *Controller) void {
        if (self.catalog_worker) |catalog| catalog.deinit();
        self.catalog_worker = null;
    }

    /// Reports a turn accepted by the worker, not merely a click or a draft validation.
    pub fn handle(
        self: *Controller,
        chat: *Chat,
        root: ?[]const u8,
        root_inode: ?std.Io.File.INode,
        io: std.Io,
        waker: base.Waker,
        source: ?@import("../../agents/execution/managed.zig").Selection,
        now_ms: u64,
    ) bool {
        const intent = chat.intent orelse return false;
        chat.intent = null;
        switch (intent) {
            .stop => self.stop(chat),
            .reply => |reply| {
                const worker = self.worker orelse return false;
                const run = chat.running.?;
                if (chat.active != run.session or run.turn != reply.turn or run.stopping) return false;
                const guard = worker.trace().associatePanic();
                defer guard.restore();
                if (worker.reply(reply.id, reply.decision)) chat.markReply(run, reply);
            },
            .send, .retry => |index| {
                if (self.engine_operation) {
                    chat.submissionFailed(index);
                    waker.wake();
                    return false;
                }
                const cwd = root orelse return false;
                const env = self.env orelse return false;
                const retry = intent == .retry;
                const request = chat.submission(index, retry) orelse return false;
                if (request.backend == .embedded and (source == null or request.source == null)) {
                    chat.sourceFailed(index);
                    waker.wake();
                    return false;
                }
                if (request.source != null and (source == null or source.?.id != request.source.? or
                    (request.model != null and !std.mem.eql(u8, source.?.model, request.model.?.id))))
                {
                    chat.sourceFailed(index);
                    waker.wake();
                    return false;
                }
                if (request.prompt.len > Turn.max_prompt_bytes) {
                    chat.submissionFailed(index);
                    waker.wake();
                    return false;
                }
                var span: ?base.log.Span = if (self.trace_clock) |clock| blk: {
                    var seed: [8]u8 = undefined;
                    io.randomSecure(&seed) catch io.random(&seed);
                    var random = std.Random.DefaultPrng.init(@bitCast(seed));
                    const trace = base.TraceId.generate(random.random());
                    break :blk base.log.Span.start(self.logger, clock, trace);
                } else null;
                const guard = (if (span) |value| value.trace else base.TraceId.none).associatePanic();
                defer guard.restore();
                if (span) |*value| value.event(.debug, "app.agent.turn.started", .{ .backend = request.backend });
                // A retry prompt is owned by the transcript; a fresh prompt by the draft.
                // Begin copies before clearing the draft, then borrow from the transcript.
                const run = chat.begin(index, request.prompt, retry) catch |err| {
                    const code: base.Code = if (err == error.OutOfMemory) .out_of_memory else .invalid_input;
                    if (span) |*value| value.finish("app.agent.turn.finished", .{ .failure = code }, .{ .backend = request.backend });
                    chat.submissionFailed(index);
                    waker.wake();
                    return false;
                };
                self.worker = Turn.startWithSource(
                    chat.allocator,
                    io,
                    waker,
                    env,
                    request.backend,
                    cwd,
                    root_inode,
                    chat.turnPrompt(run),
                    source,
                    self.config,
                    request.model,
                    request.effort,
                    request.omp_permission,
                    span,
                ) catch |err| {
                    const code: base.Code = switch (err) {
                        error.InvalidPrompt => .invalid_input,
                        error.OutOfMemory => .out_of_memory,
                        else => .unavailable,
                    };
                    if (span) |*value| value.finish("app.agent.turn.finished", .{ .failure = code }, .{ .backend = request.backend });
                    chat.finish(run, .failed, false);
                    waker.wake();
                    return false;
                };
                span = null; // The worker now owns the only finishable span.
                chat.running.?.started_ms = now_ms;
                waker.wake();
                return true;
            },
        }
        waker.wake();
        return false;
    }

    pub fn stop(self: *Controller, chat: *Chat) void {
        const worker = self.worker orelse return;
        const guard = worker.trace().associatePanic();
        defer guard.restore();
        chat.running.?.stopping = true;
        worker.stop();
    }

    /// Invalidates all intents and joins the project process tree before changing scope.
    pub fn cancelProject(self: *Controller, chat: *Chat) void {
        chat.intent = null;
        chat.model_refresh = false;
        chat.native_models = .idle;
        self.stop(chat);
        self.closeCatalog();
        const worker = self.worker orelse return;
        const run = chat.running.?;
        const guard = worker.trace().associatePanic();
        defer guard.restore();
        worker.dispose(.canceled);
        self.worker = null;
        self.reducer_failed = false;
        chat.finish(run, .canceled, false);
    }

    pub fn deinit(self: *Controller) void {
        if (self.worker) |worker| worker.dispose(if (self.reducer_failed) .failed else null);
        self.worker = null;
        self.reducer_failed = false;
    }
};
