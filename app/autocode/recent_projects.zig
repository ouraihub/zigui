//! Local MRU for the chosen portable config directory. The JSON file is an
//! array of absolute directory paths, newest first. This module never opens
//! those directories; callers validate/open a project before recording it.
//! Stores up to 12 paths of up to 32 KiB each, encoded as UTF-8.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

const file_name = "recent-projects.json";
const max_items = 12;
const max_path_bytes = 32 * 1024;
// JSON may encode each input byte as a six-byte escape.
const max_file_bytes = 2 + max_items * (6 * max_path_bytes + 3);

/// Owns its strings. Do not copy an initialized History as another owner.
/// Use the same allocator for load, record, and deinit.
pub const History = struct {
    paths: [max_items][]const u8 = undefined,
    len: usize = 0,

    /// Borrowed until the next successful record or deinit.
    pub fn items(self: *const History) []const []const u8 {
        return self.paths[0..self.len];
    }

    pub fn deinit(self: *History, gpa: Allocator) void {
        for (self.items()) |path| gpa.free(path);
        self.* = .{};
    }

    /// Missing file means empty history; invalid or unreadable files are errors.
    /// The caller owns the result and supplies an already opened config directory.
    pub fn load(gpa: Allocator, io: Io, dir: Dir) !History {
        const before = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        if (before.kind != .file) return error.InvalidHistory;
        const file = try dir.openFile(io, file_name, .{
            .allow_directory = false,
            .follow_symlinks = false,
        });
        defer file.close(io);
        const info = try file.stat(io);
        if (info.kind != .file) return error.InvalidHistory;
        if (info.size > max_file_bytes) return error.StreamTooLong;

        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        const bytes = reader.interface.allocRemaining(arena, .limited(max_file_bytes)) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            else => |other| return other,
        };
        var scanner = std.json.Scanner.initCompleteInput(arena, bytes);
        defer scanner.deinit();
        if ((scanner.next() catch |err| return jsonError(err)) != .array_begin)
            return error.InvalidHistory;
        var history: History = .{};
        errdefer history.deinit(gpa);
        var count: usize = 0;
        while (true) {
            const kind = scanner.peekNextTokenType() catch |err| return jsonError(err);
            if (kind == .array_end) break;
            if (count == max_items or kind != .string) return error.InvalidHistory;
            count += 1;
            const path = switch (scanner.nextAllocMax(arena, .alloc_if_needed, max_path_bytes) catch |err| return jsonError(err)) {
                .string, .allocated_string => |value| value,
                else => unreachable,
            };
            if (!validPath(windows, path)) return error.InvalidHistory;
            if (history.indexOf(path) != null) continue;
            history.paths[history.len] = try gpa.dupe(u8, path);
            history.len += 1;
        }
        _ = scanner.next() catch |err| return jsonError(err);
        if ((scanner.next() catch |err| return jsonError(err)) != .end_of_document)
            return error.InvalidHistory;
        return history;
    }

    /// Copies and promotes a previously validated directory path, dropping the
    /// oldest entry when full. Errors leave this instance and the published file
    /// unchanged. Independent instances do not merge (last writer wins).
    /// An exact match at the head needs neither a new copy nor publication.
    pub fn record(self: *History, gpa: Allocator, io: Io, dir: Dir, path: []const u8) !void {
        if (!validPath(windows, path)) return error.InvalidPath;
        if (self.len != 0 and std.mem.eql(u8, self.paths[0], path)) return;
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);

        const slot = self.indexOf(path) orelse @min(self.len, max_items - 1);
        var next = self.*;
        @memmove(next.paths[1 .. slot + 1], next.paths[0..slot]);
        next.paths[0] = owned;
        if (slot == self.len) next.len += 1;

        const bytes = try std.json.Stringify.valueAlloc(gpa, next.items(), .{});
        defer gpa.free(bytes);
        var atomic = try dir.createFileAtomic(io, file_name, .{ .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, bytes);
        try atomic.file.sync(io);
        try atomic.replace(io);

        if (slot < self.len) gpa.free(self.paths[slot]);
        self.* = next;
    }

    fn indexOf(self: *const History, path: []const u8) ?usize {
        for (self.items(), 0..) |existing, i| {
            if (samePath(windows, existing, path)) return i;
        }
        return null;
    }
};

fn jsonError(err: anyerror) error{ OutOfMemory, InvalidHistory } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidHistory;
}

fn validPath(is_windows: bool, path: []const u8) bool {
    if (path.len > max_path_bytes or std.mem.indexOfScalar(u8, path, 0) != null or
        !std.unicode.utf8ValidateSlice(path)) return false;
    if (!is_windows) return std.fs.path.isAbsolutePosix(path);
    return switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute => true,
        // A UNC path needs both a server and a share. Device namespaces and
        // current-drive-relative paths aren't local project directory names.
        .unc_absolute => blk: {
            var parts = std.mem.splitAny(u8, path[2..], "/\\");
            const server = parts.next() orelse break :blk false;
            const share = parts.next() orelse break :blk false;
            break :blk server.len != 0 and share.len != 0;
        },
        else => false,
    };
}

