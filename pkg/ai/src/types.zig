//! Borrow inputs for one synchronous operation. Only the response outlives it.
const std = @import("std");
pub const CancelToken = @import("zigui_base").CancelToken;
pub const Error = std.mem.Allocator.Error || CancelToken.Error || error{
    InvalidEndpoint,
    InvalidInput,
    UnsupportedCapability,
    InputTooLarge,
    TransportFailed,
    RedirectRejected,
    Unauthorized,
    RateLimited,
    ProviderFailed,
    InvalidResponse,
    IncompleteResponse,
    ResponseTooLarge,
};

pub const Protocol = enum { openai_chat, openai_responses, anthropic_messages };
pub const Citation = struct { url: []const u8, title: []const u8 };

pub const Target = struct {
    protocol: Protocol = .openai_chat,
    web_search: bool = false,
    base_url: []const u8,
    model: []const u8,
    /// Null explicitly selects anonymous access. A supplied token must not be empty.
    key: ?[]const u8,
    vision: bool = false,
    tools: bool = false,
    streaming: bool = false,
    reasoning: bool = false,
};

/// The host must approve these bytes for the selected endpoint. No file paths or URLs.
pub const Image = struct { format: enum { png, jpeg, gif, webp }, bytes: []const u8 };
pub const Tool = struct { name: []const u8, description: []const u8, parameters: []const u8 };
pub const Call = struct { id: []const u8, name: []const u8, arguments: []const u8 };
pub const Message = union(enum) {
    system: []const u8,
    user: struct { text: []const u8, images: []const Image = &.{} },
    assistant: struct { text: []const u8 = "", calls: []const Call = &.{} },
    tool: struct { call_id: []const u8, text: []const u8, is_error: bool = false },
};
pub const Request = struct {
    target: Target,
    messages: []const Message,
    tools: []const Tool = &.{},
    web_search: bool = false,
    max_output: ?u32 = null,
    effort: ?enum { none, minimal, low, medium, high, xhigh, max } = null,
    timeout_ms: u32 = 60_000,
    /// Optional per-call output. Null until the transport returns an HTTP status.
    http_status: ?*?u16 = null,
    cancel: *const CancelToken,
};

/// Called serially on the I/O worker. Copy borrowed text before returning; false cancels.
pub const EventSink = struct {
    ptr: *anyopaque,
    on_text: *const fn (*anyopaque, []const u8) bool,
};

pub const Response = struct {
    arena: std.heap.ArenaAllocator,
    text: []const u8,
    calls: []const Call,
    finish: enum { stop, tool_calls },
    citations: []const Citation,
    usage: struct {
        /// Includes cache reads and writes for all protocols.
        input: ?u64 = null,
        output: ?u64 = null,
        cache_read: ?u64 = null,
        cache_write: ?u64 = null,
    },

    /// Releases all response slices together. Do not copy the owner.
    pub fn deinit(self: *Response) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const max_calls = 16;
pub const max_arguments = 64 * 1024;
pub const max_batch = 256 * 1024;

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 256 or !std.unicode.utf8ValidateSlice(id)) return false;
    for (id) |c| if (c <= ' ' or c == 0x7f) return false;
    return true;
}

/// Parsed objects own their storage. Reject duplicate fields, trailing bytes and scalar JSON.
pub fn object(a: std.mem.Allocator, bytes: []const u8) Error!std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    return parsed;
}
