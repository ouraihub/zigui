//! Per-session transcripts, drafts, and host intents.
const std = @import("std");
const ui = @import("zigui_ui");
const agent = @import("autocode_transcript");
const codex_replay = agent.codex_replay;
const session_list = @import("conversation_sidebar.zig");
const presentation = @import("conversation_view.zig");
const composer = @import("composer_input.zig");
const Locale = @import("autocode_i18n").Locale;

const Allocator = std.mem.Allocator;
const events = @import("autocode_agent_events");

pub const Session = struct {
    kind: enum { local, codex_replay, replay_failed } = .local,
    draft: ui.EditBuffer,
    completion: composer.State = .{},
    transcript: agent.Session,
    submit_failed: bool = false,
    backend: ?events.Backend = null,
    source: ?u32 = null,
    source_failed: bool = false,
    missing_backend: bool = false,
    retry_enabled: bool = false,
    reveal_end: bool = false,

    fn init(allocator: Allocator) Session {
        return .{ .draft = .init(allocator), .transcript = .init(allocator) };
    }

    fn deinit(self: *Session) void {
        self.transcript.deinit();
        self.draft.deinit();
        self.* = undefined;
    }

    pub fn addLocal(self: *Session, prompt: []const u8) void {
        self.transcript.addLocal(prompt) catch {
            self.submit_failed = true;
            return;
        };
        self.submit_failed = false;
        self.draft.setText("") catch unreachable;
        self.reveal_end = true;
    }
};

