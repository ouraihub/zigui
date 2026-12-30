//! Per-request SDK policy. The executor alone owns the history, budget and available tools.
const std = @import("std");
const ai = @import("zigui_ai");
const Run = @import("root.zig").Run;
const Operation = @import("root.zig").Operation;
const context = @import("context.zig");

/// Borrow the HTTP status slot exclusively for this run. It describes only the latest POST.
pub const Options = struct {
    web_search: bool = false,
    effort: @FieldType(ai.Request, "effort") = null,
    max_output: ?u32 = null,
    timeout_ms: u32 = 60_000,
    http_status: ?*?u16 = null,
};

/// Synchronous, non-reentrant. Accept borrows a complete response before tool dispatch.
/// Copy needed data immediately. An error stops the run before any tool in this batch executes.
pub const Rounds = struct {
    ptr: *anyopaque,
    begin: *const fn (*anyopaque, Operation) void,
    accept: *const fn (*anyopaque, Operation, *const ai.Response) anyerror!void,
};

fn offered(run: *const Run, a: std.mem.Allocator) ![]const ai.Tool {
    if (run.calls >= run.config.limits.calls) return &.{};
    var count: usize = 0;
    for (run.counts, run.tool_limits) |used, limit| count += @intFromBool(used < limit);
    if (count == run.specs.len) return run.specs;
    if (count == 0) return &.{};
    const items = try a.alloc(ai.Tool, count);
    var i: usize = 0;
    for (run.specs, run.counts, run.tool_limits) |spec, used, limit| {
        if (used >= limit) continue;
        items[i] = spec;
        i += 1;
    }
    return items;
}

/// The caller owns the scratch arena and bounds the timeout by the total deadline.
pub fn request(run: *const Run, a: std.mem.Allocator) !ai.Request {
    const cfg = run.config;
    if (cfg.model.http_status) |out| out.* = null;
    const tools = try offered(run, a);
    return .{
        .target = cfg.target,
        .messages = try context.fit(a, run.history.items, tools, cfg.limits.context_bytes),
        .tools = tools,
        .cancel = cfg.cancel,
        .effort = cfg.model.effort,
        .max_output = cfg.model.max_output,
        .web_search = cfg.model.web_search,
        .http_status = cfg.model.http_status,
        .timeout_ms = cfg.model.timeout_ms,
    };
}
