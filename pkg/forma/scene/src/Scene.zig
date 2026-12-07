//! 多零件建模场景：零件按名字排序存放，检查点和撤销栈只共享零件不复制网格，
//! 写入零件时检查网格。单线程使用。不持有分配器，方法显式接收 `gpa`。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const Diagnostic = @import("Diagnostic.zig");
const Part = @import("Part.zig");
const observe_mod = @import("observe.zig");

const Allocator = std.mem.Allocator;
const Mesh = forma_mesh.Mesh;
const Invariants = forma_mesh.Invariants;
const decimal = forma_mesh.decimal;
const Scene = @This();

pub const Error = error{
    UnknownPart,
    UnknownCheckpoint,
    NothingToUndo,
    /// 操作参数不成立，例如零件面数超出上限。
    OpFailed,
    /// strict 模式下网格不是合格实体。
    InvariantViolation,
    /// 壳的包围盒相交，判断是否真的重叠需要尚未移植的三角形求交。
    Unsupported,
    UnknownTxAction,
} || Allocator.Error;

/// 某一时刻全部零件的引用，持有每个零件的一个引用。
pub const Snapshot = struct {
    parts: []*Part,
    op_counter: u32,
    latest: ?*Part,

    pub fn deinit(self: *Snapshot, gpa: Allocator) void {
        for (self.parts) |p| p.release(gpa);
        gpa.free(self.parts);
        self.* = undefined;
    }

    fn clone(self: *const Snapshot, gpa: Allocator) Allocator.Error!Snapshot {
        const parts = try gpa.dupe(*Part, self.parts);
        for (parts) |p| _ = p.retain();
        return .{ .parts = parts, .op_counter = self.op_counter, .latest = self.latest };
    }
};

const Checkpoint = struct { name: []const u8, snap: Snapshot };

pub const max_undo = 64;
pub const max_checkpoints = 64;

/// 内部字段：零件，按名字字节序排列，名字唯一。
parts: std.ArrayList(*Part) = .empty,
/// Borrows an entry from parts; snapshots borrow from their own retained entries.
latest: ?*Part = null,
/// 内部字段：检查点，按名字字节序排列。
checkpoints: std.ArrayList(Checkpoint) = .empty,
/// 内部字段：撤销栈，最早的在前，最多 `max_undo` 项。
undo_stack: std.ArrayList(Snapshot) = .empty,
/// 内部字段：操作编号计数。
op_counter: u32 = 0,
/// strict 模式：写入的零件必须是合格实体。
strict_manifold: bool = false,
/// 单个零件的面数上限；0 表示不限。
max_faces_per_part: usize = 200_000,
/// 单次脚本的语句数上限；0 表示不限。
max_statements: usize = 4_096,
/// 本次脚本的查询结果，每行一条，归场景所有。
notes: std.ArrayList([]const u8) = .empty,
/// 本次脚本的警告，归场景所有。
warnings: std.ArrayList([]const u8) = .empty,

pub const empty: Scene = .{};

pub const Observation = observe_mod.Observation;
pub const PartStats = observe_mod.PartStats;
pub const observe = observe_mod.observe;
pub const stats = observe_mod.stats;
pub const freeStats = observe_mod.freeStats;

pub fn deinit(self: *Scene, gpa: Allocator) void {
    for (self.parts.items) |p| p.release(gpa);
    self.parts.deinit(gpa);
    for (self.checkpoints.items) |*c| {
        gpa.free(c.name);
        c.snap.deinit(gpa);
    }
    self.checkpoints.deinit(gpa);
    for (self.undo_stack.items) |*s| s.deinit(gpa);
    self.undo_stack.deinit(gpa);
    self.clearMessages(gpa);
    self.notes.deinit(gpa);
    self.warnings.deinit(gpa);
    self.* = undefined;
}

/// 全部零件，按名字排序；只读视图，下一次修改场景后失效。
pub fn partList(self: *const Scene) []const *Part {
    return self.parts.items;
}

fn findPart(self: *const Scene, name: []const u8) struct { found: bool, index: usize } {
    const items = self.parts.items;
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, items[mid].name, name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return .{ .found = true, .index = mid },
        }
    }
    return .{ .found = false, .index = lo };
}