pub const Conversation = struct {
    allocator: Allocator,
    // The first session is inline so opening the conversation never allocates.
    first: Session,
    sessions: std.ArrayList(Session) = .empty,
    active: usize = 0,
    search: ui.EditBuffer,
    default_backend: ?events.Backend = null,
    sources: [3]?u32 = @splat(null),
    sidebar_menu: bool = false,
    central_menu: bool = false,
    open_services: bool = false,
    icons: ?*ui.SvgCache = null,
    /// Whether the host has a usable working directory. Creation never launches a process.
    agent_available: bool = false,
    running: ?Run = null,
    intent: ?Intent = null,
    submit: ui.TextFieldSubmit = .enter,

    pub const Run = struct { session: usize, turn: u64, stopping: bool = false };
    pub const Intent = union(enum) { send: usize, retry: usize, stop, reply: events.Reply };

    /// Maximum recording size accepted by the decoder and startup file reader.
    pub const max_replay_bytes = codex_replay.max_bytes;

    /// Installs a validated read-only recording before the first frame.
    pub fn importCodex(self: *Conversation, bytes: []const u8) codex_replay.Error!void {
        const transcript = try codex_replay.load(self.allocator, bytes);
        self.first.transcript.deinit();
        self.first.transcript = transcript;
        self.first.kind = .codex_replay;
    }

    /// Shows a startup import failure without exposing the source path or error text.
    pub fn showReplayFailure(self: *Conversation) void {
        self.first.kind = .replay_failed;
    }

    pub fn init(gpa: Allocator) Conversation {
        return .{
            .allocator = gpa,
            .first = Session.init(gpa),
            .search = ui.EditBuffer.init(gpa),
        };
    }

    pub fn deinit(self: *Conversation) void {
        for (self.sessions.items) |*session| session.deinit();
        self.sessions.deinit(self.allocator);
        self.first.deinit();
        self.search.deinit();
        self.* = undefined;
    }

    pub const Submission = struct { backend: events.Backend, source: ?u32, prompt: []const u8 };

    /// Borrows the prompt until the host commits the submission or changes the draft.
    pub fn submission(self: *Conversation, index: usize, retry: bool) ?Submission {
        if (self.running != null or !self.agent_available) return null;
        const session = self.sessionAt(index);
        const prompt = if (retry) session.transcript.lastPrompt() else std.mem.trim(u8, session.draft.text(), " \t\r\n");
        if (prompt.len == 0 or (retry and !session.retry_enabled)) return null;
        return .{ .backend = session.backend orelse return null, .source = session.source, .prompt = prompt };
    }

    /// Records the prompt once, even if the child later fails to start. Retrying does not
    /// duplicate the prompt or clear edits made since the failed attempt.
    pub fn begin(self: *Conversation, index: usize, prompt: []const u8, retry: bool) agent.Session.Error!Run {
        const session = self.sessionAtMut(index);
        const turn = if (retry) try session.transcript.retry() else try session.transcript.begin(prompt);
        if (!retry) session.draft.setText("") catch unreachable;
        session.submit_failed = false;
        session.source_failed = false;
        session.missing_backend = false;
        session.retry_enabled = true;
        session.reveal_end = true;
        const run: Run = .{ .session = index, .turn = turn };
        self.running = run;
        return run;
    }

    pub fn submissionFailed(self: *Conversation, index: usize) void {
        self.sessionAtMut(index).submit_failed = true;
    }

    pub fn sourceFailed(self: *Conversation, index: usize) void {
        self.sessionAtMut(index).source_failed = true;
    }

    pub fn apply(self: *Conversation, run: Run, event: events.Event) agent.Session.Error!void {
        try self.sessionAtMut(run.session).transcript.apply(run.turn, event);
    }

    pub fn turnPrompt(self: *const Conversation, run: Run) []const u8 {
        return self.sessionAt(run.session).transcript.lastPrompt();
    }

    pub fn markReply(self: *Conversation, run: Run, reply: events.Reply) void {
        const transcript = &self.sessionAtMut(run.session).transcript;
        transcript.decide(reply.turn, reply.id, reply.decision) catch return;
        _ = transcript.takeReply();
    }

    pub fn finish(self: *Conversation, run: Run, outcome: events.Outcome, missing: bool) void {
        const session = self.sessionAtMut(run.session);
        session.transcript.apply(run.turn, .{ .done = outcome }) catch {};
        session.missing_backend = missing;
        self.running = null;
    }

    pub fn projectChanged(self: *Conversation) void {
        self.first.retry_enabled = false;
        for (self.sessions.items) |*session| session.retry_enabled = false;
    }

    /// Returns the active title in frame memory.
    pub fn title(self: *const Conversation, c: *ui.Context, locale: Locale) []const u8 {
        return session_list.sessionTitle(self, c, locale, self.active);
    }

    /// Creates a chat with a fixed backend. Null is a local note, not an Agent.
    pub fn newSession(self: *Conversation, backend: ?events.Backend) Allocator.Error!usize {
        var session = Session.init(self.allocator);
        session.backend = backend;
        if (backend) |engine| session.source = self.sources[@backingInt(engine)];
        try self.sessions.append(self.allocator, session);
        self.active = self.sessions.items.len;
        return self.active;
    }

    pub fn activeBackend(self: *const Conversation) ?events.Backend {
        return self.sessionAt(self.active).backend;
    }

    pub fn activeSource(self: *const Conversation) ?u32 {
        return self.sessionAt(self.active).source;
    }

    pub fn newMenu(self: *Conversation, c: *ui.Context, locale: Locale, in_sidebar: bool) bool {
        return session_list.newMenu(self, c, locale, in_sidebar);
    }

    /// Draws the session list. Returns true when the caller should reveal/select this pane.
    pub fn sidebar(self: *Conversation, c: *ui.Context, locale: Locale) bool {
        return session_list.sidebar(self, c, locale);
    }

    /// Draws the active local transcript and its editable composer into the caller's remaining area.
    pub fn view(self: *Conversation, c: *ui.Context, locale: Locale, sources: composer.Sources) ?@import("app_menu.zig").Command {
        return presentation.draw(self, c, locale, sources);
    }

    pub fn sessionAt(self: *const Conversation, index: usize) *const Session {
        return if (index == 0) &self.first else &self.sessions.items[index - 1];
    }

    pub fn sessionAtMut(self: *Conversation, index: usize) *Session {
        return if (index == 0) &self.first else &self.sessions.items[index - 1];
    }
};

test {
    _ = @import("conversation_test.zig");
}
