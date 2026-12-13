//! The standalone settings editor only opens the two fixed user configuration files.
const std = @import("std");
const ui = @import("zigui_ui");
const settings = @import("autocode_settings");
const files = @import("autocode_project").editor_file;
const backing = @import("../editor/workspace_editor_buffer.zig");
const Workbench = @import("../../workbench.zig").Workbench;
const State = @import("autocode_shell").SettingsDocument;
const Dir = std.Io.Dir;

pub const Disk = struct {
    version: files.Version = undefined,
    bom: bool = false,
    crlf: bool = false,
};

pub fn open(app: *Workbench, kind: State.Kind, initial: []const u8) !void {
    const document = &app.shell.settings_file;
    if (document.buffer != null and document.kind == kind) {
        if (!document.dirty()) try load(app, kind, null);
    } else {
        if (document.dirty()) {
            document.reveal(&app.shell);
            app.window.waker().wake();
            return error.UnsavedPreferences;
        }
        try load(app, kind, initial);
    }
    document.reveal(&app.shell);
    app.window.waker().wake();
}

fn rootPath(app: *const Workbench, storage: []u8) ![]const u8 {
    const dir = app.config_dir orelse return error.ConfigUnavailable;
    const root = storage[0..try dir.realPath(app.io, storage)];
    return if (std.mem.startsWith(u8, root, "\\\\?\\UNC\\")) blk: {
        storage[6..8].* = .{ '\\', '\\' };
        break :blk storage[6..root.len];
    } else if (std.mem.startsWith(u8, root, "\\\\?\\")) root[4..] else root;
}

fn load(app: *Workbench, kind: State.Kind, initial: ?[]const u8) !void {
    const a = app.allocator;
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const root = try rootPath(app, &storage);
    const name = kind.filename();
    const disk = files.read(a, app.io, root, name) catch |err| blk: {
        if (err != error.FileNotFound) return err;
        try files.saveCopy(app.io, root, name, initial orelse return err);
        break :blk try files.read(a, app.io, root, name);
    };
    defer a.free(disk.bytes);
    const text = try backing.normalize(a, disk.bytes);
    defer a.free(text.text);
    const path = try Dir.path.join(a, &.{ root, name });
    errdefer a.free(path);
    var buffer = ui.EditBuffer.init(a);
    errdefer buffer.deinit();
    buffer.max_bytes = files.max_bytes - (if (text.bom) backing.bom_bytes.len else @as(usize, 0));
    buffer.reject_nul = true;
    buffer.crlf_budget = text.crlf;
    try buffer.setText(text.text);
    const document = &app.shell.settings_file;
    const previous = document.previous;
    document.deinit(a);
    document.epoch +%= 1;
    document.kind = kind;
    document.previous = previous;
    document.path = path;
    document.buffer = buffer;
    document.markSaved();
    app.settings_disk = .{ .version = disk.version, .bom = text.bom, .crlf = text.crlf };
}

fn save(app: *Workbench) !void {
    const document = &app.shell.settings_file;
    if (!document.dirty()) return;
    const a = app.allocator;
    const dir = app.config_dir orelse return error.ConfigUnavailable;
    const disk = &app.settings_disk;
    const source = document.buffer.?.text();
    var next = try settings.Config.loadEditedFile(a, app.io, dir, source, document.kind == .keymap, app.config.profiles.active);
    errdefer next.deinit();
    const expanded = if (disk.crlf) try std.mem.replaceOwned(u8, a, source, "\n", "\r\n") else null;
    defer if (expanded) |bytes| a.free(bytes);
    const text = expanded orelse source;
    const prefixed = if (disk.bom) try std.mem.concat(a, u8, &.{ backing.bom_bytes, text }) else null;
    defer if (prefixed) |bytes| a.free(bytes);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const root = try rootPath(app, &storage);
    const path = try Dir.path.join(a, &.{ root, document.kind.filename() });
    defer a.free(path);
    if (!std.mem.eql(u8, path, document.path)) return error.Conflict;
    disk.version = try files.save(a, app.io, root, document.kind.filename(), disk.version.hash, disk.version, prefixed orelse text);
    document.markSaved();
    app.replaceConfig(next);
    document.notice = .saved;
}

pub fn afterFrame(app: *Workbench) void {
    const document = &app.shell.settings_file;
    const action = document.action orelse return;
    document.action = null;
    if (document.buffer == null) return;
    switch (action) {
        .save => save(app) catch |err| {
            document.notice = switch (err) {
                error.InvalidJson, error.InvalidSettings, error.InvalidKeymap => .invalid,
                error.Conflict, error.FileNotFound, error.NotRegularFile, error.NotDirectory => .conflict,
                else => .failed,
            };
        },
        .reload => {
            if (load(app, document.kind, null)) |_| {
                document.reveal(&app.shell);
            } else |_| document.notice = .failed;
        },
        .close => document.close(&app.shell, app.allocator),
    }
    app.window.waker().wake();
}
