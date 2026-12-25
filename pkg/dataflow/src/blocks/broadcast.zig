//! Retained values may be read repeatedly and replayed to late subscribers.
const Storage = @import("buffer.zig").Storage;

pub fn BroadcastBlock(comptime T: type) type {
    return Storage(T, .latest);
}

pub fn WriteOnceBlock(comptime T: type) type {
    return Storage(T, .once);
}
