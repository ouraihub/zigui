//! External endpoints lend an offer until consumption or release. Callbacks are
//! short, nonblocking and must not re-enter the graph that is negotiating it.
pub const MessageHeader = struct {
    id: i64 = 0,

    pub fn init(id: i64) error{InvalidHeader}!MessageHeader {
        if (id == 0) return error.InvalidHeader;
        return .{ .id = id };
    }
    pub fn valid(self: MessageHeader) bool {
        return self.id != 0;
    }
};

pub fn MessageSource(comptime T: type) type {
    return struct {
        context: *anyopaque,
        reserve: *const fn (*anyopaque, MessageHeader) anyerror!bool,
        consume: *const fn (*anyopaque, MessageHeader) anyerror!?T,
        release: *const fn (*anyopaque, MessageHeader) anyerror!void,
    };
}
