//! Run from the build root; include new files even before they are tracked by Git.
const std = @import("std");
const Dir = std.Io.Dir;
const max_lines = 500;

/// Report every misplaced or oversized Zig source in one pass.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const cwd = Dir.cwd();
    var failed = try oversized(cwd, io, "build.zig", "");
    for ([_][]const u8{ "app", "pkg", "tools", "tests", "examples" }) |root| {
        const dir = try cwd.openDir(io, root, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var walker = try dir.walkSelectively(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory) {
                // Standalone examples have their own generated build trees.
                if (std.mem.eql(u8, root, "examples") and
                    (std.mem.eql(u8, entry.basename, ".zig-cache") or
                        std.mem.eql(u8, entry.basename, "zig-out") or
                        std.mem.eql(u8, entry.basename, "zig-pkg"))) continue;
                try walker.enter(io, entry);
                continue;
            }
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            if (std.mem.eql(u8, root, "pkg") and !allowedPkg(entry.path)) {
                std.debug.print("pkg/{s}: move implementation into its feature directory\n", .{
                    entry.path,
                });
                failed = true;
            }
            if (std.mem.eql(u8, root, "app") and !allowed(entry.path)) {
                const guide = "wiki/active/zigui/engineering.md section 4";
                std.debug.print("app/{s}: choose a feature directory ({s})\n", .{ entry.path, guide });
                failed = true;
            }
            if (try oversized(dir, io, entry.path, root)) failed = true;
        }
    }
    if (failed) return error.SourceLayoutViolation;
}

// Keep package entry points at the root; implementation files belong to a role directory.
fn allowedPkg(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    const package = parts.next() orelse return true;
    if (std.mem.eql(u8, package, "dataflow")) {
        const src = parts.next() orelse return true;
        if (!std.mem.eql(u8, src, "src")) return true;
        const file = parts.next() orelse return true;
        if (std.mem.eql(u8, file, "root.zig")) return parts.next() == null;
        return parts.next() != null;
    }
    return allowedUi(path);
}

fn allowedUi(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    if (!std.mem.eql(u8, parts.next().?, "ui")) return true;
    const src = parts.next() orelse return true;
    if (!std.mem.eql(u8, src, "src")) return true;
    const group = parts.next() orelse return true;
    const child = parts.next() orelse return std.mem.eql(u8, group, "root.zig");
    if (!std.mem.eql(u8, group, "platform")) return true;
    if (parts.next() == null) return std.mem.eql(u8, child, "root.zig");
    return !std.mem.eql(u8, child, "windows") or parts.next() != null;
}

fn allowed(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    if (!std.mem.eql(u8, parts.next().?, "autocode")) return true;
    const group = parts.next() orelse return true;
    const child = parts.next() orelse return std.mem.eql(u8, group, "main.zig") or
        std.mem.eql(u8, group, "workbench.zig");
    const sections = [_][]const u8{
        "startup", "host",       "shell", "contracts", "features", "platform", "i18n",   "icons",
        "agents",  "extensions", "lsp",   "project",   "provider", "settings", "syntax",
    };
    for (sections) |name| {
        if (std.mem.eql(u8, group, name)) break;
    } else return false;
    const file = parts.next() orelse {
        if (std.mem.eql(u8, group, "project"))
            return !family(child, "worker") and !family(child, "git");
        if (std.mem.eql(u8, group, "settings"))
            return std.mem.eql(u8, child, "root.zig") or std.mem.eql(u8, child, "settings_tests.zig");
        if (std.mem.eql(u8, group, "lsp")) return std.mem.eql(u8, child, "tests.zig");
        if (std.mem.eql(u8, group, "provider"))
            return std.mem.eql(u8, child, "root.zig") or std.mem.eql(u8, child, "test_helpers.zig");
        if (std.mem.eql(u8, group, "agents"))
            return std.mem.eql(u8, child, "events.zig") or std.mem.eql(u8, child, "peer_test.zig");
        if (std.mem.eql(u8, group, "shell")) return std.mem.eql(u8, child, "root.zig") or
            std.mem.eql(u8, child, "root_test.zig");
        return !std.mem.eql(u8, group, "host");
    };
    if (std.mem.eql(u8, child, "misc") or std.mem.eql(u8, child, "common")) return false;
    if (parts.next() != null) return true;
    if (std.mem.eql(u8, group, "platform") and std.mem.eql(u8, child, "windows")) return false;
    if (std.mem.eql(u8, group, "shell")) {
        if (std.mem.eql(u8, child, "editor")) return !family(file, "markdown");
        if (std.mem.eql(u8, child, "settings"))
            return std.mem.eql(u8, file, "settings_page.zig") or
                std.mem.eql(u8, file, "settings_page_test.zig");
        if (std.mem.eql(u8, child, "chat"))
            return std.mem.eql(u8, file, "conversation.zig") or
                std.mem.eql(u8, file, "conversation_test.zig");
    }
    return true;
}

fn family(file: []const u8, comptime name: []const u8) bool {
    return std.mem.eql(u8, file, name ++ ".zig") or std.mem.startsWith(u8, file, name ++ "_");
}

fn oversized(dir: Dir, io: std.Io, path: []const u8, root: []const u8) !bool {
    const file = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    var buffer: [32 * 1024]u8 = undefined;
    var offset: u64 = 0;
    var lines: usize = 0;
    var last: u8 = '\n';
    while (true) {
        const n = try file.readPositional(io, &.{&buffer}, offset);
        if (n == 0) break;
        const bytes = buffer[0..n];
        if (offset == 0 and (std.mem.startsWith(u8, bytes, "//! Generated by ") or
            std.mem.startsWith(u8, bytes, "//! Generated from "))) return false;
        lines += std.mem.count(u8, bytes, "\n");
        last = bytes[n - 1];
        offset += n;
    }
    if (last != '\n') lines += 1;
    if (lines <= max_lines) return false;
    std.debug.print("{s}{s}{s}: {d} lines (limit {d})\n", .{
        root, if (root.len == 0) "" else "/", path, lines, max_lines,
    });
    return true;
}
