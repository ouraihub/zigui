//! UI-thread document synchronization, pull scheduling and editor request submission.
const std = @import("std");
const base = @import("zigui_base");
const settings = @import("autocode_settings");
const View = @import("autocode_language_contract").State;
const uri = @import("../protocol/uri.zig");
const lsp = @import("../session/session.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;
const Results = @import("results.zig").Results;

/// Borrowed inputs for one frame; the session copies document data during selection.
pub const Frame = struct {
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

/// Tracks the generation queued to the live session, independently of UI revisions.
pub const Document = struct {
    synced: ?u64 = null,
    pull_generation: ?u64 = null,
    pull_due: u64 = 0,

    /// Clear results and send an immutable snapshot before requests for a new generation.
    pub fn send(
        self: *Document,
        results: *Results,
        view: *View,
        ctx: Frame,
        server: settings.server_registry.Resolved,
        session: *lsp.Session,
        root: []const u8,
    ) !void {
        results.clear(view);
        self.pull_due = ctx.now_ms +| ctx.diagnostics_pull_ms;
        const path = ctx.path orelse return;
        const text = ctx.text orelse return;
        const absolute = try Dir.path.join(ctx.gpa, &.{ root, path });
        defer ctx.gpa.free(absolute);
        const url = try uri.fromPath(ctx.gpa, absolute);
        defer ctx.gpa.free(url);
        try session.select(.{
            .uri = url,
            .text = text,
            .language_id = server.language_id,
            .generation = ctx.generation,
        });
        self.synced = ctx.generation;
    }

    /// Debounce diagnostic pulls, including refresh requests from the server.
    pub fn schedulePull(
        self: *Document,
        view: *View,
        ctx: Frame,
        session: *lsp.Session,
        refresh: bool,
    ) void {
        if (ctx.diagnostics_pull and refresh) {
            self.pull_generation = null;
            self.pull_due = ctx.now_ms +| ctx.diagnostics_pull_ms;
        }
        if (!ctx.diagnostics_pull or view.status != .ready or self.synced != ctx.generation or
            self.pull_generation == ctx.generation) return;
        if (ctx.now_ms < self.pull_due) {
            view.wake_after_ms = @intCast(self.pull_due - ctx.now_ms);
            return;
        }
        self.pull_generation = ctx.generation;
        session.assist(ctx.generation, .{
            .kind = .pull,
            .position = .{},
            .token = ctx.generation,
            .revision = ctx.revision orelse 0,
        }) catch return;
    }

    /// Drain editor intents once per frame. Only current revisions reach the session.
    pub fn submit(
        self: *Document,
        results: *Results,
        view: *View,
        ctx: Frame,
        active: ?*lsp.Session,
        root: ?[]const u8,
    ) void {
        const foreground = view.assist_request;
        const format = view.format_request;
        const document = view.document_requests;
        view.assist_request = null;
        view.format_request = null;
        view.document_requests = @splat(null);
        const requests = [_]?View.AssistRequest{ foreground, format } ++ document;
        const ready = ctx.revision != null and ctx.text != null and view.status == .ready;
        if (active) |session| if (ready) {
            if (self.synced != ctx.generation) {
                const server = ctx.server orelse return;
                self.send(results, view, ctx, server, session, root.?) catch {
                    for (requests) |item| {
                        const request = item orelse continue;
                        if (ctx.revision == request.revision) results.assistFailed(view, request);
                    }
                    ctx.waker.wake();
                    return;
                };
                if (ctx.diagnostics_pull) ctx.waker.wake();
            }
            for (requests) |item| {
                const request = item orelse continue;
                if (ctx.revision != request.revision) continue;
                const parent = if (request.kind == .format) blk: {
                    const pending = ctx.format_trace orelse break :blk null;
                    break :blk if (pending.token == request.token) pending.parent else null;
                } else null;
                session.assistWithParent(ctx.generation, request, parent) catch {
                    results.assistFailed(view, request);
                    ctx.waker.wake();
                };
            }
        };
        const point = view.definition orelse return;
        view.definition = null;
        const session = active orelse return;
        const gen = self.synced orelse return;
        if (ctx.generation != gen) return;
        view.notice = null;
        session.definition(gen, .{ .line = point.line, .character = point.character }) catch {
            view.notice = .failed;
        };
        ctx.waker.wake();
    }
};
