//! Test-only executable: JSONL echo, launch context inspection, and a live process tree.
const std = @import("std");
const proc = @import("zigui_proc");
const File = std.Io.File;
const input_limit = 1024;

extern "kernel32" fn SetEvent(std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingMode;
    const mode = args[1];
    if (std.mem.eql(u8, mode, "echo")) return echo(init.io, init.gpa);
    if (std.mem.eql(u8, mode, "context")) return context(init, args);
    if (std.mem.eql(u8, mode, "owner")) return owner(init, args[0]);
    if (std.mem.eql(u8, mode, "signal-if-inherited")) {
        if (args.len != 3) return error.MissingHandle;
        const handle = try std.fmt.parseInt(usize, args[2], 10);
        if (handle == 0) return error.InvalidHandle;
        // The test observes the actual event object, not reuse of its handle value.
        _ = SetEvent(@ptrFromInt(handle));
        return;
    }
    if (std.mem.eql(u8, mode, "branch")) {
        // Spawn normally so leaf inherits branch's job membership.
        _ = try std.process.spawn(init.io, .{
            .argv = &.{ args[0], "leaf" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
        });
        try publishPid(init.io, "branch.pid");
        return deadline(init.io, 30);
    }
    if (std.mem.eql(u8, mode, "leaf")) {
        try publishPid(init.io, "leaf.pid");
        return deadline(init.io, 30);
    }
    return error.UnknownMode;
}

fn echo(io: std.Io, allocator: std.mem.Allocator) !void {
    // Fail finitely even if the implementation being tested deadlocks a pipe.
    const timer = try std.Thread.spawn(.{}, deadline, .{ io, 30 });
    timer.detach();
    var in_buf: [input_limit + 2]u8 = undefined;
    var input = File.stdin().readerStreaming(io, &in_buf);
    var out_buf: [256]u8 = undefined;
    var output = File.stdout().writerStreaming(io, &out_buf);
    var reader = try proc.JsonlReader.init(&input.interface, input_limit);
    var count: usize = 0;
    while (try reader.next()) |line| {
        const value = try std.json.parseFromSlice(Message, allocator, line, .{});
        defer value.deinit();
        try proc.writeJsonl(&output.interface, value.value);
        try output.interface.flush();
        count += 1;
    }
    var stderr = File.stderr().writerStreaming(io, &.{});
    try stderr.interface.print("echoed {d}\n", .{count});
    std.process.exit(0);
}

const Message = struct { seq: usize, text: []const u8 };

fn context(init: std.process.Init, args: []const [:0]const u8) !void {
    var data: [32]u8 = undefined;
    const marker = try std.Io.Dir.cwd().readFile(init.io, "marker.txt", &data);
    var output = File.stdout().writerStreaming(init.io, &.{});
    try proc.writeJsonl(&output.interface, .{
        .exe = args[0],
        .args = args[2..],
        .marker = marker,
        .env = init.environ_map.get("ZIGUI_PROC_TEST"),
    });
}

fn owner(init: std.process.Init, exe: []const u8) !void {
    var child = try proc.Child.spawn(init.gpa, .{ .argv = &.{ exe, "branch" } });
    errdefer child.deinit();
    const timer = try std.Thread.spawn(.{}, deadline, .{ init.io, 30 });
    timer.detach();
    var buf: [1]u8 = undefined;
    var stdin = File.stdin().readerStreaming(init.io, &buf);
    if (try stdin.interface.takeByte() != '!') return error.BadExitSignal;
    // Deliberately bypass deinit: Windows must close the job at process exit.
    std.process.exit(23);
}

fn publishPid(io: std.Io, name: []const u8) !void {
    var text: [16]u8 = undefined;
    const pid = try std.fmt.bufPrint(&text, "{d}\n", .{std.os.windows.GetCurrentProcessId()});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = pid });
}

fn deadline(io: std.Io, seconds: i64) void {
    std.Io.sleep(io, .fromSeconds(seconds), .awake) catch std.process.exit(125);
    std.process.exit(124);
}
