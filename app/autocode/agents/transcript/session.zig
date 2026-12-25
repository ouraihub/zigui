//! Per-conversation event reducer. Providers translate wire messages before calling `apply`.
const std = @import("std");
const markdown = @import("zigui_markdown");
const Allocator = std.mem.Allocator;

const events = @import("autocode_agent_events");
pub const codex_replay = @import("codex_replay.zig");
pub const Outcome = events.Outcome;
pub const Decision = events.Decision;
pub const Event = events.Event;
pub const Reply = events.Reply;
pub const Permission = struct {
    id: u64,
    summary: []const u8,
    status: enum { pending, allowed, denied, expired } = .pending,
};
pub const Record = struct {
    kind: enum { user, assistant, thought, tool, permission },
    text: []const u8,
    status: ?enum { running, succeeded, failed, interrupted, pending, allowed, denied, expired } = null,
};

pub const Entry = union(enum) {
    user: markdown.Document,
    assistant: markdown.Document,
    thought: markdown.Document,
    tool: struct {
        id: u64,
        label: []const u8,
        status: enum { running, succeeded, failed, interrupted } = .running,
        // Invocation and result previews stay in memory and are not included in Record.
        input: []const u8 = "",
        output: []const u8 = "",
    },
    permission: Permission,

    /// Borrows searchable text while the transcript is unchanged.
    pub fn text(self: *const Entry) []const u8 {
        return switch (self.*) {
            .user, .assistant, .thought => |*doc| doc.source(),
            .tool => |item| item.label,
            .permission => |item| item.summary,
        };
    }

    pub fn record(self: *const Entry) Record {
        return switch (self.*) {
            .user => .{ .kind = .user, .text = self.text() },
            .assistant => .{ .kind = .assistant, .text = self.text() },
            .thought => .{ .kind = .thought, .text = self.text() },
            .tool => |item| .{ .kind = .tool, .text = item.label, .status = switch (item.status) {
                .running, .interrupted => .interrupted,
                .succeeded => .succeeded,
                .failed => .failed,
            } },
            .permission => |item| .{ .kind = .permission, .text = item.summary, .status = switch (item.status) {
                .pending, .expired => .expired,
                .allowed => .allowed,
                .denied => .denied,
            } },
        };
    }

    fn deinit(self: *Entry, gpa: Allocator) void {
        switch (self.*) {
            .user, .assistant, .thought => |*doc| doc.deinit(),
            .tool => |item| {
                gpa.free(item.label);
                gpa.free(item.input);
                gpa.free(item.output);
            },
            .permission => |item| gpa.free(item.summary),
        }
    }
};

