//! Bounded, merge-on-save local conversation history.
const std = @import("std");
const shell = @import("autocode_shell");
const agent = @import("autocode_transcript");
const events = @import("autocode_agent_events");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const file_name = "conversation-history.json";
const version = 1;
const max_file_bytes = 16 * 1024 * 1024;
const max_sessions = 256;
const max_entries = 4096;
const max_text_bytes = 4 * 1024 * 1024;
const max_id_bytes = 32;

const PersistSession = struct {
    id: []const u8,
    backend: ?events.Backend = null,
    source: ?u32 = null,
    model: ?events.ModelChoice = null,
    effort: ?events.Effort = null,
    deny_requests: bool = false,
    omp_permission: events.OmpPermission = .ask,
    title: ?[]const u8 = null,
    pinned: bool = false,
    draft: []const u8 = "",
    native_id: ?[]const u8 = null,
    entries: []const agent.Record = &.{},
    saved: []const usize = &.{},
};

const Root = struct {
    version: u32,
    sessions: []const PersistSession = &.{},
};

const Baseline = struct { id: u128, fingerprint: u64 };

pub const History = struct {
    allocator: Allocator,
    io: Io,
    dir: Dir,
    baseline: std.ArrayList(Baseline) = .empty,
    loaded: bool = false,

    pub fn init(allocator: Allocator, io: Io, dir: Dir) History {
        return .{ .allocator = allocator, .io = io, .dir = dir };
    }

    pub fn deinit(self: *History) void {
        self.baseline.deinit(self.allocator);
        self.* = undefined;
    }

    /// Reads and validates the file, then restores only ordinary local sessions.
    /// Replay sessions are deliberately never imported into this store.
    pub fn load(self: *History, chat: *shell.Conversation) !void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const root = try readRoot(self.io, self.dir, arena.allocator());
        try validateRoot(root);
        defer chat.select(0);
        for (root.sessions) |record| {
            const index = try chat.newSession(record.backend);
            const session = chat.sessionAtMut(index);
            session.tab_open = false;
            try restore(session, record, self.allocator);
            try self.baseline.append(self.allocator, .{ .id = session.history_id.?, .fingerprint = fingerprint(record) });
        }
        self.loaded = true;
    }

    /// Merges changed rows into a freshly-read file, preserving rows written by other windows.
    pub fn save(self: *History, chat: *shell.Conversation) !void {
        if (!self.loaded) return error.HistoryUnavailable;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const file_lock = @import("zigui_base").file_lock;
        const lock = try file_lock.acquire(self.io, self.dir, "conversation-history.lock");
        defer lock.close(self.io);
        const root = try readRoot(self.io, self.dir, a);
        try validateRoot(root);
        var rows: std.ArrayList(PersistSession) = .empty;
        try rows.appendSlice(a, root.sessions);
        var next: std.ArrayList(Baseline) = .empty;
        errdefer next.deinit(self.allocator);
        var changed = false;
        for (0..chat.sessions.items.len + 1) |i| {
            const session = chat.sessionAtMut(i);
            const id = session.history_id orelse blk: {
                if (session.deleted or session.kind != .local or (!session.pinned and session.title_override == null and
                    session.transcript.transcript().len == 0 and session.draft.text().len == 0)) continue;
                var generated: u128 = undefined;
                self.io.random(std.mem.asBytes(&generated));
                session.history_id = generated;
                break :blk generated;
            };
            if (session.kind != .local) continue;
            const old = findRow(rows.items, id);
            const base = findBaseline(self.baseline.items, id);
            if (session.deleted) {
                if (old) |at| {
                    if (base == null or base.?.fingerprint != fingerprint(rows.items[at])) return error.HistoryConflict;
                    _ = rows.orderedRemove(at);
                    changed = true;
                }
                continue;
            }
            const record = try snapshot(a, session, id);
            const hash = fingerprint(record);
            if (base == null or base.?.fingerprint != hash) {
                if (base) |prior| {
                    const at = old orelse return error.HistoryConflict;
                    if (fingerprint(rows.items[at]) != prior.fingerprint) return error.HistoryConflict;
                    _ = rows.orderedRemove(at);
                } else if (old != null) return error.HistoryConflict;
                try rows.append(a, record);
                changed = true;
            }
            try next.append(self.allocator, .{ .id = id, .fingerprint = hash });
        }
        if (!changed) {
            next.deinit(self.allocator);
            return;
        }
        const output: Root = .{ .version = version, .sessions = rows.items };
        try validateRoot(output);
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, output, .{});
        if (bytes.len >= max_file_bytes) {
            self.allocator.free(bytes);
            return error.HistoryTooLarge;
        }
        defer self.allocator.free(bytes);
        var atomic = try self.dir.createFileAtomic(self.io, file_name, .{ .replace = true });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, bytes);
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);

        self.baseline.deinit(self.allocator);
        self.baseline = next;
    }

    fn snapshot(a: Allocator, session: *const ChatSession, id: u128) !PersistSession {
        const id_text = try std.fmt.allocPrint(a, "{x:0>32}", .{id});
        const entries = try a.alloc(agent.Record, session.transcript.transcript().len);
        for (session.transcript.transcript(), entries) |*entry, *dst| {
            dst.* = entry.record();
        }
        return .{
            .id = id_text,
            .backend = session.backend,
            .source = session.source,
            .model = session.model,
            .effort = session.effort,
            .deny_requests = session.deny_requests,
            .omp_permission = session.omp_permission,
            .title = session.title_override,
            .pinned = session.pinned,
            .draft = session.draft.text(),
            .native_id = session.native_id,
            .entries = entries,
            .saved = session.saved.items,
        };
    }
};