fn samePath(is_windows: bool, a: []const u8, b: []const u8) bool {
    if (!is_windows) return std.mem.eql(u8, a, b);
    const left = std.mem.trimEnd(u8, a, "/\\");
    const right = std.mem.trimEnd(u8, b, "/\\");
    if (left.len != right.len) return false;
    for (left, right) |x, y| {
        const nx = if (x == '\\') '/' else std.ascii.toLower(x);
        const ny = if (y == '\\') '/' else std.ascii.toLower(y);
        if (nx != ny) return false;
    }
    return true;
}

const testing = std.testing;
const test_a = if (windows) "C:\\projects\\alpha" else "/projects/alpha";
const test_b = if (windows) "C:\\projects\\beta" else "/projects/beta";
const test_a_alias = if (windows) "c:/PROJECTS/Alpha/" else test_a;

test "missing history, bounded MRU and persistence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const io = testing.io;
    var history = try History.load(gpa, io, tmp.dir);
    defer history.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), history.items().len);

    try history.record(gpa, io, tmp.dir, test_a);
    for (0..max_items - 1) |i| {
        var buf: [test_b.len + 10]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}{d}", .{ test_b, i });
        try history.record(gpa, io, tmp.dir, path);
    }
    try history.record(gpa, io, tmp.dir, test_a_alias);
    try testing.expectEqual(max_items, history.items().len);
    try testing.expectEqualStrings(test_a_alias, history.items()[0]);
    try history.record(gpa, io, tmp.dir, test_b);
    try testing.expectEqual(max_items, history.items().len);
    try testing.expectEqualStrings(test_b, history.items()[0]);
    try testing.expectEqualStrings(test_a_alias, history.items()[1]);
    try testing.expect(history.indexOf(test_b ++ "0") == null);

    var loaded = try History.load(gpa, io, tmp.dir);
    defer loaded.deinit(gpa);
    try testing.expectEqual(history.items().len, loaded.items().len);
    for (history.items(), loaded.items()) |expected, actual| try testing.expectEqualStrings(expected, actual);
}

test "recording the first recent project leaves the published file untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const io = testing.io;
    const json = try std.json.Stringify.valueAlloc(gpa, &[_][]const u8{test_a}, .{ .whitespace = .indent_2 });
    defer gpa.free(json);
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = json });
    var history = try History.load(gpa, io, tmp.dir);
    defer history.deinit(gpa);

    try history.record(gpa, io, tmp.dir, test_a);
    const published = try tmp.dir.readFileAlloc(io, file_name, gpa, .limited(max_file_bytes));
    defer gpa.free(published);
    try testing.expectEqualStrings(json, published);
}

test "bad input, corrupt history and failed replace preserve live state" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const io = testing.io;
    var history: History = .{};
    defer history.deinit(gpa);
    try history.record(gpa, io, tmp.dir, test_a);
    try testing.expectError(error.InvalidPath, history.record(gpa, io, tmp.dir, "relative"));
    try testing.expectError(error.InvalidPath, history.record(gpa, io, tmp.dir, test_a ++ "\x00other"));
    var unchanged = try History.load(gpa, io, tmp.dir);
    defer unchanged.deinit(gpa);
    try testing.expectEqualStrings(test_a, unchanged.items()[0]);
    for ([_][]const u8{ "{", "[1]", "[[47,97]]", "[] []", "[\"relative\"]", if (windows) "[\"C:/bad\\u0000path\"]" else "[\"/bad\\u0000path\"]" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = bad });
        try testing.expectError(error.InvalidHistory, History.load(gpa, io, tmp.dir));
    }
    const entries: [max_items + 1][]const u8 = @splat(test_a);
    const too_many = try std.json.Stringify.valueAlloc(gpa, &entries, .{});
    defer gpa.free(too_many);
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = too_many });
    try testing.expectError(error.InvalidHistory, History.load(gpa, io, tmp.dir));
    try tmp.dir.deleteFile(io, file_name);
    try tmp.dir.createDir(io, file_name, .default_dir);
    if (history.record(gpa, io, tmp.dir, test_b)) |_| return error.TestUnexpectedResult else |_| {}
    try testing.expectEqual(@as(usize, 1), history.items().len);
    try testing.expectEqualStrings(test_a, history.items()[0]);
}

test "bounded read rejects oversized files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const io = testing.io;
    const file = try tmp.dir.createFile(io, file_name, .{});
    defer file.close(io);
    try file.setLength(io, max_file_bytes + 1);
    try testing.expectError(error.StreamTooLong, History.load(gpa, io, tmp.dir));
}

test "history load does not follow a symlink" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "target.json", .data = "[]" });
    tmp.dir.symLink(io, "target.json", file_name, .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => if (windows) return error.SkipZigTest else return err,
        else => return err,
    };
    try testing.expectError(error.InvalidHistory, History.load(gpa, io, tmp.dir));
}

test "Windows lexical identity and absolute paths" {
    try testing.expect(samePath(true, "C:\\Projects\\DEMO\\", "c:/projects/demo//"));
    try testing.expect(samePath(true, "\\\\Server\\Share\\", "//server/share"));
    try testing.expect(!samePath(true, "C:/demo", "D:/demo"));
    try testing.expect(validPath(true, "C:/"));
    try testing.expect(validPath(true, "\\\\server\\share"));
    try testing.expect(!validPath(true, "\\current-drive"));
    try testing.expect(!validPath(true, "C:relative"));
    try testing.expect(!validPath(true, "\\\\server"));
}
