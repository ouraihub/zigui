//! Versioned UTF-8 JSON under the portable config directory. A per-root
//! advisory lease prevents windows from overwriting each other's recovery data.
const std = @import("std");
const builtin = @import("builtin");
const project = @import("autocode_project");
const files = project.editor_file;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

pub const max_drafts = 12;
const max_json = 6 * files.max_bytes * max_drafts + 128 * 1024;
const private_permissions: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
const session_name = "workspace-startup.json";

pub const Startup = struct {
    version: u8 = 1,
    last_workspace: ?[]const u8 = null,
    session_root: ?[]const u8 = null,
    selected: ?[]const u8 = null,
    document_open: bool = false,
    pane: enum { conversation, document, launchpad } = .conversation,
};

pub const Draft = struct {
    path: []const u8,
    text: []const u8,
    base: files.Digest,
    bom: bool,
    crlf: bool,
};

const Journal = struct { version: u8 = 1, drafts: []const Draft = &.{} };

pub fn samePath(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.os.windows.eqlIgnoreCaseWtf8(a, b) else std.mem.eql(u8, a, b);
}

pub fn loadStartup(gpa: Allocator, io: Io, dir: Dir) !?std.json.Parsed(Startup) {
    const state = try load(Startup, gpa, io, dir, session_name, 64 * 1024) orelse return null;
    errdefer state.deinit();
    const data = state.value;
    if (!validStartup(data)) return error.InvalidStartupState;
    return state;
}

pub fn saveStartup(io: Io, dir: Dir, data: Startup) !void {
    if (!validStartup(data)) return error.InvalidStartupState;
    try write(io, dir, session_name, data);
}

fn validStartup(data: Startup) bool {
    if (data.version != 1) return false;
    if (data.last_workspace) |root| if (!files.validRoot(root)) return false;
    if (data.session_root) |root| if (!files.validRoot(root)) return false;
    if (data.selected) |path| if (data.session_root == null or !files.validRelative(path)) return false;
    return !data.document_open or data.selected != null;
}

pub const Lease = struct {
    handle: Io.File,
    journal_name: [64 + ".drafts.json".len]u8,

    pub fn open(io: Io, dir: Dir, root: []const u8) !Lease {
        if (!files.validRoot(root)) return error.InvalidPath;
        const hash = std.fmt.bytesToHex(files.digest(root), .lower);
        var lock_buf: [64 + ".drafts.lock".len]u8 = undefined;
        const lock = try std.fmt.bufPrint(&lock_buf, "{s}.drafts.lock", .{hash});
        const handle = dir.createFile(io, lock, .{
            .read = true,
            .exclusive = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_permissions,
            .resolve_beneath = true,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => dir.openFile(io, lock, .{
                .mode = .read_write,
                .follow_symlinks = false,
                .allow_directory = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .resolve_beneath = true,
            }) catch |open_err| switch (open_err) {
                error.WouldBlock => return error.WorkspaceBusy,
                else => return open_err,
            },
            else => return err,
        };
        errdefer handle.close(io);
        if ((try handle.stat(io)).kind != .file) return error.InvalidRecoveryState;
        var lease: Lease = .{ .handle = handle, .journal_name = undefined };
        @memcpy(lease.journal_name[0..64], &hash);
        @memcpy(lease.journal_name[64..], ".drafts.json");
        return lease;
    }

    pub fn close(self: Lease, io: Io) void {
        self.handle.close(io);
    }

    pub fn read(self: Lease, gpa: Allocator, io: Io, dir: Dir) !?std.json.Parsed(Journal) {
        const parsed = try load(Journal, gpa, io, dir, &self.journal_name, max_json) orelse return null;
        errdefer parsed.deinit();
        if (parsed.value.version != 1 or parsed.value.drafts.len > max_drafts) return error.InvalidRecoveryState;
        for (parsed.value.drafts, 0..) |draft, i| {
            if (!files.validRelative(draft.path) or !files.validText(draft.text) or
                std.mem.indexOfScalar(u8, draft.text, '\r') != null) return error.InvalidRecoveryState;
            const extras = @as(usize, if (draft.bom) 3 else 0) + (if (draft.crlf) std.mem.count(u8, draft.text, "\n") else 0);
            if (extras > files.max_bytes - draft.text.len) return error.InvalidRecoveryState;
            for (parsed.value.drafts[0..i]) |prior| if (samePath(prior.path, draft.path)) return error.InvalidRecoveryState;
        }
        return parsed;
    }

    pub fn publish(self: Lease, io: Io, dir: Dir, drafts: []const Draft) !void {
        if (drafts.len == 0) {
            dir.deleteFile(io, &self.journal_name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        } else try write(io, dir, &self.journal_name, Journal{ .drafts = drafts });
    }
};

fn write(io: Io, dir: Dir, name: []const u8, value: anytype) !void {
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = private_permissions });
    defer atomic.deinit(io);
    var buffer: [8192]u8 = undefined;
    var writer = atomic.file.writerStreaming(io, &buffer);
    try std.json.Stringify.value(value, .{}, &writer.interface);
    try writer.interface.flush();
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn load(comptime T: type, gpa: Allocator, io: Io, dir: Dir, name: []const u8, limit: usize) !?std.json.Parsed(T) {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file or stat.size > limit) return error.InvalidRecoveryState;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidRecoveryState;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(gpa, .limited(limit));
    defer gpa.free(bytes);
    return try std.json.parseFromSlice(T, gpa, bytes, .{ .allocate = .alloc_always, .max_value_len = files.max_bytes });
}

test "crash recovery survives handle release and never shares a writer" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = t.allocator;
    const io = t.io;
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const lease = try Lease.open(io, tmp.dir, root);
    {
        defer lease.close(io); // Simulated process exit, without a clean save.
        try t.expectError(error.WorkspaceBusy, Lease.open(io, tmp.dir, root));
        try lease.publish(io, tmp.dir, &.{.{ .path = "a/例.txt", .text = "draft\n😀", .base = files.digest("original"), .bom = true, .crlf = true }});
    }
    const reopened = try Lease.open(io, tmp.dir, root);
    defer reopened.close(io);
    const parsed = (try reopened.read(gpa, io, tmp.dir)).?;
    defer parsed.deinit();
    try t.expectEqualStrings("draft\n😀", parsed.value.drafts[0].text);
    try reopened.publish(io, tmp.dir, &.{});
    try t.expect((try reopened.read(gpa, io, tmp.dir)) == null);
    try reopened.publish(io, tmp.dir, &.{.{ .path = "../outside", .text = "bad", .base = files.digest(""), .bom = false, .crlf = false }});
    try t.expectError(error.InvalidRecoveryState, reopened.read(gpa, io, tmp.dir));
}

test "last workspace remains after explicit session close" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try saveStartup(t.io, tmp.dir, .{ .last_workspace = root, .session_root = root, .selected = "name.txt", .document_open = true, .pane = .document });
    const session = (try loadStartup(t.allocator, t.io, tmp.dir)).?;
    defer session.deinit();
    try t.expectEqualStrings("name.txt", session.value.selected.?);
    try saveStartup(t.io, tmp.dir, .{ .last_workspace = root });
    const closed = (try loadStartup(t.allocator, t.io, tmp.dir)).?;
    defer closed.deinit();
    try t.expectEqualStrings(root, closed.value.last_workspace.?);
    try t.expect(closed.value.session_root == null);
}
