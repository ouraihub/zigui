//! 读取用例文件，按 Forma-Pipe 的参数规则生成基本体，把每个用例的网格检查结果
//! 以 JSON 数组写到 stdout。用法：`forma-invariants <cases.json>`。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const forma_modeling = @import("zigui_forma_modeling");

const Mesh = forma_mesh.Mesh;
const Invariants = forma_mesh.Invariants;
const prim = forma_modeling.primitives;

/// 用例：`call` 是 Forma-Pipe 函数名，`args` 是它的位置参数。
const Case = struct {
    name: []const u8,
    call: []const u8,
    args: []const f64,
};

/// 输出：成功时有 `ok`，尺寸非法时有 `err`。
const Result = struct {
    name: []const u8,
    ok: ?Invariants = null,
    err: ?[]const u8 = null,
};

const Call = enum { box, cyl, cone, sphere, torus, pipe };

const CaseError = error{ UnknownCall, WrongArgCount };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: forma-invariants <cases.json>\n", .{});
        std.process.exit(2);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 20));
    const cases = try std.json.parseFromSliceLeaky([]Case, arena, text, .{});

    const results = try arena.alloc(Result, cases.len);
    for (cases, results) |c, *r| {
        r.* = .{ .name = c.name };
        var mesh = build(arena, c) catch |e| switch (e) {
            error.InvalidDimension => {
                r.err = @errorName(e);
                continue;
            },
            error.UnknownCall, error.WrongArgCount => {
                std.debug.print("bad case '{s}': {s}\n", .{ c.name, @errorName(e) });
                std.process.exit(2);
            },
            else => |other| return other,
        };
        _ = &mesh;
        r.ok = try Invariants.compute(arena, &mesh);
    }

    var buf: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buf);
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    try std.json.Stringify.value(results, opts, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

/// 按 Forma-Pipe 的位置参数取值：必填参数在前，最后一个可选参数是段数（缺省 32）；
/// 球和环的第二个段数取 `max(segs/2, 12)`。
fn build(gpa: std.mem.Allocator, c: Case) (prim.Error || CaseError)!Mesh {
    const call = std.meta.stringToEnum(Call, c.call) orelse return error.UnknownCall;
    const a = c.args;
    const required: usize = switch (call) {
        .sphere => 1,
        .cyl, .torus => 2,
        .box, .cone, .pipe => 3,
    };
    const optional: usize = if (call == .box) 0 else 1;
    if (a.len < required or a.len > required + optional) return error.WrongArgCount;
    return switch (call) {
        .box => prim.box(gpa, a[0], a[1], a[2], 1),
        .cyl => prim.cylinder(gpa, a[0], a[1], segsArg(a, 2), 1),
        .cone => prim.cone(gpa, a[0], a[1], a[2], segsArg(a, 3), 1),
        .sphere => blk: {
            const s = segsArg(a, 1);
            break :blk prim.sphere(gpa, a[0], s, @max(s / 2, 12), 1);
        },
        .torus => blk: {
            const s = segsArg(a, 2);
            break :blk prim.torus(gpa, a[0], a[1], s, @max(s / 2, 12), 1);
        },
        .pipe => prim.pipe(gpa, a[0], a[1], a[2], segsArg(a, 3), 1),
    };
}

/// 第 `i` 个参数作段数，缺省 32。负数和 NaN 得 0，过大时饱和。
fn segsArg(a: []const f64, i: usize) usize {
    const v = if (i < a.len) a[i] else 32;
    if (!(v > 0)) return 0;
    if (v >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) return std.math.maxInt(u32);
    return @intFromFloat(v);
}
