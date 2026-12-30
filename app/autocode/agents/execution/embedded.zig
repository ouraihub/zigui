//! Managed-only, in-process worker. No child, environment projection, shell, or native fallback.
const std = @import("std");
const ai = @import("zigui_ai");
const agent = @import("zigui_agent");
const project = @import("autocode_project");
const files = project.editor_file;
const provider = @import("zigui_model_provider");
const events = @import("autocode_agent_events");
const Selection = @import("managed.zig").Selection;
const Sink = @import("../adapters/wire.zig").Link.Sink;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const eql = std.mem.eql;
const read_spec: ai.Tool = .{
    .name = "read_file",
    .description = "Read one approved UTF-8 workspace file using a relative path.",
    .parameters =
    \\{"type":"object","properties":{"path":{"type":"string"}},"required":["path"],"additionalProperties":false}
    ,
};
const edit_spec: ai.Tool = .{
    .name = "replace_text",
    .description = "Replace a unique exact excerpt in the last approved read. Ask before every edit.",
    .parameters =
    \\{"type":"object","properties":{"path":{"type":"string"},"before":{"type":"string"},"after":{"type":"string"}},"required":["path","before","after"],"additionalProperties":false}
    ,
};
const Change = struct { path: []const u8, before: []const u8, after: []const u8 };
const Read = struct { path: []const u8, snapshot: files.Snapshot };

/// All arguments are borrowed until the worker finishes. File tools require a trusted root inode.
pub fn run(
    gpa: Allocator,
    io: Io,
    source: Selection,
    cwd: []const u8,
    inode: ?Io.File.INode,
    prompt: []const u8,
    cancel: *const ai.CancelToken,
    sink: Sink,
) !events.Outcome {
    try cancel.check(io);
    const key = try provider.unseal(gpa, source.key);
    defer {
        provider.zero(key);
        gpa.free(key);
    }
    var host: Host = .{
        .io = io,
        .root = cwd,
        .inode = inode,
        .sink = sink,
        .private = source.private_files,
    };
    const tools = [_]agent.Tool{
        .{ .spec = read_spec, .context = &host, .prepare = Host.prepareRead, .execute = Host.read },
        .{ .spec = edit_spec, .context = &host, .prepare = Host.prepareEdit, .execute = Host.edit },
    };
    const enabled = source.tools and inode != null;
    var ids: [2]u64 = undefined;
    io.random(std.mem.asBytes(&ids));
    var active = try agent.Run.init(.{
        .client = .{ .allocator = gpa, .io = io },
        .target = .{
            .protocol = std.meta.stringToEnum(ai.Protocol, @tagName(source.protocol)).?,
            .base_url = source.url,
            .model = source.model,
            .key = key,
            .tools = enabled,
        },
        .scope = .{ .user = 0, .project = source.id, .session = ids[0], .run = ids[1] },
        .cancel = cancel,
        .tools = if (enabled) &tools else &.{},
        .limits = .{ .steps = 9, .calls = 8, .approval_ms = 300_000 },
        .events = .{ .context = &host, .notify = Host.event },
        .rounds = .{ .ptr = &host, .begin = Host.begin, .accept = Host.accept },
    });
    defer active.deinit();
    var outcome = try active.start(&.{.{ .user = .{ .text = prompt } }});
    while (true) switch (outcome) {
        .completed => return .completed,
        .approval => |p| {
            const summary = try std.fmt.allocPrint(gpa, "{s}: {s} ({s})", .{
                if (eql(u8, p.tool, read_spec.name)) @as([]const u8, "Read and share with model") else "Replace text",
                host.path,
                source.name,
            });
            defer gpa.free(summary);
            host.running = p.operation.ordinal;
            host.success = false;
            try sink.emit(sink.ptr, .{ .tool_started = .{
                .id = host.running.?,
                .label = p.tool,
                .input = p.plan.arguments,
            } });
            const allow = try sink.permission(sink.ptr, summary, 300_000);
            outcome = try active.answer(p.operation, allow);
            if (host.delivery_error) |err| return err;
        },
        else => return .failed,
    };
}

