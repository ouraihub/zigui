const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

const convert =
    \\import bpy, sys
    \\source, target = sys.argv[sys.argv.index('--') + 1:]
    \\bpy.ops.wm.read_factory_settings(use_empty=True)
    \\if bpy.ops.import_scene.gltf(filepath=source) != {'FINISHED'}:
    \\    raise RuntimeError('Could not import GLB')
    \\bpy.ops.file.pack_all()
    \\if bpy.ops.wm.save_as_mainfile(filepath=target, compress=False) != {'FINISHED'}:
    \\    raise RuntimeError('Could not save blend')
;

/// Converts a GLB without publishing `path`. Keep `path` alive, publish via
/// Atomic.link (which refuses to overwrite), and always call Atomic.deinit.
/// FORMA_BLENDER (or BLENDER_BIN) can specify the executable file path.
pub fn stage(io: Io, gpa: Allocator, path: []const u8, glb: []const u8, environ_map: ?*const std.process.Environ.Map) !Io.File.Atomic {
    const cwd: Dir = .cwd();
    const parent = Dir.path.dirname(path) orelse ".";
    const workspace = try makeWorkspace(io, cwd, parent, gpa);
    defer gpa.free(workspace);
    defer {
        const previous = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(previous);
        cwd.deleteTree(io, workspace) catch {};
    }

    // Blender expects absolute paths. Pass them as arguments, never Python code.
    const abs_workspace = try cwd.realPathFileAlloc(io, workspace, gpa);
    defer gpa.free(abs_workspace);
    const source = try Dir.path.join(gpa, &.{ abs_workspace, "source.glb" });
    defer gpa.free(source);
    const target = try Dir.path.join(gpa, &.{ abs_workspace, "output.blend" });
    defer gpa.free(target);

    try cwd.writeFile(io, .{ .sub_path = source, .data = glb, .flags = .{ .exclusive = true } });
    try convertWithBlender(io, gpa, source, target, environ_map);

    const output = cwd.openFile(io, target, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.BlenderMissingOutput,
        else => |e| return e,
    };
    defer output.close(io);
    var read_buf: [4096]u8 = undefined;
    var reader = output.reader(io, &read_buf);
    const header = reader.interface.peek(7) catch |err| switch (err) {
        error.EndOfStream => return error.InvalidBlendOutput,
        error.ReadFailed => return reader.err.?,
    };
    if (!std.mem.eql(u8, header, "BLENDER")) return error.InvalidBlendOutput;

    var atomic = try cwd.createFileAtomic(io, path, .{});
    errdefer {
        const previous = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(previous);
        atomic.deinit(io);
    }
    var write_buf: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &write_buf);
    _ = reader.interface.streamRemaining(&writer.interface) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.WriteFailed => return writer.err.?,
    };
    try writer.flush();
    return atomic;
}

fn makeWorkspace(io: Io, cwd: Dir, parent: []const u8, gpa: Allocator) ![]u8 {
    const permissions: Dir.Permissions = if (Dir.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;
    while (true) {
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        const suffix = ".forma-blender-".* ++ std.fmt.hex(nonce);
        const workspace = try Dir.path.join(gpa, &.{ parent, &suffix });
        errdefer gpa.free(workspace);
        cwd.createDir(io, workspace, permissions) catch |err| switch (err) {
            error.PathAlreadyExists => {
                gpa.free(workspace);
                continue;
            },
            else => |e| return e,
        };
        return workspace;
    }
}

fn convertWithBlender(io: Io, gpa: Allocator, source: []const u8, target: []const u8, env: ?*const std.process.Environ.Map) !void {
    const map = env orelse return convertDefault(io, source, target);
    if (blenderOverride(map)) |configured| {
        const resolved: ?[:0]u8 = if (builtin.os.tag == .windows)
            Dir.cwd().realPathFileAlloc(io, configured, gpa) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return error.BlenderNotFound,
                else => |e| return e,
            }
        else
            null;
        defer if (resolved) |absolute| gpa.free(absolute);
        const exe: []const u8 = if (resolved) |absolute| absolute else configured;
        if (builtin.os.tag == .windows and !std.ascii.eqlIgnoreCase(Dir.path.extension(exe), ".exe"))
            return error.InvalidBlenderExecutable;
        return runBlender(io, exe, .{ .path = .cwd() }, source, target) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => error.BlenderNotFound,
            else => |e| e,
        };
    }
    if (convertDefault(io, source, target)) |_| return else |err| switch (err) {
        error.BlenderNotFound => {},
        else => |e| return e,
    }
    if (builtin.os.tag != .windows) return error.BlenderNotFound;
    const program_files = map.get("ProgramW6432") orelse map.get("ProgramFiles") orelse return error.BlenderNotFound;
    const foundation = try Dir.path.join(gpa, &.{ program_files, "Blender Foundation" });
    defer gpa.free(foundation);
    const installs = Dir.cwd().openDir(io, foundation, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.BlenderNotFound,
        else => |e| return e,
    };
    defer installs.close(io);
    var it = installs.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "Blender ")) continue;
        const exe = try Dir.path.join(gpa, &.{ foundation, entry.name, "blender.exe" });
        defer gpa.free(exe);
        runBlender(io, exe, .{ .path = .cwd() }, source, target) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => |e| return e,
        };
        return;
    }
    return error.BlenderNotFound;
}

fn blenderOverride(map: *const std.process.Environ.Map) ?[]const u8 {
    for ([_][]const u8{ "FORMA_BLENDER", "BLENDER_BIN" }) |key| {
        if (map.get(key)) |value| if (value.len != 0) return value;
    }
    return null;
}

fn convertDefault(io: Io, source: []const u8, target: []const u8) !void {
    const name = if (builtin.os.tag == .windows) "blender.exe" else "blender";
    runBlender(io, name, .search, source, target) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            if (builtin.os.tag == .macos) {
                return runBlender(io, "/Applications/Blender.app/Contents/MacOS/Blender", .{ .path = .cwd() }, source, target) catch |e| switch (e) {
                    error.FileNotFound, error.NotDir => error.BlenderNotFound,
                    else => |failure| failure,
                };
            }
            return error.BlenderNotFound;
        },
        else => |e| return e,
    };
}

fn runBlender(io: Io, exe: []const u8, mode: std.process.ReplaceOptions.Exe, source: []const u8, target: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .exe = mode,
        .argv = &.{ exe, "--background", "--factory-startup", "--disable-autoexec", "--python-exit-code", "1", "--python-expr", convert, "--", source, target },
        .stdin = .ignore,
        .stdout = .ignore,
        .create_no_window = builtin.os.tag == .windows,
    });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.BlenderConversionFailed;
}
