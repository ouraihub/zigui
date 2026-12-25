//! Explicit CLI boundary. A plan supplies prompts and dependency IDs only;
//! executable discovery, authorization and provider selection stay in Autocode.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const events = @import("autocode_agent_events");
const prefs = @import("autocode_settings_contract").editor;
const Service = @import("autocode_model_services").Service;
const partners = @import("../../agents/engines/partner_settings.zig");
const managed = @import("../../agents/execution/managed.zig");
const runner = @import("../../agents/workflow/runner.zig");
const workflow = @import("../../agents/workflow/plan.zig");
const trust = @import("../workspace/workspace_trust_store.zig");
const chat = @import("agent_chat_host.zig");

const Policy = struct {
    root: []const u8,
    inode: Io.File.INode,
    choices: partners.Settings,
    service: *Service,

    fn from(ctx: *anyopaque) *Policy {
        return @ptrCast(@alignCast(ctx));
    }
    fn authorize(ctx: *anyopaque) !void {
        const self = from(ctx);
        const svc = self.service;
        const dir = try Dir.openDirAbsolute(svc.io, self.root, .{ .follow_symlinks = false });
        defer dir.close(svc.io);
        var tmp: [Dir.max_path_bytes]u8 = undefined;
        const info = try dir.stat(svc.io);
        if (info.kind != .directory or info.inode != self.inode or
            !std.mem.eql(u8, self.root, tmp[0..try dir.realPath(svc.io, &tmp)])) return error.WorkspaceChanged;
        if (try trust.lookup(svc.gpa, svc.io, svc.dir, self.root, self.inode) != .trusted) return error.WorkspaceNotTrusted;
    }
    fn route(ctx: *anyopaque, backend: events.Backend) !?managed.Selection {
        const self = from(ctx);
        const id = self.choices.sources[@backingInt(backend)] orelse return null;
        return chat.resolveSource(self.service, self.service.dir, id, null) orelse error.ProviderUnavailable;
    }
    fn accepted(ctx: *anyopaque, id: u32) void {
        from(ctx).service.advanceKey(id);
    }
};

