//! Reads only the current directory of the shell process owned by this ConPTY.
const std = @import("std");
const w = std.os.windows;
const Title = @import("autocode_terminal_contract").Title;
const contract = @import("autocode_terminal_contract");

pub fn leaf(path: []const u8) Title {
    const name = std.fs.path.basenameWindows(path);
    var result: Title = .{};
    const view = std.unicode.Utf8View.init(name) catch return result;
    var chars = view.iterator();
    while (chars.nextCodepointSlice()) |bytes| {
        if (contract.isControl(std.unicode.utf8Decode(bytes) catch unreachable)) continue;
        if (bytes.len > result.bytes.len - result.len) break;
        @memcpy(result.bytes[result.len..][0..bytes.len], bytes);
        result.len += @intCast(bytes.len);
    }
    return result;
}

pub fn current(process: w.HANDLE) ?Title {
    // The native process-parameter layout is not the WOW64 layout. Keep the
    // launch directory if the child's cwd cannot be read with this layout.
    var wow64: usize = 0;
    if (w.ntdll.NtQueryInformationProcess(process, .Wow64Information, &wow64, @sizeOf(usize), null) != .SUCCESS or wow64 != 0) return null;
    var info: w.PROCESS.BASIC_INFORMATION = undefined;
    if (w.ntdll.NtQueryInformationProcess(process, .BasicInformation, &info, @sizeOf(@TypeOf(info)), null) != .SUCCESS) return null;
    var params: usize = 0;
    const params_field = std.math.add(usize, @intFromPtr(info.PebBaseAddress), @offsetOf(w.PEB, "ProcessParameters")) catch return null;
    if (!read(process, params_field, std.mem.asBytes(&params)) or params == 0) return null;
    var cwd: w.UNICODE_STRING = undefined;
    const cwd_field = std.math.add(usize, params, @offsetOf(w.RTL_USER_PROCESS_PARAMETERS, "CurrentDirectory")) catch return null;
    if (!read(process, cwd_field, std.mem.asBytes(&cwd))) return null;
    var wide: [w.PATH_MAX_WIDE]u16 = undefined;
    if (cwd.Length == 0 or cwd.Length % 2 != 0 or cwd.Length > cwd.MaximumLength) return null;
    const path = wide[0 .. cwd.Length / 2];
    if (!read(process, @intFromPtr(cwd.Buffer orelse return null), std.mem.sliceAsBytes(path))) return null;
    if (std.mem.indexOfScalar(u16, path, 0) != null) return null;
    // Decode only the final component. Long parent paths need not fit a label.
    var parts = std.fs.path.ComponentIterator(.windows, u16).init(path);
    const name = (parts.last() orelse return .{}).name;
    var utf8: [1024]u8 = undefined;
    if (name.len > utf8.len / 3) return null;
    const len = std.unicode.utf16LeToUtf8(&utf8, name) catch return null;
    return leaf(utf8[0..len]);
}

fn read(process: w.HANDLE, address: usize, dest: []u8) bool {
    if (address == 0) return false;
    var count: usize = 0;
    return w.ntdll.NtReadVirtualMemory(process, @ptrFromInt(address), dest.ptr, dest.len, &count) == .SUCCESS and count == dest.len;
}
