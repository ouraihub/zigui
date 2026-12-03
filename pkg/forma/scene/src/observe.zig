//! 场景观测：每个零件一行摘要、相对上一次的变化、警告和查询结果，文字与参照引擎一致。

const std = @import("std");
const forma_mesh = @import("zigui_forma_mesh");
const Scene = @import("Scene.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Invariants = forma_mesh.Invariants;
const decimal = forma_mesh.decimal;

/// 一次观测的结果，归调用方所有。
pub const Observation = struct {
    /// 所有零件都是合格实体，且没有可能重叠的壳。
    ok: bool,
    /// 首行显示的耗时，调用方可在写出前改写。
    elapsed_ms: f64,
    part_count: usize,
    /// 首行之后的内容；没有时为空。
    body: []const u8,

    pub fn deinit(self: *Observation, gpa: Allocator) void {
        gpa.free(self.body);
        self.* = undefined;
    }

    /// 写出完整文字：`OK [<耗时>ms] parts=<n>`，其后每行一项。
    pub fn writeText(self: *const Observation, w: *Writer) Writer.Error!void {
        try w.print("OK [{f}ms] parts={d}", .{
            decimal.fixed(self.elapsed_ms, 2), self.part_count,
        });
        if (self.body.len > 0) {
            try w.writeByte('\n');
            try w.writeAll(self.body);
        }
    }
};

/// 某个零件在观测时的体积和面数，用于下一次观测时报告变化。
pub const PartStats = struct {
    name: []const u8,
    volume: f64,
    faces: usize,
};

/// 当前各零件的统计，名字已复制；用 `freeStats` 释放。
pub fn stats(gpa: Allocator, scene: *const Scene) Allocator.Error![]PartStats {
    const parts = scene.partList();
    const out = try gpa.alloc(PartStats, parts.len);
    var done: usize = 0;
    errdefer freeStats(gpa, out[0..done]);
    for (parts, out) |p, *s| {
        var inv = try Invariants.compute(gpa, &p.mesh);
        defer inv.deinit(gpa);
        s.* = .{ .name = try gpa.dupe(u8, p.name), .volume = inv.volume, .faces = inv.faces };
        done += 1;
    }
    return out;
}

pub fn freeStats(gpa: Allocator, list: []PartStats) void {
    for (list) |s| gpa.free(s.name);
    gpa.free(list);
}

fn boolText(b: bool) []const u8 {
    return if (b) "true" else "false";
}

const Texts = struct {
    items: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Texts, gpa: Allocator) void {
        for (self.items.items) |t| gpa.free(t);
        self.items.deinit(gpa);
    }

    fn add(
        self: *Texts,
        gpa: Allocator,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        try self.items.ensureUnusedCapacity(gpa, 1);
        self.items.appendAssumeCapacity(try std.fmt.allocPrint(gpa, fmt, args));
    }

    fn write(self: *const Texts, w: *Writer, sep: []const u8) Writer.Error!void {
        for (self.items.items, 0..) |t, i| {
            if (i > 0) try w.writeAll(sep);
            try w.writeAll(t);
        }
    }
};

/// 观测场景。`prev` 为上一次的统计时报告 `diff:` 行，否则不报告变化。
pub fn observe(
    gpa: Allocator,
    scene: *const Scene,
    elapsed_ms: f64,
    prev: ?[]const PartStats,
) Allocator.Error!Observation {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var warns: Texts = .{};
    defer warns.deinit(gpa);
    var diffs: Texts = .{};
    defer diffs.deinit(gpa);
    for (scene.warnings.items) |t| try warns.add(gpa, "{s}", .{t});

    const ok = writeParts(gpa, scene, prev, &out.writer, &warns, &diffs) catch |e| switch (e) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    writeTail(scene, &out.writer, &warns, &diffs) catch return error.OutOfMemory;
    return .{
        .ok = ok,
        .elapsed_ms = elapsed_ms,
        .part_count = scene.partList().len,
        .body = try out.toOwnedSlice(),
    };
}

fn writeParts(
    gpa: Allocator,
    scene: *const Scene,
    prev: ?[]const PartStats,
    w: *Writer,
    warns: *Texts,
    diffs: *Texts,
) (Writer.Error || Allocator.Error)!bool {
    var ok = true;
    for (scene.partList(), 0..) |p, i| {
        var inv = try Invariants.compute(gpa, &p.mesh);
        defer inv.deinit(gpa);
        if (!inv.watertight or !inv.consistent_winding or inv.non_manifold_edges > 0 or
            inv.nan_verts > 0 or inv.hasNegligibleVolume())
        {
            ok = false;
            try warns.add(gpa, "part '{s}' invalid solid (WT={s} CW={s} NM={d} B={d} vol={f})", .{
                p.name,                 boolText(inv.watertight), boolText(inv.consistent_winding),
                inv.non_manifold_edges, inv.boundary_edges,       decimal.sci(inv.volume, 3),
            });
        }
        if (inv.components > 1 and
            try forma_mesh.components.shellOverlap(gpa, &p.mesh) == .boxes_overlap)
        {
            ok = false;
            try warns.add(gpa, "part '{s}' has {d} shells with intersecting bounding boxes " ++
                "(exact overlap test not available yet)", .{ p.name, inv.components });
        }
        if (inv.degenerate_faces > 0) {
            try warns.add(gpa, "part '{s}' has {d} micro-sliver faces", .{
                p.name, inv.degenerate_faces,
            });
        }
        if (i > 0) try w.writeByte('\n');
        try inv.writeSummary(w, p.name);

        const old_list = prev orelse continue;
        const old = for (old_list) |s| {
            if (std.mem.eql(u8, s.name, p.name)) break s;
        } else null;
        if (old) |o| {
            const dv = inv.volume - o.volume;
            const df = @as(i64, @intCast(inv.faces)) - @as(i64, @intCast(o.faces));
            if (@abs(dv) > 1e-4 or df != 0) {
                try diffs.add(gpa, "{s}: vol {f} -> {f} | F {s}{d}", .{
                    p.name,
                    decimal.signedFixed(dv, 3),
                    decimal.fixed(inv.volume, 3),
                    if (df >= 0) "+" else "",
                    df,
                });
            }
        } else {
            try diffs.add(gpa, "+{s} (vol={f})", .{ p.name, decimal.fixed(inv.volume, 3) });
        }
    }
    if (prev) |old_list| for (old_list) |o| {
        if (scene.getPart(o.name) == null) try diffs.add(gpa, "-{s}", .{o.name});
    };
    return ok;
}

fn writeTail(
    scene: *const Scene,
    w: *Writer,
    warns: *const Texts,
    diffs: *const Texts,
) Writer.Error!void {
    const started = scene.partList().len > 0;
    var need_nl = started;
    if (diffs.items.items.len > 0) {
        if (need_nl) try w.writeByte('\n');
        try w.writeAll("diff: ");
        try diffs.write(w, "; ");
        need_nl = true;
    }
    if (warns.items.items.len > 0) {
        if (need_nl) try w.writeByte('\n');
        try w.writeAll("WARN: ");
        try warns.write(w, " | ");
        need_nl = true;
    }
    for (scene.notes.items) |n| {
        if (need_nl) try w.writeByte('\n');
        try w.print("query: {s}", .{n});
        need_nl = true;
    }
}