pub fn run(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, config: Dir, settings: *const prefs.Settings, workspace: []const u8, input: []const u8, output: []const u8) !void {
    if (!settings.flag(.agent_chat_enabled, null)) return error.AgentDisabled;
    const dir = try Dir.openDirAbsolute(io, workspace, .{ .follow_symlinks = false });
    defer dir.close(io);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const root = storage[0..try dir.realPath(io, &storage)];
    const inode = (try dir.stat(io)).inode;
    var service = Service.init(gpa, io, config);
    defer service.deinit();
    var policy: Policy = .{ .root = root, .inode = inode, .service = &service, .choices = try partners.load(gpa, io, config) };
    try Policy.authorize(&policy);
    const file = try Dir.cwd().openFile(io, input, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const info = try file.stat(io);
    if (info.kind != .file or info.size > 1024 * 1024) return error.InvalidPlanFile;
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    const bytes = try reader.interface.allocRemaining(gpa, .limited(1024 * 1024));
    defer gpa.free(bytes);
    const parsed = try std.json.parseFromSlice(workflow.Plan, gpa, bytes, .{});
    defer parsed.deinit();
    var schedule = try workflow.Schedule.init(parsed.value);
    const enabled = chat.enabledBackends(settings);
    for (parsed.value.tasks) |task| {
        if (!enabled[@backingInt(task.backend)]) return error.AgentDisabled;
        _ = try Policy.route(&policy, task.backend);
    }

    // Fail before launching a billable operation if the destination exists.
    // link() also rejects a race with a creator during execution.
    if (Dir.cwd().statFile(io, output, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var result = try Dir.cwd().createFileAtomic(io, output, .{});
    defer result.deinit(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try runner.execute(gpa, io, .{
        .env = env,
        .config = config,
        .root = root,
        .inode = inode,
        .context = &policy,
        .authorize = Policy.authorize,
        .route = Policy.route,
        .accepted = Policy.accepted,
    }, &schedule, arena.allocator());
    try Policy.authorize(&policy);
    var writer = result.file.writerStreaming(io, &buf);
    try std.json.Stringify.value(.{ .results = schedule.results() }, .{}, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try result.file.sync(io);
    try result.link(io);
    if (schedule.failed != 0) return error.AgentPlanFailed;
}

test "agent plan requires exact trust and rejects revoked identity, injected launch flags and result overwrite" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "project", .default_dir);
    const project = try tmp.dir.openDir(t.io, "project", .{});
    defer project.close(t.io);
    const root = try tmp.dir.realPathFileAlloc(t.io, "project", t.allocator);
    defer t.allocator.free(root);
    const inode = (try project.stat(t.io)).inode;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const config: prefs.Settings = .{};
    try tmp.dir.writeFile(t.io, .{ .sub_path = "plan.json", .data =
        \\{"tasks":[{"id":"review","backend":"pi","prompt":"read"}]}
    });
    const path = try tmp.dir.realPathFileAlloc(t.io, "plan.json", t.allocator);
    defer t.allocator.free(path);
    try t.expectError(error.WorkspaceNotTrusted, run(t.allocator, t.io, &env, tmp.dir, &config, root, path, path));
    try trust.save(t.allocator, t.io, tmp.dir, .{ .path = root, .inode = inode, .decision = .trusted });
    try t.expectError(error.PathAlreadyExists, run(t.allocator, t.io, &env, tmp.dir, &config, root, path, path));
    var disabled = config;
    disabled.global[@backingInt(prefs.Id.agent_chat_pi)] = .{ .flag = false };
    try t.expectError(error.AgentDisabled, run(t.allocator, t.io, &env, tmp.dir, &disabled, root, path, path));
    disabled = config;
    disabled.global[@backingInt(prefs.Id.agent_chat_enabled)] = .{ .flag = false };
    try t.expectError(error.AgentDisabled, run(t.allocator, t.io, &env, tmp.dir, &disabled, root, path, path));
    try partners.save(t.allocator, t.io, tmp.dir, .{ .sources = .{ 77, null, null } });
    try t.expectError(error.ProviderUnavailable, run(t.allocator, t.io, &env, tmp.dir, &config, root, path, path));
    try partners.save(t.allocator, t.io, tmp.dir, .{});
    // An empty environment cannot discover an external engine. Publish the
    // per-task error, not any prompt or credential, even on a failed run.
    const result = try Dir.path.join(t.allocator, &.{ root, "result.json" });
    defer t.allocator.free(result);
    try t.expectError(error.AgentPlanFailed, run(t.allocator, t.io, &env, tmp.dir, &config, root, path, result));
    const report = try project.readFileAlloc(t.io, "result.json", t.allocator, .limited(4096));
    defer t.allocator.free(report);
    const parsed = try std.json.parseFromSlice(struct { results: []const workflow.Result }, t.allocator, report, .{});
    defer parsed.deinit();
    const row = parsed.value.results[0];
    try t.expectEqualStrings("review", row.id);
    try t.expectEqual(.failed, row.status);
    try t.expectEqualStrings("missing_engine", row.failure.?);
    try t.expectEqualStrings("", row.text);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "unsafe.json", .data =
        \\{"tasks":[{"id":"x","backend":"pi","prompt":"read","executable":"external.exe"}]}
    });
    const unsafe = try tmp.dir.realPathFileAlloc(t.io, "unsafe.json", t.allocator);
    defer t.allocator.free(unsafe);
    try t.expectError(error.UnknownField, run(t.allocator, t.io, &env, tmp.dir, &config, root, unsafe, path));
    try trust.save(t.allocator, t.io, tmp.dir, .{ .path = root, .inode = inode, .decision = .restricted });
    try t.expectError(error.WorkspaceNotTrusted, run(t.allocator, t.io, &env, tmp.dir, &config, root, path, path));
}