pub const Session = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    generation: u64 = 0,
    start_index: usize = 0,
    prompt_index: ?usize = null,
    streaming: bool = false,
    phase: Phase = .idle,
    progress: events.Progress = .preparing,
    reply: ?Reply = null,
    bytes: usize = 0,

    pub const Phase = union(enum) { idle, running, waiting: usize, finished: Outcome };
    pub const Error = Allocator.Error || error{ Busy, InvalidEvent, LimitExceeded, StaleTurn };
    const transcript_limit = 4 * 1024 * 1024;
    const entry_limit = 4096;

    /// Creates an empty session. Mutate only on its owning thread.
    pub fn init(gpa: Allocator) Session {
        return .{ .gpa = gpa };
    }

    /// Releases all copied event data and Markdown documents.
    pub fn deinit(self: *Session) void {
        for (self.entries.items) |*entry| entry.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.* = undefined;
    }

    /// Borrows the transcript until the next mutation.
    pub fn transcript(self: *const Session) []const Entry {
        return self.entries.items;
    }

    pub fn lastPrompt(self: *const Session) []const u8 {
        const index = self.prompt_index orelse return "";
        return self.entries.items[index].text();
    }

    /// Imports display data only; never restores a running turn or an actionable approval.
    pub fn restoreEntry(self: *Session, item: Record) Error!void {
        if (self.phase != .idle) return error.Busy;
        switch (item.kind) {
            .user => try self.addDocument(item.text, .user),
            .assistant => try self.addDocument(item.text, .assistant),
            .thought => try self.addDocument(item.text, .thought),
            .tool => {
                const label = try self.copyText(item.text);
                self.entries.appendAssumeCapacity(.{ .tool = .{ .id = 0, .label = label, .status = switch (item.status orelse .interrupted) {
                    .succeeded => .succeeded,
                    .failed => .failed,
                    else => .interrupted,
                } } });
                self.bytes += label.len;
            },
            .permission => {
                const summary = try self.copyText(item.text);
                self.entries.appendAssumeCapacity(.{ .permission = .{ .id = 0, .summary = summary, .status = switch (item.status orelse .expired) {
                    .allowed => .allowed,
                    .denied => .denied,
                    else => .expired,
                } } });
                self.bytes += summary.len;
            },
        }
    }

    /// Adds a local message without starting a provider turn.
    pub fn addLocal(self: *Session, prompt: []const u8) Error!void {
        if (self.phase == .running or self.phase == .waiting) return error.Busy;
        if (prompt.len == 0) return error.InvalidEvent;
        try self.addDocument(prompt, .user);
    }

    /// Records the user prompt and returns the generation to associate with incoming events.
    pub fn begin(self: *Session, prompt: []const u8) Error!u64 {
        try self.addLocal(prompt);
        self.prompt_index = self.entries.items.len - 1;
        return self.startTurn();
    }

    /// Begins importing a recorded turn which has no user prompt.
    pub fn beginReplay(self: *Session) Error!u64 {
        if (self.phase == .running or self.phase == .waiting) return error.Busy;
        return self.startTurn();
    }

    /// Opens a new generation without duplicating the previous prompt.
    pub fn retry(self: *Session) Error!u64 {
        if (self.phase != .finished or self.prompt_index == null) return error.InvalidEvent;
        return self.startTurn();
    }

    fn startTurn(self: *Session) u64 {
        self.start_index = self.entries.items.len;
        self.generation +%= 1;
        self.streaming = false;
        self.reply = null;
        self.progress = .preparing;
        self.phase = .running;
        return self.generation;
    }

    /// Applies a borrowed provider event. Stale generations cannot change the transcript.
    pub fn apply(self: *Session, turn: u64, event: Event) Error!void {
        if (turn != self.generation) return error.StaleTurn;
        if (self.phase != .running and self.phase != .waiting) return error.InvalidEvent;
        switch (event) {
            .done => |outcome| self.finish(outcome),
            .progress => |progress| {
                // A successful retry can end after its first text delta.
                if (progress != .awaiting_reply or self.progress != .responding) self.progress = progress;
            },
            .text_boundary => self.streaming = false,
            .native_id => return error.InvalidEvent,
            .text_completed => |text| {
                if (self.phase == .waiting) return error.InvalidEvent;
                if (text.len != 0) {
                    try self.addDocument(text, .assistant);
                    self.progress = .responding;
                }
                self.streaming = false;
            },
            .text_delta, .thought_delta => |delta| {
                if (self.phase == .waiting) return error.InvalidEvent;
                try self.appendDelta(delta, if (event == .thought_delta) .thought else .assistant);
                if (event == .text_delta and delta.len != 0) self.progress = .responding;
            },
            .tool_started => |item| {
                if (self.phase == .waiting or item.label.len == 0 or self.toolIndex(item.id) != null)
                    return error.InvalidEvent;
                const label = try self.copyText(item.label);
                errdefer self.gpa.free(label);
                const input = try self.copyPreview(item.input, label.len);
                self.entries.appendAssumeCapacity(.{ .tool = .{ .id = item.id, .label = label, .input = input } });
                self.streaming = false;
                self.bytes += label.len + input.len;
            },
            .tool_finished => |result| {
                const index = self.toolIndex(result.id) orelse return error.InvalidEvent;
                const tool = &self.entries.items[index].tool;
                if (tool.status != .running) return error.InvalidEvent;
                tool.output = try self.copyPreview(result.output, 0);
                self.bytes += tool.output.len;
                tool.status = if (result.failed) .failed else .succeeded;
            },
            .permission_requested => |request| {
                if (self.phase == .waiting or self.reply != null or request.summary.len == 0)
                    return error.InvalidEvent;
                for (self.entries.items[self.start_index..]) |entry| {
                    if (entry == .permission and entry.permission.id == request.id)
                        return error.InvalidEvent;
                }
                const summary = try self.copyText(request.summary);
                self.phase = .{ .waiting = self.entries.items.len };
                self.entries.appendAssumeCapacity(.{ .permission = .{
                    .id = request.id,
                    .summary = summary,
                } });
                self.streaming = false;
                self.bytes += summary.len;
            },
        }
    }

    /// Records an explicit decision for the current card only. Never grants future requests.
    pub fn decide(self: *Session, turn: u64, id: u64, decision: Decision) Error!void {
        if (turn != self.generation) return error.StaleTurn;
        if (self.phase != .waiting) return error.InvalidEvent;
        const permission = &self.entries.items[self.phase.waiting].permission;
        if (permission.id != id) return error.InvalidEvent;
        permission.status = if (decision == .allow_once) .allowed else .denied;
        self.reply = .{ .turn = turn, .id = id, .decision = decision };
        self.phase = .running;
    }

    /// Takes the decision for the host to deliver once. No tool is executed here.
    pub fn takeReply(self: *Session) ?Reply {
        const result = self.reply;
        self.reply = null;
        return result;
    }

    fn finish(self: *Session, outcome: Outcome) void {
        if (self.phase == .waiting) {
            self.entries.items[self.phase.waiting].permission.status = .expired;
        }
        for (self.entries.items[self.start_index..]) |*entry| {
            if (entry.* == .tool and entry.tool.status == .running) entry.tool.status = .interrupted;
        }
        self.reply = null;
        self.phase = .{ .finished = outcome };
    }

    fn toolIndex(self: *const Session, id: u64) ?usize {
        for (self.entries.items[self.start_index..], self.start_index..) |entry, index| {
            if (entry == .tool and entry.tool.id == id) return index;
        }
        return null;
    }

    fn validateText(self: *const Session, text: []const u8) Error!void {
        if (text.len > transcript_limit - self.bytes) return error.LimitExceeded;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidEvent;
    }

    fn reserve(self: *Session, text: []const u8) Error!void {
        if (self.entries.items.len == entry_limit) return error.LimitExceeded;
        try self.validateText(text);
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
    }

    fn copyText(self: *Session, text: []const u8) Error![]const u8 {
        try self.reserve(text);
        return self.gpa.dupe(u8, text);
    }

    fn copyPreview(self: *Session, text: []const u8, reserved: usize) Error![]const u8 {
        if (text.len > transcript_limit - self.bytes - reserved or !std.unicode.utf8ValidateSlice(text)) return "";
        return self.gpa.dupe(u8, text);
    }

    fn appendDelta(self: *Session, delta: []const u8, kind: enum { assistant, thought }) Error!void {
        if (delta.len == 0) return;
        if (self.streaming and self.entries.items.len > self.start_index) {
            const last = &self.entries.items[self.entries.items.len - 1];
            const doc = if (kind == .thought and last.* == .thought) &last.thought else if (kind == .assistant and last.* == .assistant) &last.assistant else null;
            if (doc) |block| {
                try self.validateText(delta);
                const before = block.source().len;
                block.append(delta) catch |err| {
                    self.bytes += block.source().len - before;
                    self.finish(.failed);
                    return err;
                };
                self.bytes += delta.len;
                return;
            }
        }
        try self.addDocument(delta, if (kind == .thought) .thought else .assistant);
        self.streaming = true;
    }

    fn addDocument(self: *Session, text: []const u8, kind: enum { user, assistant, thought }) Error!void {
        try self.reserve(text);
        var doc = markdown.Document.init(self.gpa);
        errdefer doc.deinit();
        try doc.replace(text);
        self.entries.appendAssumeCapacity(switch (kind) {
            .user => .{ .user = doc },
            .assistant => .{ .assistant = doc },
            .thought => .{ .thought = doc },
        });
        self.bytes += text.len;
    }
};

test {
    _ = codex_replay;
}
