//! Bounded per-workspace breakpoint storage. Never stores launch approvals or executable paths.
const std = @import("std");
const Workbench = @import("../../workbench.zig").Workbench;
const trust = @import("../../host/workspace/workspace_trust.zig");
const private = @import("../../host/workspace/workspace_private.zig").private;
const Sha = std.crypto.hash.sha2.Sha256;
const Dir = std.Io.Dir;
const Record = struct { source: [64]u8, line: u31 };
const limit = 256;
const max_bytes = 32 * 1024;

pub fn identity(app: *const Workbench, source: []const u8) ?[32]u8 {
    const root = trust.executionRoot(app) orelse return null;
    var end = source.len;
    while (true) {
        if (private(app.config.general, source[0..end])) return null;
        end = std.mem.lastIndexOfScalar(u8, source[0..end], '/') orelse break;
    }
    var hash = workspaceHash(root, app.workspace_trust.inode);
    hash.update(source);
    return hash.finalResult();
}

fn workspaceHash(root: []const u8, inode: std.Io.File.INode) Sha {
    var hash: Sha = .init(.{});
    hash.update(std.mem.asBytes(&inode));
    hash.update(root);
    hash.update(&.{0});
    return hash;
}

fn filename(app: *const Workbench) [85]u8 {
    var hash = workspaceHash(trust.executionRoot(app).?, app.workspace_trust.inode);
    return ("breakpoints-" ++ std.fmt.bytesToHex(hash.finalResult(), .lower) ++ ".dap.json").*;
}

fn read(a: std.mem.Allocator, io: std.Io, dir: Dir, name: []const u8) ![]const Record {
    const file = dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false, .resolve_beneath = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidBreakpointStore;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = try reader.interface.allocRemaining(a, .limited(max_bytes));
    const records = try std.json.parseFromSliceLeaky([]const Record, a, bytes, .{});
    if (records.len > limit) return error.InvalidBreakpointStore;
    return records;
}

pub fn load(app: *const Workbench, source: []const u8) !?u31 {
    if (!app.config.editor.flag(.debugger_save_breakpoints, null)) return null;
    const key = std.fmt.bytesToHex(identity(app, source) orelse return null, .lower);
    const dir = app.config_dir orelse return null;
    var arena: std.heap.ArenaAllocator = .init(app.allocator);
    defer arena.deinit();
    for (try read(arena.allocator(), app.io, dir, &filename(app))) |record| {
        if (record.line != 0 and std.mem.eql(u8, &record.source, &key)) return record.line;
    }
    return null;
}

pub fn save(app: *const Workbench, source: []const u8, line: u31) !void {
    if (!app.config.editor.flag(.debugger_save_breakpoints, null) or line == 0) return;
    const key = std.fmt.bytesToHex(identity(app, source) orelse return, .lower);
    const dir = app.config_dir orelse return;
    const io = app.io;
    const name = filename(app);
    const lock = try dir.createFile(io, "debugger-breakpoints.lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .resolve_beneath = true });
    defer lock.close(io);
    var arena: std.heap.ArenaAllocator = .init(app.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var kept: std.ArrayList(Record) = .empty;
    const old = try read(a, io, dir, &name);
    for (old[old.len -| (limit - 1)..]) |record| {
        if (!std.mem.eql(u8, &record.source, &key)) try kept.append(a, record);
    }
    try kept.append(a, .{ .source = key, .line = line });
    const bytes = try std.json.Stringify.valueAlloc(a, kept.items, .{});
    var temp = try dir.createFileAtomic(io, &name, .{ .replace = true });
    defer temp.deinit(io);
    try temp.file.writeStreamingAll(io, bytes);
    try temp.file.sync(io);
    try temp.replace(io);
}

test "debugger breakpoints persist only for the matching trusted workspace and source" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try @import("autocode_settings").Config.load(t.allocator, t.io, tmp.dir);
    defer cfg.deinit();
    var root = [_]u8{ 'r', 'o', 'o', 't' };
    var app: Workbench = .{
        .allocator = t.allocator,
        .config = &cfg,
        .config_dir = tmp.dir,
        .window = undefined,
        .log = .disabled,
        .io = t.io,
        .workspace_path = &root,
        .workspace_trust = .{ .root = &root, .inode = 1 },
    };
    app.shell.security.mode = .trusted;
    try save(&app, "src/main.zig", 4);
    try save(&app, "src/other.zig", 8);
    try save(&app, "src/main.zig", 7);
    try t.expectEqual(@as(?u31, 7), try load(&app, "src/main.zig"));
    try t.expectEqual(@as(?u31, 8), try load(&app, "src/other.zig"));

    const E = @import("autocode_settings_contract").editor;
    const setting = &cfg.editor.global[@backingInt(E.Id.debugger_save_breakpoints)];
    setting.* = .{ .flag = false };
    try save(&app, "src/main.zig", 9);
    try t.expectEqual(null, try load(&app, "src/main.zig"));
    setting.* = null;
    try t.expectEqual(@as(?u31, 7), try load(&app, "src/main.zig"));

    app.workspace_trust.inode = 2;
    try t.expectEqual(null, try load(&app, "src/main.zig"));
    app.workspace_trust.inode = 1;
    app.shell.security.mode = .restricted;
    try t.expectEqual(null, try load(&app, "src/main.zig"));
}
