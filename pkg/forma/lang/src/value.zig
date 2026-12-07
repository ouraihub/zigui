//! 脚本里的值、调用参数和出错上下文。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const forma_modeling = @import("zigui_forma_modeling");
const forma_scene = @import("zigui_forma_scene");

const Allocator = std.mem.Allocator;
const Mesh = forma_mesh.Mesh;
const Vec3 = forma_mesh.Vec3;
const Diagnostic = forma_scene.Diagnostic;

/// 脚本执行的错误。具体说明写在 `Diagnostic` 里。
pub const Error = error{
    /// 词法或语法错误。
    Syntax,
    /// 未知的标识符、函数或管道操作。
    Unknown,
    /// 值的类型不对。
    TypeMismatch,
    /// 缺少必需参数，或关键字参数名不被接受。
    Argument,
    /// 参数值不成立（非正尺寸、非有限结果等）。
    InvalidValue,
    /// 超出嵌套深度、语句数或批量点数上限。
    LimitExceeded,
    /// The host could not supply or decode the requested asset.
    ImportFailed,
} || forma_scene.Scene.Error || forma_modeling.primitives.Error ||
    forma_modeling.boolean.Error || forma_modeling.bevel.Error ||
    forma_modeling.shell.Error || forma_modeling.pattern.Error;

/// Host-owned asset lookup. The returned mesh is owned by the caller.
pub const Loader = struct {
    context: *anyopaque,
    load: *const fn (*anyopaque, Allocator, []const u8, ?bool, u32) anyerror!Mesh,
};

/// 值。`str` 借用源码；`list` 和 `mesh` 归值所有，用 `deinit` 释放。
pub const Value = union(enum) {
    num: f64,
    boolean: bool,
    str: []const u8,
    list: []Value,
    mesh: Mesh,

    pub fn deinit(self: *Value, gpa: Allocator) void {
        switch (self.*) {
            .list => |items| {
                for (items) |*v| v.deinit(gpa);
                gpa.free(items);
            },
            .mesh => |*m| m.deinit(gpa),
            else => {},
        }
        self.* = undefined;
    }

    pub fn clone(self: *const Value, gpa: Allocator) Allocator.Error!Value {
        return switch (self.*) {
            .list => |items| blk: {
                const out = try gpa.alloc(Value, items.len);
                var done: usize = 0;
                errdefer {
                    for (out[0..done]) |*v| v.deinit(gpa);
                    gpa.free(out);
                }
                for (items, out) |*src, *dst| {
                    dst.* = try src.clone(gpa);
                    done += 1;
                }
                break :blk .{ .list = out };
            },
            .mesh => |*m| .{ .mesh = try m.clone(gpa) },
            else => self.*,
        };
    }
};

/// 出错时写在说明前面的上下文，如 `line 3: box()` 或 `line 3: | move()`。
pub const Ctx = struct {
    gpa: Allocator,
    diag: *Diagnostic,
    text: []const u8,

    pub fn fail(self: Ctx, err: Error, comptime fmt: []const u8, args: anytype) Error {
        try self.diag.set(self.gpa, "{s}: " ++ fmt, .{self.text} ++ args);
        return err;
    }

    pub fn num(self: Ctx, v: *const Value) Error!f64 {
        return switch (v.*) {
            .num => |n| n,
            else => self.fail(error.TypeMismatch, "expected number", .{}),
        };
    }

    pub fn boolean(self: Ctx, v: *const Value) Error!bool {
        return switch (v.*) {
            .boolean => |b| b,
            .num => |n| n != 0,
            else => self.fail(error.TypeMismatch, "expected bool", .{}),
        };
    }

    pub fn str(self: Ctx, v: *const Value) Error![]const u8 {
        return switch (v.*) {
            .str => |s| s,
            else => self.fail(error.TypeMismatch, "expected string", .{}),
        };
    }

    pub fn mesh(self: Ctx, v: *const Value) Error!*const Mesh {
        return switch (v.*) {
            .mesh => |*m| m,
            else => self.fail(error.TypeMismatch, "expected mesh", .{}),
        };
    }

    pub fn vec3(self: Ctx, v: *const Value) Error!Vec3 {
        if (v.* == .list and v.list.len == 3) {
            const l = v.list;
            return .init(try self.num(&l[0]), try self.num(&l[1]), try self.num(&l[2]));
        }
        return self.fail(error.TypeMismatch, "expected 3-tuple (x, y, z)", .{});
    }

    /// `(x,y,z)` 或 `[(x,y,z), ...]`。结果归调用方所有。
    pub fn vec3List(self: Ctx, v: *const Value) Error![]Vec3 {
        if (v.* != .list)
            return self.fail(error.TypeMismatch, "expected (x,y,z) or [(x,y,z), ...]", .{});
        const items = v.list;
        if (items.len == 3 and items[0] == .num) {
            const out = try self.gpa.alloc(Vec3, 1);
            errdefer self.gpa.free(out);
            out[0] = try self.vec3(v);
            return out;
        }
        const out = try self.gpa.alloc(Vec3, items.len);
        errdefer self.gpa.free(out);
        for (items, out) |*it, *p| p.* = try self.vec3(it);
        return out;
    }
};

/// 调用参数，归本对象所有。
pub const Args = struct {
    pos: std.ArrayList(Value) = .empty,
    kw: std.ArrayList(Kw) = .empty,

    pub const Kw = struct { name: []const u8, value: Value };

    pub fn deinit(self: *Args, gpa: Allocator) void {
        for (self.pos.items) |*v| v.deinit(gpa);
        self.pos.deinit(gpa);
        for (self.kw.items) |*k| k.value.deinit(gpa);
        self.kw.deinit(gpa);
        self.* = undefined;
    }

    /// 关键字参数；同名出现多次时取最后一个。
    pub fn kwarg(self: *const Args, name: []const u8) ?*const Value {
        var i = self.kw.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.kw.items[i].name, name)) return &self.kw.items[i].value;
        }
        return null;
    }

    /// 依次找 `names` 中的关键字参数，都没有时返回 null。
    pub fn anyKw(self: *const Args, names: []const []const u8) ?*const Value {
        for (names) |n| if (self.kwarg(n)) |v| return v;
        return null;
    }

    pub fn posAt(self: *const Args, i: usize) ?*const Value {
        return if (i < self.pos.items.len) &self.pos.items[i] else null;
    }

    /// 先找关键字参数，再取第 `idx` 个位置参数，否则用缺省值；都没有时报缺参。
    pub fn num(
        self: *const Args,
        ctx: Ctx,
        idx: usize,
        names: []const []const u8,
        def: ?f64,
    ) Error!f64 {
        if (self.anyKw(names)) |v| return ctx.num(v);
        if (self.posAt(idx)) |v| return ctx.num(v);
        if (def) |d| return d;
        return ctx.fail(error.Argument, "missing argument '{s}' (pos {d})", .{ names[0], idx });
    }
};

/// 与参照引擎的 `f64 as usize`（32 位）相同：负数和 NaN 得 0，过大时饱和，否则截断。
pub fn toCount(v: f64) usize {
    if (!(v > 0)) return 0;
    if (v >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) return std.math.maxInt(u32);
    return @intFromFloat(v);
}