const ChatSession = @FieldType(shell.Conversation, "first");

fn restore(session: *ChatSession, row: PersistSession, allocator: Allocator) !void {
    session.history_id = try parseId(row.id);
    session.pinned = row.pinned;
    session.source = row.source;
    session.effort = row.effort;
    session.inherited_effort = null;
    session.deny_requests = row.deny_requests;
    session.omp_permission = row.omp_permission;
    if (row.model) |model| {
        const id = try allocator.dupe(u8, model.id);
        errdefer allocator.free(id);
        session.model = .{ .id = id, .provider = if (model.provider) |provider| try allocator.dupe(u8, provider) else null };
    }
    try session.draft.setText(row.draft);
    if (row.title) |title| session.title_override = try allocator.dupe(u8, title);
    if (row.native_id) |id| session.native_id = try allocator.dupe(u8, id);
    for (row.entries) |entry| try session.transcript.restoreEntry(entry);
    try session.saved.appendSlice(allocator, row.saved);
}

fn findRow(rows: []const PersistSession, id: u128) ?usize {
    for (rows, 0..) |row, index| if ((parseId(row.id) catch unreachable) == id) return index;
    return null;
}
fn findBaseline(rows: []const Baseline, id: u128) ?Baseline {
    for (rows) |row| if (row.id == id) return row;
    return null;
}

fn readRoot(io: Io, dir: Dir, a: Allocator) !Root {
    const info = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .version = version },
        else => return err,
    };
    if (info.kind != .file or info.size > max_file_bytes) return error.InvalidHistory;
    const file = try dir.openFile(io, file_name, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(max_file_bytes));
    return std.json.parseFromSliceLeaky(Root, a, bytes, .{});
}

fn validateRoot(root: Root) !void {
    if (root.version != version or root.sessions.len > max_sessions) return error.InvalidHistory;
    var total: usize = 0;
    for (root.sessions, 0..) |row, i| {
        const id = try parseId(row.id);
        if (findRow(root.sessions[0..i], id) != null) return error.InvalidHistory;
        if (row.entries.len > max_entries or row.saved.len > row.entries.len or !validText(row.draft, max_text_bytes)) return error.InvalidHistory;
        if (row.title) |title| if (!validText(title, 256) or std.mem.indexOfAny(u8, title, "\r\n") != null) return error.InvalidHistory;
        if (row.native_id) |value| if (!validText(value, 512)) return error.InvalidHistory;
        if (row.source == 0 or (row.backend == null and row.source != null)) return error.InvalidHistory;
        if (row.model) |model| {
            if (row.backend == null or model.id.len == 0 or !validText(model.id, 512)) return error.InvalidHistory;
            if ((row.source == null) != (model.provider != null)) return error.InvalidHistory;
            if (model.provider) |provider| if (provider.len == 0 or !validText(provider, 512)) return error.InvalidHistory;
        }
        if (row.omp_permission != .ask and row.backend != .omp) return error.InvalidHistory;
        if (row.effort != null and row.backend != .omp and row.backend != .embedded) return error.InvalidHistory;
        if (row.backend == .embedded and (row.native_id != null or (row.model != null and row.source == null)))
            return error.InvalidHistory;
        var transcript_bytes: usize = 0;
        for (row.entries) |entry| {
            if (entry.text.len > max_text_bytes - transcript_bytes or !std.unicode.utf8ValidateSlice(entry.text)) return error.InvalidHistory;
            transcript_bytes += entry.text.len;
        }
        total += transcript_bytes + row.draft.len;
        if (total > max_file_bytes) return error.HistoryTooLarge;
        var seen: std.StaticBitSet(max_entries) = .empty;
        for (row.saved) |index| {
            if (index >= row.entries.len or seen.isSet(index)) return error.InvalidHistory;
            switch (row.entries[index].kind) {
                .user, .assistant => {},
                else => return error.InvalidHistory,
            }
            seen.set(index);
        }
    }
}