/// 零件网格；借用，下一次修改场景后失效。
pub fn getPart(self: *const Scene, name: []const u8) ?*const Mesh {
    const r = self.findPart(name);
    return if (r.found) &self.parts.items[r.index].mesh else null;
}

/// Borrow a named or last-modified mesh. If no latest part survives, append the
/// remaining meshes into the caller's empty `merged` buffer without a union.
pub fn exportMesh(self: *const Scene, gpa: Allocator, name: ?[]const u8, merged: *Mesh) (Mesh.Error || error{ UnknownPart, NoParts })!*const Mesh {
    if (name) |n| return self.getPart(n) orelse error.UnknownPart;
    if (self.latest) |latest| return &latest.mesh;
    const parts = self.partList();
    if (parts.len == 0) return error.NoParts;
    if (parts.len == 1) return &parts[0].mesh;
    for (parts) |p| try merged.appendMesh(gpa, &p.mesh);
    return merged;
}

/// 复制 `mesh` 写入名为 `name` 的零件（已有则替换）。没有开放边而体积为负时翻转环绕方向。
/// strict 模式下网格不合格时拒绝，场景不变。
pub fn setPart(
    self: *Scene,
    gpa: Allocator,
    name: []const u8,
    mesh: *const Mesh,
    diag: *Diagnostic,
) Error!void {
    if (self.max_faces_per_part > 0 and mesh.faces.items.len > self.max_faces_per_part) {
        const fmt = "operation failed: part '{s}' has {d} faces, exceeding safety budget ({d})";
        try diag.set(gpa, fmt, .{
            name, mesh.faces.items.len, self.max_faces_per_part,
        });
        return error.OpFailed;
    }
    var copy = try mesh.clone(gpa);
    errdefer copy.deinit(gpa);
    var inv = try Invariants.compute(gpa, &copy);
    defer inv.deinit(gpa);
    if (inv.boundary_edges == 0 and inv.signed_volume < 0) {
        copy.flipWinding();
        const again = try Invariants.compute(gpa, &copy);
        inv.deinit(gpa);
        inv = again;
    }
    if (self.strict_manifold) try self.checkStrict(gpa, name, &copy, &inv, diag);

    // 先预留位置，零件创建后不再有可能失败的步骤，网格的所有权只转移一次。
    try self.parts.ensureUnusedCapacity(gpa, 1);
    const part = try Part.create(gpa, name, copy);
    const r = self.findPart(name);
    if (r.found) {
        self.parts.items[r.index].release(gpa);
        self.parts.items[r.index] = part;
    } else {
        self.parts.insertAssumeCapacity(r.index, part);
    }
    self.latest = part;
}

fn checkStrict(
    self: *const Scene,
    gpa: Allocator,
    name: []const u8,
    mesh: *const Mesh,
    inv: *const Invariants,
    diag: *Diagnostic,
) Error!void {
    _ = self;
    const pre = "invariant violation on '{s}': ";
    const post = " (auto-rolled back)";
    if (!inv.watertight or !inv.consistent_winding or inv.non_manifold_edges > 0 or
        inv.nan_verts > 0)
    {
        const fmt = pre ++ "non-manifold result (WT={}, CW={}, NM={d}, B={d}, NaN={d})" ++ post;
        try diag.set(gpa, fmt, .{
            name,               inv.watertight, inv.consistent_winding, inv.non_manifold_edges,
            inv.boundary_edges, inv.nan_verts,
        });
        return error.InvariantViolation;
    }
    if (inv.hasNegligibleVolume()) {
        try diag.set(gpa, pre ++ "zero or negligible volume solid (vol={f})" ++ post, .{
            name, decimal.sci(inv.signed_volume, 3),
        });
        return error.InvariantViolation;
    }
    if (inv.components > 1 and try forma_mesh.components.shellOverlap(gpa, mesh) == .overlap) {
        try diag.set(gpa, pre ++ "overlapping shells; use a union or separate the parts" ++ post,
            .{name});
        return error.InvariantViolation;
    }
}

