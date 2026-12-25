const std = @import("std");

pub fn encode(state: anytype, version: u32, buf: []u8) error{BufferTooSmall}![]u8 {
    const name = @tagName(state);
    const len = 4 + name.len;
    if (buf.len < len) return error.BufferTooSmall;
    std.mem.writeInt(u32, buf[0..4], version, .little);
    @memcpy(buf[4..len], name);
    return buf[0..len];
}

pub fn decode(
    comptime State: type,
    version: u32,
    bytes: []const u8,
) error{ InvalidSnapshot, VersionMismatch, UnknownState }!State {
    if (bytes.len <= 4) return error.InvalidSnapshot;
    if (std.mem.readInt(u32, bytes[0..4], .little) != version) return error.VersionMismatch;
    return std.meta.stringToEnum(State, bytes[4..]) orelse error.UnknownState;
}
