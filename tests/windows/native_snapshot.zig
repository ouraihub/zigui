//! Snapshots drawn with this machine's fonts: baselines in `tests/snapshots/native/`, which
//! is not committed (fonts differ between machines). The first run writes the baseline; later
//! runs compare against it, writing `.actual.png` and `.diff.png` on a mismatch.
const std = @import("std");
const ui = @import("zigui_ui");
const options = @import("test_options");

const dir_path = "tests/snapshots/native";

pub fn expect(pm: ui.Pixmap, name: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
    defer dir.close(io);
    var buf: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(&buf, "{s}.png", .{name});
    const bytes = try ui.png.encode(gpa, pm);
    defer gpa.free(bytes);
    const limit: std.Io.Limit = .limited(64 << 20);
    const want_bytes = dir.readFileAlloc(io, file, gpa, limit) catch |err| switch (err) {
        error.FileNotFound => {
            if (@import("test_policy").strict) return error.MissingNativeSnapshotBaseline;
            try dir.writeFile(io, .{ .sub_path = file, .data = bytes });
            std.debug.print("native snapshot {s}: baseline written\n", .{name});
            return;
        },
        else => return err,
    };
    defer gpa.free(want_bytes);
    if (options.snapshot_update) {
        try dir.writeFile(io, .{ .sub_path = file, .data = bytes });
        return;
    }
    var want = try ui.png.decode(gpa, want_bytes);
    defer want.deinit(gpa);
    var bad: usize = 0;
    if (want.w == pm.w and want.h == pm.h) {
        for (pm.data, want.data) |a, b| {
            if (a != b) bad += 1;
        }
        if (bad == 0) return;
    }
    std.debug.print("native snapshot {s}: {d} pixels differ\n", .{ name, bad });
    const actual = try std.fmt.bufPrint(&buf, "{s}.actual.png", .{name});
    try dir.writeFile(io, .{ .sub_path = actual, .data = bytes });
    return error.SnapshotMismatch;
}
