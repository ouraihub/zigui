//! Opens host-approved URLs through Windows.
const std = @import("std");

/// Permit explicit HTTP(S) targets only, without credentials or ambiguous authorities.
pub fn safeWeb(url: []const u8) bool {
    for (url) |byte| if (byte <= ' ' or byte >= 0x7f or byte == '\\' or byte == '"') return false;
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") and
        !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    if (!std.mem.startsWith(u8, url[uri.scheme.len..], "://") or uri.user != null or
        uri.password != null or uri.port == 0) return false;
    const host = (uri.host orelse return false).percent_encoded;
    if (host.len == 0) return false;
    const start = uri.scheme.len + 3;
    const authority_end = std.mem.findAnyPos(u8, url, start, "/?#") orelse url.len;
    if (start + host.len > authority_end) return false;
    const suffix = url[start + host.len .. authority_end];
    if (suffix.len != 0) {
        if (suffix[0] != ':' or uri.port == null) return false;
        for (suffix[1..]) |byte| if (!std.ascii.isDigit(byte)) return false;
    }
    if (host[0] == '[') {
        if (host.len < 3 or host[host.len - 1] != ']') return false;
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return false;
    } else {
        std.Io.net.HostName.validate(host) catch return false;
    }
    return true;
}

extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) usize;

pub fn open(a: std.mem.Allocator, url: []const u8) error{ OutOfMemory, InvalidUtf8, OpenKeySiteFailed }!void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, url);
    defer a.free(wide);
    if (ShellExecuteW(null, null, wide, null, null, 1) <= 32) return error.OpenKeySiteFailed;
}
