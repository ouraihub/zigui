//! Overlapped recursive notification. Changes (including overflow) invalidate the snapshot.
const std = @import("std");
const w = std.os.windows;
const api = @import("watch_api.zig");

/// Native event operations used by the project worker to join notification and requests.
pub const events = struct {
    pub fn create(auto_reset: bool) error{WatchFailed}!w.HANDLE {
        return api.CreateEventW(null, @intFromBool(!auto_reset), 0, null) orelse
            error.WatchFailed;
    }

    pub const signal = api.SetEvent;
    pub const close = w.CloseHandle;

    pub fn wait(handles: []const w.HANDLE, timeout_ms: u32) ?usize {
        const result = api.WaitForMultipleObjects(@intCast(handles.len), handles.ptr, 0, timeout_ms);
        return if (result < handles.len) result else null;
    }
};

pub const Watcher = struct {
    dir: w.HANDLE,
    pending: bool = false,
    operation: api.Overlapped,
    buffer: [16 * 1024]u8 align(4) = undefined,

    /// Opens an overlapped handle and checks that it identifies the scanned directory.
    /// Keep this value at a stable address from `arm` to `deinit`.
    pub fn init(root: std.Io.Dir, io: std.Io, gpa: std.mem.Allocator) error{WatchFailed}!Watcher {
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = root.realPath(io, &path) catch return error.WatchFailed;
        const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, path[0..len]) catch
            return error.WatchFailed;
        defer gpa.free(wide);
        const list_and_read_attributes = 0x81;
        const open_existing = 3;
        const overlapped_directory_no_follow = 0x42200000;
        const dir = api.CreateFileW(wide, list_and_read_attributes, 7, null, open_existing, overlapped_directory_no_follow, null);
        if (dir == w.INVALID_HANDLE_VALUE) return error.WatchFailed;
        errdefer w.CloseHandle(dir);
        const original = try fileId(root.handle);
        const reopened = try fileId(dir);
        if (original.volume != reopened.volume or !std.mem.eql(u8, &original.id, &reopened.id))
            return error.WatchFailed;
        const ready = try events.create(false);
        return .{ .dir = dir, .operation = .{ .event = ready } };
    }

    fn fileId(handle: w.HANDLE) error{WatchFailed}!api.FileId {
        var id: api.FileId = undefined;
        const file_id_info = 18;
        if (api.GetFileInformationByHandleEx(handle, file_id_info, &id, @sizeOf(api.FileId)) == 0)
            return error.WatchFailed;
        return id;
    }

    /// Issues one read. The OS queues further changes between successive reads.
    pub fn arm(self: *Watcher) error{WatchFailed}!void {
        std.debug.assert(!self.pending);
        if (api.ResetEvent(self.operation.event) == 0) return error.WatchFailed;
        self.operation = .{ .event = self.operation.event };
        const ok = api.ReadDirectoryChangesW(
            self.dir,
            &self.buffer,
            self.buffer.len,
            1,
            0x00000001 | 0x00000002 | 0x00000008 | 0x00000010,
            null,
            &self.operation,
            null,
        );
        if (ok == 0 and api.GetLastError() != 997) return error.WatchFailed;
        self.pending = true;
    }

    /// Signals when the outstanding notification is ready to consume.
    pub fn event(self: *const Watcher) w.HANDLE {
        return self.operation.event;
    }

    /// After the event signals, consumes the read before the next `arm`.
    pub fn complete(self: *Watcher) error{WatchFailed}!void {
        std.debug.assert(self.pending);
        var bytes: u32 = undefined;
        const ok = api.GetOverlappedResult(self.dir, &self.operation, &bytes, 1);
        self.pending = false;
        // ERROR_NOTIFY_ENUM_DIR means the buffer overflowed; rescan in either case.
        if (ok == 0 and api.GetLastError() != 1022) return error.WatchFailed;
    }

    /// Cancels and joins outstanding kernel I/O before releasing the buffer and handles.
    pub fn deinit(self: *Watcher) void {
        if (self.pending) {
            _ = api.CancelIoEx(self.dir, &self.operation);
            var bytes: u32 = undefined;
            _ = api.GetOverlappedResult(self.dir, &self.operation, &bytes, 1);
        }
        w.CloseHandle(self.operation.event);
        w.CloseHandle(self.dir);
        self.* = undefined;
    }
};
