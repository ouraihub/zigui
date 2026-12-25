//! The system file or folder chooser (`IFileOpenDialog`). Modal to its owner;
//! the owner's message loop keeps painting while the dialog is open.
const std = @import("std");
const w = @import("win32.zig");
const GUID = std.os.windows.GUID;
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{DialogFailed};

const Hr = i32;
const Self = *anyopaque;
const canceled: Hr = @bitCast(@as(u32, 0x800704C7));
const changed_mode: Hr = @bitCast(@as(u32, 0x80010106));
const clsctx_inproc_server = 1;
const coinit_apartmentthreaded = 2;
const fos_pickfolders = 0x20;
const fos_forcefilesystem = 0x40;
const fos_nochangedir = 0x8;
const fos_pathmustexist = 0x800;
const fos_filemustexist = 0x1000;
const sigdn_filesyspath: u32 = 0x80058000;

const clsid_file_open_dialog = GUID.parse("{dc1c5a9c-e88a-4dde-a5a1-60f82a20aef7}");
const iid_file_open_dialog = GUID.parse("{d57c7288-d4ad-4768-be02-9d969532d960}");
const clsid_file_save_dialog = GUID.parse("{c0b4e2f3-ba21-4773-8dba-335ec946eb8b}");
const iid_file_save_dialog = GUID.parse("{84bccd23-5fde-4cdb-aea4-af64b83d78ab}");

const FileType = extern struct { name: [*:0]const u16, pattern: [*:0]const u16 };

/// `IFileOpenDialog` up to `GetResult`; later slots are not called.
const DialogVtbl = extern struct {
    query: *const anyopaque,
    addRef: *const anyopaque,
    release: *const fn (Self) callconv(.winapi) u32,
    show: *const fn (Self, ?w.HWND) callconv(.winapi) Hr,
    setFileTypes: *const fn (Self, u32, *const FileType) callconv(.winapi) Hr,
    setFileTypeIndex: *const anyopaque,
    getFileTypeIndex: *const anyopaque,
    advise: *const anyopaque,
    unadvise: *const anyopaque,
    setOptions: *const fn (Self, u32) callconv(.winapi) Hr,
    getOptions: *const fn (Self, *u32) callconv(.winapi) Hr,
    setDefaultFolder: *const anyopaque,
    setFolder: *const fn (Self, Self) callconv(.winapi) Hr,
    getFolder: *const anyopaque,
    getCurrentSelection: *const anyopaque,
    setFileName: *const anyopaque,
    getFileName: *const anyopaque,
    setTitle: *const fn (Self, [*:0]const u16) callconv(.winapi) Hr,
    setOkButtonLabel: *const anyopaque,
    setFileNameLabel: *const anyopaque,
    getResult: *const fn (Self, *?Self) callconv(.winapi) Hr,
};

/// `IShellItem`.
const ItemVtbl = extern struct {
    query: *const anyopaque,
    addRef: *const anyopaque,
    release: *const fn (Self) callconv(.winapi) u32,
    bindToHandler: *const anyopaque,
    getParent: *const anyopaque,
    getDisplayName: *const fn (Self, u32, *?[*:0]u16) callconv(.winapi) Hr,
};

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) Hr;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(*const GUID, ?*anyopaque, u32, *const GUID, *?Self) callconv(.winapi) Hr;
extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;
extern "shell32" fn SHCreateItemFromParsingName([*:0]const u16, ?*anyopaque, *const GUID, *?Self) callconv(.winapi) Hr;

fn vtable(comptime T: type, object: Self) *const T {
    const slot: *const *const T = @ptrCast(@alignCast(object));
    return slot.*;
}

pub const Kind = union(enum) {
    file,
    folder,
    save,
    filtered: struct { pattern: [:0]const u16, folder: ?[]const u8 = null },
    folder_at: []const u8,
};

/// Returns the chosen file-system path in WTF-8 (owned by `gpa`), or null on cancel.
/// Call on the UI thread; blocks until the dialog closes.
pub fn pick(gpa: Allocator, owner: ?w.HWND, title: []const u8, kind: Kind) Error!?[]u8 {
    const init = CoInitializeEx(null, coinit_apartmentthreaded);
    if (init < 0 and init != changed_mode) return error.DialogFailed;
    defer if (init >= 0) CoUninitialize();

    var dialog: ?Self = null;
    const clsid = if (kind == .save) &clsid_file_save_dialog else &clsid_file_open_dialog;
    const iid = if (kind == .save) &iid_file_save_dialog else &iid_file_open_dialog;
    if (CoCreateInstance(clsid, null, clsctx_inproc_server, iid, &dialog) < 0)
        return error.DialogFailed;
    const d = dialog.?;
    const dv = vtable(DialogVtbl, d);
    defer _ = dv.release(d);
    var options: u32 = 0;
    if (dv.getOptions(d, &options) < 0) return error.DialogFailed;
    const required = fos_forcefilesystem | fos_nochangedir | fos_pathmustexist;
    const selection: u32 = switch (kind) {
        .file, .filtered => fos_filemustexist,
        .folder, .folder_at => fos_pickfolders,
        .save => 0,
    };
    // Save As creates a new file; never prompt for an overwrite we won't perform.
    if (kind == .save) options &= ~@as(u32, 0x1002);
    if (dv.setOptions(d, options | required | selection) < 0) return error.DialogFailed;
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, title) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.DialogFailed,
    };
    defer gpa.free(wide);
    _ = dv.setTitle(d, wide.ptr);
    if (kind == .filtered) {
        const filter = kind.filtered;
        const file_type: FileType = .{ .name = filter.pattern.ptr, .pattern = filter.pattern.ptr };
        if (dv.setFileTypes(d, 1, &file_type) < 0) return error.DialogFailed;
        if (filter.folder) |path| try setStartFolder(gpa, d, dv, path);
    }
    if (kind == .folder_at) try setStartFolder(gpa, d, dv, kind.folder_at);
    const shown = dv.show(d, owner);
    if (shown == canceled) return null;
    if (shown < 0) return error.DialogFailed;

    var result: ?Self = null;
    if (dv.getResult(d, &result) < 0) return error.DialogFailed;
    const item = result.?;
    const iv = vtable(ItemVtbl, item);
    defer _ = iv.release(item);
    var name: ?[*:0]u16 = null;
    if (iv.getDisplayName(item, sigdn_filesyspath, &name) < 0) return error.DialogFailed;
    defer CoTaskMemFree(name);
    return try std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(name.?));
}

fn setStartFolder(gpa: Allocator, dialog: Self, dv: *const DialogVtbl, path: []const u8) Error!void {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.DialogFailed,
    };
    defer gpa.free(wide);
    const iid_shell_item = GUID.parse("{43826d1e-e718-42ee-bc55-a1e261c37bfe}");
    var result: ?Self = null;
    if (SHCreateItemFromParsingName(wide.ptr, null, &iid_shell_item, &result) < 0) return;
    const item = result.?;
    defer _ = vtable(ItemVtbl, item).release(item);
    _ = dv.setFolder(dialog, item);
}
