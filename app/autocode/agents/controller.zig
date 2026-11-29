//! Starts only explicit conversation requests. All process and pipe I/O runs off the UI thread.
const std = @import("std");
const base = @import("zigui_base");
const events = @import("autocode_agent_events");
const Chat = @import("autocode_shell").Conversation;
const Turn = @import("turn.zig").Turn;

pub const Controller = struct {
    env: ?*const std.process.Environ.Map = null,
    config: ?std.Io.Dir = null,
    engine_operation: bool = false,
    worker: ?*Turn = null,
    reducer_failed: bool = false,

    pub fn receive(self: *Controller, chat: *Chat) void {
        const worker = self.worker orelse return;
        const run = chat.running.?;
        var queue: [Turn.capacity]events.Event = undefined;
        const batch = worker.take(&queue);
        for (queue[0..batch.len]) |event| {
            defer Turn.release(chat.allocator, event);
            if (run.stopping or self.reducer_failed) continue;
            chat.apply(run, event) catch {
                self.reducer_failed = true;
                worker.stop();
                chat.running.?.stopping = true;
            };
        }
        if (batch.result) |result| {
            chat.finish(run, if (self.reducer_failed) .failed else result.outcome, result.missing);
            self.deinit();
        }
    }

    /// Reports a turn accepted by the worker, not merely a click or a draft validation.
    pub fn handle(self: *Controller, chat: *Chat, root: ?[]const u8, io: std.Io, waker: base.Waker, source: ?@import("managed.zig").Selection) bool {
        const intent = chat.intent orelse return false;
        chat.intent = null;
        switch (intent) {
            .stop => self.stop(chat),
            .reply => |reply| {
                const worker = self.worker orelse return false;
                const run = chat.running.?;
                if (chat.active != run.session or run.turn != reply.turn or run.stopping) return false;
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
                if (request.source != null and (source == null or source.?.id != request.source.?)) {
                    chat.sourceFailed(index);
                    waker.wake();
                    return false;
                }
                if (request.prompt.len > Turn.max_prompt_bytes) {
                    chat.submissionFailed(index);
                    waker.wake();
                    return false;
                }
                // A retry prompt is owned by the transcript; a fresh prompt by the draft.
                // Begin copies before clearing the draft, then borrow from the transcript.
                const run = chat.begin(index, request.prompt, retry) catch {
                    chat.submissionFailed(index);
                    waker.wake();
                    return false;
                };
                self.worker = Turn.startWithSource(chat.allocator, io, waker, env, request.backend, cwd, chat.turnPrompt(run), source, self.config) catch {
                    chat.finish(run, .failed, false);
                    waker.wake();
                    return false;
                };
                waker.wake();
                return true;
            },
        }
        waker.wake();
        return false;
    }

    pub fn stop(self: *Controller, chat: *Chat) void {
        const worker = self.worker orelse return;
        chat.running.?.stopping = true;
        worker.stop();
    }

    pub fn deinit(self: *Controller) void {
        if (self.worker) |worker| worker.deinit();
        self.worker = null;
        self.reducer_failed = false;
    }
};
