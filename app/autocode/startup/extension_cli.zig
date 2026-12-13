//! Explicit, offline management of extensions installed in a Zig Autocode config directory.
const std = @import("std");
const settings = @import("autocode_settings");
const extensions = @import("autocode_extensions");
const runtime_dirs = @import("runtime_dirs.zig");
const registry = extensions.registry;
const usage =
    \\Usage: autocode-extensions [--config-dir <dir>] <command>
    \\Default configuration: data/ beside the executable.
    \\  list
    \\  install <source-dir> [--replace] [--dev]
    \\  reinstall <id>        re-read a --dev extension from its source
    \\  enable <id> | disable <id> | uninstall <id>
    \\Changes take effect the next time Autocode starts.
    \\
;

pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| {
        var buffer: [512]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
        stderr.interface.print("autocode-extensions: {s}\n", .{@errorName(err)}) catch return 1;
        if (err == error.InvalidArgument) stderr.interface.writeAll(usage) catch return 1;
        stderr.interface.flush() catch return 1;
        return 1;
    };
    return 0;
}

const Command = enum { list, install, reinstall, enable, disable, uninstall };

fn run(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        return std.Io.File.stdout().writeStreamingAll(init.io, usage);
    }
    var at: usize = 1;
    const override = if (args.len > at and std.mem.eql(u8, args[at], "--config-dir")) blk: {
        if (args.len < 4 or args[2].len == 0) return error.InvalidArgument;
        at = 3;
        break :blk args[2];
    } else null;
    if (args.len <= at) return error.InvalidArgument;
    const command = std.meta.stringToEnum(Command, args[at]) orelse return error.InvalidArgument;
    const action = try parseAction(command, args[at + 1 ..]);
    const io = init.io;
    const exe_dir = try runtime_dirs.openExeDir(io);
    defer exe_dir.close(io);
    const config = try runtime_dirs.openConfig(io, exe_dir, override);
    defer config.close(io);
    if (action) |change| {
        var prepared = try settings.Config.changeExtensions(init.gpa, io, config, change);
        prepared.deinit();
        return;
    }
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try list(init.gpa, io, config, &stdout.interface);
    try stdout.interface.flush();
}

/// Null means `list`.
fn parseAction(command: Command, rest: []const [:0]const u8) error{InvalidArgument}!?registry.Action {
    if (command == .list) return if (rest.len == 0) null else error.InvalidArgument;
    if (rest.len == 0 or rest[0].len == 0) return error.InvalidArgument;
    const target = rest[0];
    if (command != .install) {
        if (rest.len != 1) return error.InvalidArgument;
        return switch (command) {
            .reinstall => .{ .reinstall = target },
            .enable => .{ .enable = target },
            .disable => .{ .disable = target },
            .uninstall => .{ .uninstall = target },
            .list, .install => unreachable,
        };
    }
    var install: registry.Install = .{ .path = target };
    for (rest[1..]) |flag| {
        if (std.mem.eql(u8, flag, "--replace") and !install.replace) {
            install.replace = true;
        } else if (std.mem.eql(u8, flag, "--dev") and !install.dev) {
            install.dev = true;
        } else return error.InvalidArgument;
    }
    return .{ .install = install };
}

/// JSON metadata only; never prints licenses or contribution payloads.
fn list(gpa: std.mem.Allocator, io: std.Io, config: std.Io.Dir, out: *std.Io.Writer) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const items = try registry.snapshot(arena.allocator(), io, config);
    var writer: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try writer.beginArray();
    for (items) |item| try writer.write(.{
        .id = item.entry.id,
        .name = item.entry.name,
        .version = item.entry.version,
        .enabled = item.entry.enabled,
        .dev = item.entry.dev,
        .provides = item.entry.provides,
        .status = if (item.failure) |reason| reason else if (item.entry.enabled) "ok" else "disabled",
    });
    try writer.endArray();
    try out.writeByte('\n');
}