/// 删除零件；不存在时报错并列出现有零件。
pub fn removePart(self: *Scene, gpa: Allocator, name: []const u8, diag: *Diagnostic) Error!void {
    const r = self.findPart(name);
    if (!r.found) return self.unknownPart(gpa, name, diag);
    const part = self.parts.orderedRemove(r.index);
    if (self.latest == part) self.latest = null;
    part.release(gpa);
}

fn unknownPart(self: *const Scene, gpa: Allocator, name: []const u8, diag: *Diagnostic) Error {
    var list: std.Io.Writer.Allocating = .init(gpa);
    defer list.deinit();
    if (self.parts.items.len == 0) {
        list.writer.writeAll("none") catch return error.OutOfMemory;
    } else for (self.parts.items, 0..) |p, i| {
        if (i > 0) list.writer.writeAll(", ") catch return error.OutOfMemory;
        list.writer.writeAll(p.name) catch return error.OutOfMemory;
    }
    try diag.set(gpa, "unknown part '{s}' (existing parts: {s})", .{ name, list.written() });
    return error.UnknownPart;
}

fn snapshot(self: *const Scene, gpa: Allocator) Allocator.Error!Snapshot {
    const parts = try gpa.dupe(*Part, self.parts.items);
    for (parts) |p| _ = p.retain();
    return .{ .parts = parts, .op_counter = self.op_counter, .latest = self.latest };
}

/// A separate scene for one script, sharing immutable meshes but not history lists.
pub fn forkForScript(self: *const Scene, gpa: Allocator) Allocator.Error!Scene {
    var out: Scene = .{
        .strict_manifold = self.strict_manifold,
        .max_faces_per_part = self.max_faces_per_part,
        .max_statements = self.max_statements,
    };
    errdefer out.deinit(gpa);
    out.restore(gpa, try self.snapshot(gpa));
    try out.undo_stack.ensureTotalCapacity(gpa, self.undo_stack.items.len + 1);
    for (self.undo_stack.items) |*snap| {
        out.undo_stack.appendAssumeCapacity(try snap.clone(gpa));
    }
    try out.checkpoints.ensureTotalCapacity(gpa, self.checkpoints.items.len);
    for (self.checkpoints.items) |*entry| {
        const name = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(name);
        const snap = try entry.snap.clone(gpa);
        out.checkpoints.appendAssumeCapacity(.{ .name = name, .snap = snap });
    }
    return out;
}

/// 用快照替换当前零件，接管快照。
fn restore(self: *Scene, gpa: Allocator, snap: Snapshot) void {
    for (self.parts.items) |p| p.release(gpa);
    self.parts.deinit(gpa);
    self.parts = .fromOwnedSlice(snap.parts);
    self.op_counter = snap.op_counter;
    self.latest = snap.latest;
}

/// 保存或覆盖检查点。已满且是新名字时，先丢掉字节序最小的检查点。
pub fn checkpoint(self: *Scene, gpa: Allocator, name: []const u8) Allocator.Error!void {
    var snap = try self.snapshot(gpa);
    errdefer snap.deinit(gpa);
    for (self.checkpoints.items) |*c| if (std.mem.eql(u8, c.name, name)) {
        c.snap.deinit(gpa);
        c.snap = snap;
        return;
    };
    const owned = try gpa.dupe(u8, name);
    errdefer gpa.free(owned);
    try self.checkpoints.ensureUnusedCapacity(gpa, 1);
    if (self.checkpoints.items.len >= max_checkpoints) {
        var oldest = self.checkpoints.orderedRemove(0);
        gpa.free(oldest.name);
        oldest.snap.deinit(gpa);
    }
    var at: usize = 0;
    while (at < self.checkpoints.items.len and
        std.mem.order(u8, self.checkpoints.items[at].name, name) == .lt) at += 1;
    self.checkpoints.insertAssumeCapacity(at, .{ .name = owned, .snap = snap });
}

