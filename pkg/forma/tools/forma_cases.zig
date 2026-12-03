//! Agent 脚本用例执行器。
//! 用法：`forma-cases scripts <script_cases.json>`，输出每个步骤的 ok 文本或 err 文本。

const std = @import("std");
const forma_lang = @import("zigui_forma_lang");
const forma_scene = @import("zigui_forma_scene");

const Scene = forma_scene.Scene;
const Diagnostic = forma_scene.Diagnostic;

const Step = struct {
    op: []const u8,
    code: ?[]const u8 = null,
    strict: ?bool = null,
    action: ?[]const u8 = null,
    tag: ?[]const u8 = null,
};

const Case = struct { name: []const u8, steps: []const Step };
const StepResult = struct { ok: ?[]const u8 = null, err: ?[]const u8 = null };
const CaseResult = struct { name: []const u8, steps: []StepResult };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 or !std.mem.eql(u8, args[1], "scripts")) {
        std.debug.print("usage: forma-cases scripts <script_cases.json>\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .limited(4 << 20));
    const cases = try std.json.parseFromSliceLeaky([]Case, arena, text, .{});
    const results = try arena.alloc(CaseResult, cases.len);
    for (cases, results) |c, *out| out.* = try runCase(arena, c);

    var buf: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    try std.json.Stringify.value(results, opts, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

fn runCase(gpa: std.mem.Allocator, c: Case) !CaseResult {
    var scene: Scene = .empty;
    defer scene.deinit(gpa);
    const result_steps = try gpa.alloc(StepResult, c.steps.len);
    for (c.steps, result_steps) |step, *out| {
        var diag: Diagnostic = .empty;
        defer diag.deinit(gpa);
        out.* = runStep(gpa, &scene, &diag, step) catch |err| result: {
            if (err == error.OutOfMemory or diag.message.len == 0) return err;
            break :result .{ .err = try gpa.dupe(u8, diag.message) };
        };
    }
    return .{ .name = c.name, .steps = result_steps };
}

fn runStep(gpa: std.mem.Allocator, scene: *Scene, diag: *Diagnostic, step: Step) !StepResult {
    if (std.mem.eql(u8, step.op, "eval")) {
        scene.strict_manifold = step.strict orelse true;
        const code = step.code orelse return error.MissingCode;
        var obs = try forma_lang.eval(gpa, scene, code, diag);
        defer obs.deinit(gpa);
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        obs.writeText(&out.writer) catch return error.OutOfMemory;
        return .{ .ok = try out.toOwnedSlice() };
    }
    if (std.mem.eql(u8, step.op, "inspect")) {
        var obs = try Scene.observe(gpa, scene, 0, null);
        defer obs.deinit(gpa);
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        obs.writeText(&out.writer) catch return error.OutOfMemory;
        return .{ .ok = try out.toOwnedSlice() };
    }
    if (std.mem.eql(u8, step.op, "tx")) {
        const action = step.action orelse return error.MissingAction;
        const tag = if (step.tag) |t| if (t.len > 0) t else "default" else "default";
        return .{ .ok = try scene.tx(gpa, action, tag, diag) };
    }
    return error.UnknownStep;
}
