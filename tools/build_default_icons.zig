//! Stage the shipped Symbols assets and generate their compile-time lookup table.
const std = @import("std");
const source = "examples/extensions/symbols";
const family = "icon_themes/symbols/icon_theme.json";

pub fn add(b: *std.Build, module: *std.Build.Module) void {
    const root = b.path(source);
    const io = b.graph.io;
    const dir = b.root.openDir(io, source, .{ .iterate = true, .follow_symlinks = false }) catch |err|
        std.debug.panic("Cannot open shipped Symbols assets: {s}", .{@errorName(err)});
    defer dir.close(io);
    var walker = dir.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();

    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(root, "symbols", .{ .include_extensions = &.{ ".svg", ".json" } });
    b.dependOnDirectoryContents(root);
    var generated: std.Io.Writer.Allocating = .init(b.allocator);
    emit(b, &generated.writer, &walker) catch |err|
        std.debug.panic("Cannot index shipped Symbols assets: {s}", .{@errorName(err)});
    module.addAnonymousImport("autocode_default_icons", .{
        .root_source_file = files.add("symbols.zig", generated.written()),
    });
    b.installFile(source ++ "/LICENSE", "licenses/Symbols-LICENSE.txt");
}

fn emit(b: *std.Build, w: *std.Io.Writer, walker: *std.Io.Dir.Walker) !void {
    try w.writeAll("const std = @import(\"std\");\n" ++
        "pub const family = @embedFile(\"symbols/" ++ family ++ "\");\n" ++
        "pub const resources = std.StaticStringMap([]const u8).initComptime(.{\n");
    var arena: std.heap.ArenaAllocator = .init(b.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(b.graph.io)) |entry| switch (entry.kind) {
        .directory => b.dependOnDirectoryContents(b.path(b.fmt("{s}/{s}", .{ source, entry.path }))),
        .file => if (std.mem.endsWith(u8, entry.basename, ".svg")) {
            const path = try a.dupe(u8, entry.path);
            for (path) |*ch| if (ch.* == std.Io.Dir.path.sep) {
                ch.* = '/';
            };
            try paths.append(a, path);
        },
        else => return error.UnexpectedSymbolsEntry,
    };
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);
    for (paths.items) |path| {
        try w.writeAll("    .{ ");
        try w.printStringEscaped(path);
        try w.writeAll(", @embedFile(");
        try w.printStringEscaped(try std.mem.concat(a, u8, &.{ "symbols/", path }));
        try w.writeAll(") },\n");
    }
    try w.writeAll("});\n");
}