fn parseId(text: []const u8) !u128 {
    if (text.len != max_id_bytes) return error.InvalidHistory;
    for (text) |ch| if (!std.ascii.isHex(ch) or std.ascii.isUpper(ch)) return error.InvalidHistory;
    return std.fmt.parseInt(u128, text, 16) catch error.InvalidHistory;
}
fn fingerprint(row: PersistSession) u64 {
    var hash = std.hash.Wyhash.init(0);
    std.hash.autoHashStrat(&hash, row, .DeepRecursive);
    return hash.final();
}

fn validText(text: []const u8, limit: usize) bool {
    return text.len <= limit and std.unicode.utf8ValidateSlice(text) and std.mem.indexOfScalar(u8, text, 0) == null;
}

test "local chat history keeps legacy engines and expired approvals separate from embedded" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const fixture =
        \\{"version":1,"sessions":[
        \\{"id":"00000000000000000000000000000001","backend":"pi","draft":"pi"},
        \\{"id":"00000000000000000000000000000002","backend":"omp","omp_permission":"auto"},
        \\{"id":"00000000000000000000000000000003","backend":"dsh","source":7},
        \\{"id":"00000000000000000000000000000004","backend":"embedded","source":7,
        \\"model":{"id":"fixture"},"entries":[{"kind":"permission","text":"read","status":"pending"}]}]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = file_name, .data = fixture });
    var history = History.init(t.allocator, t.io, tmp.dir);
    defer history.deinit();
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    try history.load(&chat);
    for ([_]events.Backend{ .pi, .omp, .dsh, .embedded }, 1..) |engine, i|
        try t.expectEqual(engine, chat.sessionAt(i).backend.?);
    try t.expectEqualStrings("pi", chat.sessionAt(1).draft.text());
    try t.expectEqual(events.OmpPermission.auto, chat.sessionAt(2).omp_permission);
    try t.expectEqual(7, chat.sessionAt(3).source.?);
    const restored = chat.sessionAt(4);
    try t.expectEqualStrings("fixture", restored.model.?.id);
    try t.expect(restored.transcript.transcript()[0].permission.status == .expired);
}

test "local chat history refuses malformed input without replacing it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = file_name, .data = "{\"version\":1,\"sessions\":[{\"id\":\"x\"}]}" });
    var history = History.init(t.allocator, t.io, tmp.dir);
    defer history.deinit();
    var chat = shell.Conversation.init(t.allocator);
    defer chat.deinit();
    try t.expectError(error.InvalidHistory, history.load(&chat));
    try t.expectError(error.HistoryUnavailable, history.save(&chat));
}

test "local chat history retains concurrent additions and honors deletions" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var a = History.init(t.allocator, t.io, tmp.dir);
    defer a.deinit();
    var b = History.init(t.allocator, t.io, tmp.dir);
    defer b.deinit();
    var first = shell.Conversation.init(t.allocator);
    defer first.deinit();
    var second = shell.Conversation.init(t.allocator);
    defer second.deinit();
    try a.load(&first);
    try b.load(&second);
    try first.first.transcript.addLocal("Saved message");
    first.first.backend = .omp;
    first.first.omp_permission = .accept_edits;
    try first.first.toggleSaved(0);
    first.first.pinned = true;
    try first.first.draft.setText("Unsent draft");
    try a.save(&first);
    try second.first.transcript.addLocal("Other window");
    try b.save(&second);
    var reader = History.init(t.allocator, t.io, tmp.dir);
    defer reader.deinit();
    var restored = shell.Conversation.init(t.allocator);
    defer restored.deinit();
    try reader.load(&restored);
    try t.expectEqual(@as(usize, 2), restored.sessions.items.len);
    restored.hideEmptyInitialTab();
    try t.expect(!restored.first.tab_open);
    restored.select(1);
    try t.expectEqual(@as(usize, 0), try restored.newSession(.omp));
    try t.expect(restored.activeBackend() == .omp);
    restored.closeTab(1);
    const saved = restored.sessionAt(1);
    try t.expect(saved.pinned and !saved.tab_open);
    try t.expectEqual(events.OmpPermission.accept_edits, saved.omp_permission);
    try t.expectEqualStrings("Unsent draft", saved.draft.text());
    try t.expectEqualStrings("Saved message", saved.transcript.transcript()[saved.saved.items[0]].text());
    restored.delete(1);
    try reader.save(&restored);
    try a.save(&first);
    try first.first.draft.setText("Conflicting edit");
    try t.expectError(error.HistoryConflict, a.save(&first));
}
