//! Compares a frame's pixels with `tests/snapshots/<name>.png`. On a mismatch it writes
//! `<name>.actual.png` and `<name>.diff.png` (red where pixels differ) beside the baseline.
//! `zig build test -Dsnapshot-update=true` writes the baselines instead.
const std = @import("std");
const ui = @import("zigui_ui");
const options = @import("test_options");

/// Per-channel difference allowed for a pixel to count as the same.
const tolerance = 1;

/// Baselines are being rewritten: tests that must see a mismatch skip.
pub const updating = options.snapshot_update;

/// The directory baselines live in, relative to the build root.
pub const dir_path = options.snapshot_dir;

pub fn expect(pm: ui.Pixmap, name: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, options.snapshot_dir, .{});
    defer dir.close(io);
    var path_buf: [256]u8 = undefined;
    const base = try std.fmt.bufPrint(&path_buf, "{s}.png", .{name});
    const bytes = try ui.png.encode(gpa, pm);
    defer gpa.free(bytes);
    if (options.snapshot_update) {
        try dir.writeFile(io, .{ .sub_path = base, .data = bytes });
        return;
    }
    const want_bytes = dir.readFileAlloc(io, base, gpa, .limited(64 << 20)) catch |err| {
        std.debug.print(
            "snapshot {s}: no baseline ({t}); run with -Dsnapshot-update=true\n",
            .{ name, err },
        );
        try writeAside(dir, name, "actual", bytes);
        return error.SnapshotMissing;
    };
    defer gpa.free(want_bytes);
    var want = try ui.png.decode(gpa, want_bytes);
    defer want.deinit(gpa);
    if (want.w != pm.w or want.h != pm.h) {
        std.debug.print(
            "snapshot {s}: {d}x{d}, baseline {d}x{d}\n",
            .{ name, pm.w, pm.h, want.w, want.h },
        );
        try writeAside(dir, name, "actual", bytes);
        return error.SnapshotMismatch;
    }
    var diff = try ui.Pixmap.init(gpa, pm.w, pm.h);
    defer diff.deinit(gpa);
    var bad: usize = 0;
    for (pm.data, want.data, diff.data) |a, b, *d| {
        if (near(a, b)) {
            d.* = 0x40000000 | (a & 0x00ffffff) / 4; // the frame, faint
        } else {
            d.* = 0xffff0000;
            bad += 1;
        }
    }
    if (bad == 0) return;
    std.debug.print("snapshot {s}: {d} pixels differ\n", .{ name, bad });
    try writeAside(dir, name, "actual", bytes);
    const diff_bytes = try ui.png.encode(gpa, diff);
    defer gpa.free(diff_bytes);
    try writeAside(dir, name, "diff", diff_bytes);
    return error.SnapshotMismatch;
}

fn near(a: u32, b: u32) bool {
    var s: u5 = 0;
    while (true) : (s += 8) {
        const x: i32 = @intCast((a >> s) & 0xff);
        const y: i32 = @intCast((b >> s) & 0xff);
        if (@abs(x - y) > tolerance) return false;
        if (s == 24) return true;
    }
}

fn writeAside(dir: std.Io.Dir, name: []const u8, suffix: []const u8, bytes: []const u8) !void {
    var buf: [256]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, "{s}.{s}.png", .{ name, suffix });
    try dir.writeFile(std.testing.io, .{ .sub_path = p, .data = bytes });
}
