//! Per-session transcripts, drafts, and host intents.
const std = @import("std");
const ui = @import("zigui_ui");
const agent = @import("autocode_transcript");
const codex_replay = agent.codex_replay;
const session_list = @import("sessions/sidebar.zig");
const presentation = @import("transcript/view.zig");
const composer = @import("composer/input.zig");
const model_picker = @import("models/picker.zig");
const model_catalog = @import("models/catalog.zig");
const Provider = @import("zigui_model_services_view").catalog.Provider;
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
    model: ?events.ModelChoice = null,
    effort: ?events.Effort = null,
    // Inherited effort can only apply after choosing a model with a matching capability.
    inherited_effort: ?events.Effort = null,
    deny_requests: bool = false,
    omp_permission: events.OmpPermission = .ask,
    source_failed: bool = false,
    model_rejected: bool = false,
    missing_backend: bool = false,
    retry_enabled: bool = false,
    reveal_end: bool = false,
    dictation_failed: bool = false,
    title_override: ?[]const u8 = null,
    pinned: bool = false,
    deleted: bool = false,
    tab_open: bool = true,
    native_id: ?[]const u8 = null,
    history_id: ?u128 = null,
    saved: std.ArrayList(usize) = .empty,
    reveal_message: ?usize = null,

    fn init(allocator: Allocator) Session {
        return .{ .draft = .init(allocator), .transcript = .init(allocator) };
    }

    fn freeModel(model: events.ModelChoice, a: Allocator) void {
        a.free(model.id);
        if (model.provider) |provider| a.free(provider);
    }

    fn copyModel(model: events.ModelChoice, a: Allocator) Allocator.Error!events.ModelChoice {
        const id = try a.dupe(u8, model.id);
        errdefer a.free(id);
        return .{ .id = id, .provider = if (model.provider) |p| try a.dupe(u8, p) else null };
    }

    fn sameModel(a: events.ModelChoice, b: events.ModelChoice) bool {
        return std.mem.eql(u8, a.id, b.id) and if (a.provider) |provider|
            if (b.provider) |other| std.mem.eql(u8, provider, other) else false
        else
            b.provider == null;
    }

    fn deinit(self: *Session) void {
        self.transcript.deinit();
        if (self.model) |model| freeModel(model, self.draft.allocator);
        if (self.title_override) |title| self.draft.allocator.free(title);
        if (self.native_id) |id| self.draft.allocator.free(id);
        self.saved.deinit(self.draft.allocator);
        self.draft.deinit();
        self.* = undefined;
    }
    pub fn toggleSaved(self: *Session, index: usize) Allocator.Error!void {
        if (std.mem.indexOfScalar(usize, self.saved.items, index)) |at| {
            _ = self.saved.orderedRemove(at);
        } else try self.saved.append(self.draft.allocator, index);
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
    first_reserved: bool = false,
    sessions: std.ArrayList(Session) = .empty,
    active: usize = 0,
    search: ui.EditBuffer,
    default_backend: ?events.Backend = null,
    /// Visibility of Pi, OMP, and DSH in the new-chat menu. Local notes remain available.
    enabled_backends: [3]bool = .{ true, true, true },
    deny_requests: [3]bool = @splat(false),
    compact_transcript: bool = false,
    markdown_resources: ?@import("../editor/markdown/actions.zig").Resources = null,
    compact_model_picker: bool = false,
    dictation: bool = false,
    dictation_target: ?ui.Id = null,
    default_effort: enum { last_used, off, minimal, low, medium, high, xhigh, max } = .last_used,
    last_effort: [3]?events.Effort = @splat(null),
    sources: [3]?u32 = @splat(null),
    sidebar_menu: bool = false,
    central_menu: bool = false,
    open_services: bool = false,
    icons: ?*ui.SvgCache = null,
    /// The host projects its execution gate; opening a chat never starts a process.
    agent_availability: AgentAvailability = .missing_directory,
    running: ?Run = null,
    intent: ?Intent = null,
    submit: ui.TextFieldSubmit = .enter,
    model_popup: model_picker.State,
    model_popup_session: ?usize = null,
    native_models: events.Catalog = .idle,
    model_refresh: bool = false,
    model_favorites: std.ArrayList(Favorite) = .empty,
    history_unavailable: bool = false,
    history_ui: @import("sessions/history.zig").State = .{},

    const Favorite = struct { backend: events.Backend, source: ?u32, choice: events.ModelChoice };

    pub const AgentAvailability = enum { ready, restricted_workspace, missing_directory, engine_busy, unavailable };
    pub const Run = struct { session: usize, turn: u64, stopping: bool = false, started_ms: ?u64 = null };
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
            .model_popup = model_picker.State.init(gpa),
        };
    }

    pub fn deinit(self: *Conversation) void {
        for (self.sessions.items) |*session| session.deinit();
        self.sessions.deinit(self.allocator);
        self.first.deinit();
        self.search.deinit();
        self.history_ui.deinit();
        self.model_popup.deinit();
        for (self.model_favorites.items) |favorite| Session.freeModel(favorite.choice, self.allocator);
        self.model_favorites.deinit(self.allocator);
        self.* = undefined;
    }

    pub const Submission = struct {
        backend: events.Backend,
        source: ?u32,
        model: ?events.ModelChoice,
        effort: ?events.Effort,
        omp_permission: events.OmpPermission,
        prompt: []const u8,
    };

    /// Borrows the prompt until the host commits the submission or changes the draft.
    pub fn submission(self: *Conversation, index: usize, retry: bool) ?Submission {
        if (self.running != null or self.agent_availability != .ready) return null;
        const session = self.sessionAt(index);
        const prompt = if (retry) session.transcript.lastPrompt() else std.mem.trim(u8, session.draft.text(), " \t\r\n");
        if (prompt.len == 0 or (retry and !session.retry_enabled)) return null;
        return .{
            .backend = session.backend orelse return null,
            .source = session.source,
            .model = session.model,
            .effort = if (session.backend == .omp and session.source == null and session.model == null) null else session.effort,
            .omp_permission = if (session.deny_requests) .ask else session.omp_permission,
            .prompt = prompt,
        };
    }

    /// Records the prompt once, even if the child later fails to start. Retrying does not
    /// duplicate the prompt or clear edits made since the failed attempt.
    pub fn begin(self: *Conversation, index: usize, prompt: []const u8, retry: bool) agent.Session.Error!Run {
        const session = self.sessionAtMut(index);
        const turn = if (retry) try session.transcript.retry() else try session.transcript.begin(prompt);
        if (!retry) session.draft.setText("") catch unreachable;
        session.submit_failed = false;
        session.source_failed = false;
        session.model_rejected = false;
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

    /// The engine rejected or did not confirm the selected options before prompting.
    pub fn modelRejected(self: *Conversation, index: usize) void {
        self.sessionAtMut(index).model_rejected = true;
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

    pub fn select(self: *Conversation, index: usize) void {
        if (index == 0) self.first_reserved = false;
        self.active = index;
        self.sessionAtMut(index).tab_open = true;
        self.model_popup.open = false;
        self.model_popup.visible = false;
        self.model_refresh = false;
        self.dictation_target = null;
    }

    /// After loading history, reserve the unused inline slot for the first explicit chat.
    pub fn hideEmptyInitialTab(self: *Conversation) void {
        const first = &self.first;
        if (first.kind != .local or first.backend != null or first.history_id != null or
            first.deleted or first.pinned or first.title_override != null or
            first.transcript.transcript().len != 0 or first.draft.text().len != 0) return;
        first.tab_open = false;
        self.first_reserved = true;
    }

    pub fn closeTab(self: *Conversation, index: usize) void {
        self.sessionAtMut(index).tab_open = false;
        if (index != self.active) return;
        self.model_popup.open = false;
        self.model_popup.visible = false;
        self.model_refresh = false;
        self.dictation_target = null;
        for (index + 1..self.sessions.items.len + 1) |i| {
            if (self.sessionAt(i).tab_open) return self.select(i);
        }
        var i = index;
        while (i > 0) {
            i -= 1;
            if (self.sessionAt(i).tab_open) return self.select(i);
        }
    }

    pub fn setNativeId(self: *Conversation, index: usize, id: []const u8) Allocator.Error!void {
        const session = self.sessionAtMut(index);
        const owned = try self.allocator.dupe(u8, id);
        if (session.native_id) |old| self.allocator.free(old);
        session.native_id = owned;
    }

    pub fn fork(self: *Conversation, index: usize) !void {
        var copy = Session.init(self.allocator);
        errdefer copy.deinit();
        const original = self.sessionAt(index);
        copy.backend = original.backend;
        copy.source = original.source;
        copy.effort = original.effort;
        copy.deny_requests = original.deny_requests;
        copy.omp_permission = original.omp_permission;
        if (original.model) |model| copy.model = try Session.copyModel(model, self.allocator);
        if (original.title_override) |title| copy.title_override = try self.allocator.dupe(u8, title);
        for (original.transcript.transcript()) |*entry| try copy.transcript.restoreEntry(entry.record());
        try self.sessions.append(self.allocator, copy);
        self.select(self.sessions.items.len);
    }

    /// Leave stable indices for navigation and in-flight worker events.
    pub fn delete(self: *Conversation, index: usize) void {
        self.closeTab(index);
        const session = self.sessionAtMut(index);
        const id = session.history_id;
        session.deinit();
        session.* = Session.init(self.allocator);
        session.history_id = id;
        session.deleted = true;
        session.tab_open = false;
    }

    /// Creates a chat with a fixed backend. Null is a local note, not an Agent.
    pub fn newSession(self: *Conversation, backend: ?events.Backend) Allocator.Error!usize {
        const id = if (self.first_reserved) 0 else self.sessions.items.len + 1;
        if (!self.first_reserved) {
            try self.sessions.append(self.allocator, Session.init(self.allocator));
        }
        const session = self.sessionAtMut(id);
        session.backend = backend;
        if (backend) |engine| {
            const index = @backingInt(engine);
            session.source = self.sources[index];
            session.deny_requests = self.deny_requests[index];
            if (engine == .omp) session.inherited_effort = switch (self.default_effort) {
                .last_used => self.last_effort[index],
                .off => .off,
                .minimal => .minimal,
                .low => .low,
                .medium => .medium,
                .high => .high,
                .xhigh => .xhigh,
                .max => .max,
            };
        }
        self.select(id);
        return id;
    }

    pub fn activeBackend(self: *const Conversation) ?events.Backend {
        return self.sessionAt(self.active).backend;
    }

    /// Only a send/retry carries launch settings; its session need not be the active tab.
    pub fn pendingSubmission(self: *Conversation) ?Submission {
        return switch (self.intent orelse return null) {
            .send => |index| self.submission(index, false),
            .retry => |index| self.submission(index, true),
            else => null,
        };
    }

    /// Draws the model picker with read-only catalog entries. All settings stay per chat.
    pub fn drawModels(self: *Conversation, c: *ui.Context, locale: Locale, providers: []const Provider, disabled: bool) void {
        const session = self.sessionAtMut(self.active);
        if (self.model_popup_session != self.active) {
            self.model_popup.deinit();
            self.model_popup = model_picker.State.init(self.allocator);
            self.model_popup_session = self.active;
        }
        const backend = session.backend orelse return;
        const provider: ?Provider = if (session.source) |id| found: {
            for (providers) |p| if (p.id == id) break :found p;
            break :found null;
        } else null;
        var favorites: std.ArrayList(events.ModelChoice) = .empty;
        for (self.model_favorites.items) |entry| {
            if (entry.backend == backend and entry.source == session.source)
                favorites.append(c.alloc(), entry.choice) catch @panic("model favorites allocation");
        }
        const intent = model_picker.draw(c, &self.model_popup, .{
            .locale = locale,
            .backend = backend,
            .icons = .{ .cache = self.icons },
            .native = if (session.source != null) .failed else self.native_models,
            .managed = provider,
            .selection = session.model,
            .effort = session.effort,
            .permission = session.omp_permission,
            .deny_requests = session.deny_requests,
            .permission_locked = self.agent_availability == .restricted_workspace,
            .favorites = favorites.items,
            .compact = self.compact_model_picker,
            .disabled = disabled or (session.source != null and (provider == null or
                !provider.?.enabled or provider.?.lines.len == 0 or
                provider.?.enabledKeyCount() == 0)) or (session.source == null and backend != .omp),
        }) orelse return;
        self.applyModelIntent(session, backend, provider, intent) catch {
            session.submit_failed = true;
        };
        c.changed = true;
    }

    fn applyModelIntent(self: *Conversation, session: *Session, backend: events.Backend, provider: ?Provider, intent: model_picker.Intent) Allocator.Error!void {
        switch (intent) {
            .refresh => self.model_refresh = true,
            .permission => |mode| {
                // The running worker owns its launch settings; this applies to the next turn.
                if (backend == .omp and !session.deny_requests and self.agent_availability != .restricted_workspace)
                    session.omp_permission = mode;
            },
            .pick => |picked| {
                const next = if (picked) |choice| try Session.copyModel(choice, self.allocator) else null;
                if (session.model) |previous| Session.freeModel(previous, self.allocator);
                session.model = next;
                session.source_failed = false;
                session.model_rejected = false;
                if (session.effort) |effort| {
                    if (effortMask(provider, self.native_models, next) & effortBit(effort) == 0)
                        session.effort = null;
                }
                if (backend == .omp and session.effort == null) if (session.inherited_effort) |effort| {
                    if (next != null and effortMask(provider, self.native_models, next) & effortBit(effort) != 0)
                        session.effort = effort;
                };
            },
            .effort => |picked| {
                if (picked) |effort| {
                    if (backend != .omp or effortMask(provider, self.native_models, session.model) & effortBit(effort) == 0) return;
                }
                session.effort = picked;
                session.inherited_effort = null;
                self.last_effort[@backingInt(backend)] = picked;
                session.model_rejected = false;
            },
            .favorite => |picked| {
                for (self.model_favorites.items, 0..) |favorite, index| {
                    if (favorite.backend == backend and favorite.source == session.source and
                        Session.sameModel(favorite.choice, picked))
                    {
                        Session.freeModel(self.model_favorites.swapRemove(index).choice, self.allocator);
                        return;
                    }
                }
                const choice = try Session.copyModel(picked, self.allocator);
                errdefer Session.freeModel(choice, self.allocator);
                try self.model_favorites.append(self.allocator, .{
                    .backend = backend,
                    .source = session.source,
                    .choice = choice,
                });
            },
        }
    }

    fn effortBit(effort: events.Effort) u8 {
        return @as(u8, 1) << @backingInt(effort);
    }

    fn effortMask(provider: ?Provider, native: events.Catalog, choice: ?events.ModelChoice) u8 {
        const row = model_catalog.selectedRow(.{ .locale = .en, .backend = .omp, .managed = provider, .native = native, .selection = choice }) orelse return 0;
        return row.efforts;
    }

    pub fn newMenu(self: *Conversation, c: *ui.Context, locale: Locale, in_sidebar: bool) bool {
        return session_list.newMenu(self, c, locale, in_sidebar);
    }

    /// Draws the session list. Returns true when the caller should reveal/select this pane.
    pub fn sidebar(self: *Conversation, c: *ui.Context, locale: Locale) bool {
        return session_list.sidebar(self, c, locale);
    }

    /// Draws the active local transcript and its editable composer into the caller's remaining area.
    pub fn view(self: *Conversation, c: *ui.Context, locale: Locale, sources: composer.Sources) ?@import("../menus/app_menu.zig").Command {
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