/// 回到检查点；当前状态先压入撤销栈，检查点保留。
pub fn rollback(self: *Scene, gpa: Allocator, name: []const u8, diag: *Diagnostic) Error!void {
    for (self.checkpoints.items) |*c| if (std.mem.eql(u8, c.name, name)) {
        var snap = try c.snap.clone(gpa);
        errdefer snap.deinit(gpa);
        try self.pushUndo(gpa);
        self.restore(gpa, snap);
        return;
    };
    try diag.set(gpa, "unknown checkpoint '{s}'", .{name});
    return error.UnknownCheckpoint;
}

/// 压入当前状态；超过 `max_undo` 时丢掉最早的。
pub fn pushUndo(self: *Scene, gpa: Allocator) Allocator.Error!void {
    var snap = try self.snapshot(gpa);
    errdefer snap.deinit(gpa);
    try self.undo_stack.ensureUnusedCapacity(gpa, 1);
    self.undo_stack.appendAssumeCapacity(snap);
    if (self.undo_stack.items.len > max_undo) {
        var oldest = self.undo_stack.orderedRemove(0);
        oldest.deinit(gpa);
    }
}

/// 弹出撤销栈恢复；栈空时返回 false。
pub fn popUndo(self: *Scene, gpa: Allocator) bool {
    const snap = self.undo_stack.pop() orelse return false;
    self.restore(gpa, snap);
    return true;
}

pub fn undo(self: *Scene, gpa: Allocator, diag: *Diagnostic) Error!void {
    if (self.popUndo(gpa)) return;
    try diag.set(gpa, "nothing to undo", .{});
    return error.NothingToUndo;
}

pub fn nextOp(self: *Scene) u32 {
    self.op_counter += 1;
    return self.op_counter;
}

pub fn addNote(self: *Scene, gpa: Allocator, text: []const u8) Allocator.Error!void {
    try addOwned(gpa, &self.notes, text);
}

pub fn addWarning(self: *Scene, gpa: Allocator, text: []const u8) Allocator.Error!void {
    try addOwned(gpa, &self.warnings, text);
}

fn addOwned(
    gpa: Allocator,
    list: *std.ArrayList([]const u8),
    text: []const u8,
) Allocator.Error!void {
    try list.ensureUnusedCapacity(gpa, 1);
    list.appendAssumeCapacity(try gpa.dupe(u8, text));
}

/// 清空本次脚本的查询结果和警告。
pub fn clearMessages(self: *Scene, gpa: Allocator) void {
    for (self.notes.items) |n| gpa.free(n);
    self.notes.clearRetainingCapacity();
    for (self.warnings.items) |w| gpa.free(w);
    self.warnings.clearRetainingCapacity();
}

/// 事务控制：checkpoint / rollback / undo / reset。返回给 agent 的回复文字，调用方释放。
pub fn tx(
    self: *Scene,
    gpa: Allocator,
    action: []const u8,
    tag: []const u8,
    diag: *Diagnostic,
) Error![]u8 {
    const eq = std.mem.eql;
    if (eq(u8, action, "checkpoint")) {
        try self.checkpoint(gpa, tag);
        return std.fmt.allocPrint(gpa, "OK checkpoint '{s}' saved (parts={d})", .{
            tag, self.parts.items.len,
        });
    }
    if (eq(u8, action, "rollback")) {
        try self.rollback(gpa, tag, diag);
        return self.replyWithScene(gpa, "OK rolled back to '{s}'\n", .{tag});
    }
    if (eq(u8, action, "undo")) {
        try self.undo(gpa, diag);
        return self.replyWithScene(gpa, "OK undo\n", .{});
    }
    if (eq(u8, action, "reset")) {
        self.deinit(gpa);
        self.* = .empty;
        return gpa.dupe(u8, "OK scene reset");
    }
    try diag.set(gpa, "unknown tx action '{s}'", .{action});
    return error.UnknownTxAction;
}

fn replyWithScene(
    self: *const Scene,
    gpa: Allocator,
    comptime fmt: []const u8,
    args: anytype,
) Error![]u8 {
    var obs = try observe_mod.observe(gpa, self, 0, null);
    defer obs.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    out.writer.print(fmt, args) catch return error.OutOfMemory;
    obs.writeText(&out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}
