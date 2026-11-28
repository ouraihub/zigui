//! Background HTTP streaming and incremental server-sent event parsing.
pub const http = @import("http.zig");
/// Single-threaded, incremental server-sent event parser.
pub const Sse = @import("sse.zig").Sse;
/// Borrowed SSE event, valid until the parser advances.
pub const Event = @import("sse.zig").Event;

test {
    _ = http;
}