const Host = struct {
    io: Io,
    root: []const u8,
    inode: ?Io.File.INode,
    private: []const []const u8,
    sink: Sink,
    path: []const u8 = "",
    last: ?Read = null,
    running: ?u64 = null,
    success: bool = false,
    delivery_error: ?anyerror = null,

    fn from(ptr: *anyopaque) *Host {
        return @ptrCast(@alignCast(ptr));
    }

    fn begin(ptr: *anyopaque, _: agent.Operation) void {
        const h = from(ptr);
        h.sink.emit(h.sink.ptr, .{ .progress = .awaiting_reply }) catch |err| {
            h.delivery_error = err;
        };
    }

    fn accept(ptr: *anyopaque, _: agent.Operation, reply: *const ai.Response) !void {
        const h = from(ptr);
        if (h.delivery_error) |err| return err;
        if (reply.text.len > 0) try h.sink.emit(h.sink.ptr, .{ .text_completed = reply.text });
    }

    fn event(ptr: *anyopaque, item: agent.Event) void {
        if (item.kind != .tool) return;
        const h = from(ptr);
        const id = h.running orelse return;
        h.running = null;
        h.sink.emit(h.sink.ptr, .{ .tool_finished = .{
            .id = id,
            .failed = !h.success,
            .output = if (h.success) "Completed" else "Not applied",
        } }) catch |err| {
            h.delivery_error = err;
        };
    }

    fn allowed(h: *Host, path: []const u8) bool {
        if (h.inode == null or path.len > 256 or project.privatePath(h.private, path)) return false;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (part[0] == '.') return false;
        return true;
    }

    fn plan(h: *Host, path: []const u8, args: []const u8) agent.Check {
        h.path = path;
        return .{ .ready = .{
            .resource = std.hash.Wyhash.hash(0, path),
            .version = 0,
            .arguments = args,
            .permission = .ask,
            .max_cost_micros = 0,
        } };
    }

    fn prepareRead(ptr: *anyopaque, a: Allocator, _: agent.Scope, raw: []const u8) !agent.Check {
        const h = from(ptr);
        const args = std.json.parseFromSliceLeaky(struct { path: []const u8 }, a, raw, .{}) catch
            return .invalid_arguments;
        if (!h.allowed(args.path)) return .outside_scope;
        return h.plan(args.path, args.path);
    }

    fn prepareEdit(ptr: *anyopaque, a: Allocator, _: agent.Scope, raw: []const u8) !agent.Check {
        const h = from(ptr);
        const args = std.json.parseFromSliceLeaky(Change, a, raw, .{}) catch return .invalid_arguments;
        const prior = h.last orelse return .denied;
        if (!h.allowed(args.path) or !eql(u8, prior.path, args.path)) return .outside_scope;
        if (args.before.len == 0 or args.before.len + args.after.len > 4096 or
            eql(u8, args.before, args.after) or !files.validText(args.after)) return .invalid_arguments;
        const text = prior.snapshot.bytes;
        const i = std.mem.find(u8, text, args.before) orelse return .invalid_arguments;
        if (std.mem.find(u8, text[i + 1 ..], args.before) != null) return .invalid_arguments;
        return h.plan(args.path, try std.json.Stringify.valueAlloc(a, args, .{}));
    }

    fn verify(h: *Host) !void {
        const dir = try Io.Dir.openDirAbsolute(h.io, h.root, .{ .follow_symlinks = false });
        defer dir.close(h.io);
        const info = try dir.stat(h.io);
        var path: [Io.Dir.max_path_bytes]u8 = undefined;
        if (info.kind != .directory or info.inode != h.inode.? or
            !eql(u8, h.root, path[0..try dir.realPath(h.io, &path)])) return error.InvalidRoot;
    }

    fn read(ptr: *anyopaque, a: Allocator, _: agent.Operation, p: agent.Plan, cancel: *const ai.CancelToken) !agent.Result {
        const h = from(ptr);
        try h.verify();
        try cancel.check(h.io);
        const snapshot = files.read(a, h.io, h.root, p.arguments) catch
            return .{ .text = "File unavailable", .is_error = true };
        if (snapshot.bytes.len > 65536) return .{ .text = "File too large", .is_error = true };
        h.last = .{ .path = p.arguments, .snapshot = snapshot };
        h.success = true;
        return .{ .text = snapshot.bytes };
    }

    fn edit(ptr: *anyopaque, a: Allocator, _: agent.Operation, p: agent.Plan, cancel: *const ai.CancelToken) !agent.Result {
        const h = from(ptr);
        const args = try std.json.parseFromSliceLeaky(Change, a, p.arguments, .{});
        const prior = h.last.?.snapshot;
        const i = std.mem.find(u8, prior.bytes, args.before).?;
        const updated = try std.mem.concat(a, u8, &.{
            prior.bytes[0..i], args.after, prior.bytes[i + args.before.len ..],
        });
        try h.verify();
        try cancel.check(h.io);
        h.last = null;
        _ = files.save(a, h.io, h.root, args.path, prior.version.hash, prior.version, updated) catch
            return .{ .text = "Not saved: changed or unavailable file", .is_error = true };
        h.success = true;
        return .{ .text = "Saved" };
    }
};
