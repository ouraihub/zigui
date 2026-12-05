//! Forma command-line evaluator and stdio MCP entry point.

const std = @import("std");
const lang = @import("zigui_forma_lang");
const scene_mod = @import("zigui_forma_scene");
const formats = @import("zigui_forma_formats");
const render = @import("zigui_forma_render");
const mcp = @import("forma_mcp.zig");
const blender = @import("blender_export.zig");

const Allocator = std.mem.Allocator;
const usage =
    \\Usage: forma eval <script.forma> [--part NAME] --out <file>
    \\       [--render preview.png] [--draw drawing.svg] [--size PIXELS]
    \\       forma mcp
    \\
    \\Formats: glb, stl, obj, 3mf, step, stp, png, svg, blend (requires Blender).
    \\Strict validation is on. If the scene contains multiple parts, select one with --part.
    \\Existing files are not replaced. Parent directories must already exist.
    \\
;

const Kind = enum {
    glb,
    stl,
    obj,
    three_mf,
    step,
    png,
    svg,
    blend,

    fn fromPath(path: []const u8) error{UnsupportedExtension}!Kind {
        const ext = std.fs.path.extension(path);
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(ext, ".glb")) return .glb;
        if (eq(ext, ".stl")) return .stl;
        if (eq(ext, ".obj")) return .obj;
        if (eq(ext, ".3mf")) return .three_mf;
        if (eq(ext, ".step") or eq(ext, ".stp")) return .step;
        if (eq(ext, ".png")) return .png;
        if (eq(ext, ".svg")) return .svg;
        if (eq(ext, ".blend")) return .blend;
        return error.UnsupportedExtension;
    }
};

const Options = struct {
    source: []const u8,
    part: ?[]const u8 = null,
    out: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    drawing: ?[]const u8 = null,
    size: ?usize = null,

    fn parse(args: []const [:0]const u8) !Options {
        if (args.len < 2 or !std.mem.eql(u8, args[0], "eval")) return error.InvalidArguments;
        var opts: Options = .{ .source = args[1] };
        var i: usize = 2;
        while (i < args.len) : (i += 2) {
            if (i + 1 == args.len or args[i + 1].len == 0) return error.MissingOptionValue;
            const key = args[i];
            const val = args[i + 1];
            if (std.mem.eql(u8, key, "--size")) {
                if (opts.size != null) return error.DuplicateOption;
                opts.size = std.fmt.parseInt(usize, val, 10) catch return error.InvalidSize;
                if (opts.size.? < 128 or opts.size.? > 2048) return error.InvalidSize;
                continue;
            }
            const slot = if (std.mem.eql(u8, key, "--part"))
                &opts.part
            else if (std.mem.eql(u8, key, "--out"))
                &opts.out
            else if (std.mem.eql(u8, key, "--render"))
                &opts.preview
            else if (std.mem.eql(u8, key, "--draw"))
                &opts.drawing
            else
                return error.UnknownOption;
            if (slot.* != null) return error.DuplicateOption;
            slot.* = val;
        }
        if (opts.out == null) return error.MissingOutput;
        return opts;
    }
};

const Output = struct {
    path: []const u8,
    kind: Kind,

    fn encode(
        self: Output,
        gpa: Allocator,
        part: *const scene_mod.Part,
        size: usize,
    ) (formats.Error || render.Error)![]u8 {
        return switch (self.kind) {
            .png => render.png(gpa, &part.mesh, size),
            .svg => render.svg(gpa, &part.mesh, part.name),
            .glb => formats.encode(gpa, &part.mesh, .glb),
            .blend => formats.encode(gpa, &part.mesh, .glb),
            .stl => formats.encode(gpa, &part.mesh, .stl),
            .obj => formats.encode(gpa, &part.mesh, .obj),
            .three_mf => formats.encode(gpa, &part.mesh, .three_mf),
            .step => formats.encode(gpa, &part.mesh, .step),
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var io = init.io;
    const loader: lang.Loader = .{ .context = &io, .load = loadMesh };
    if (args.len == 2 and std.mem.eql(u8, args[1], "mcp")) {
        return mcp.run(init, loader, exportPart);
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        return std.Io.File.stdout().writeStreamingAll(init.io, usage);
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(init.gpa);
    run(init, loader, opts, &diag) catch |err| {
        const message = if (diag.message.len > 0) diag.message else @errorName(err);
        std.debug.print("Forma: {s}\n", .{message});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init, loader: lang.Loader, opts: Options, diag: *scene_mod.Diagnostic) !void {
    const cwd = std.Io.Dir.cwd();
    const gpa = init.gpa;
    const io = init.io;
    const output: Output = .{ .path = opts.out.?, .kind = try Kind.fromPath(opts.out.?) };
    const preview: ?Output = if (opts.preview) |path| try previewOutput(path, .png) else null;
    const drawing: ?Output = if (opts.drawing) |path| try previewOutput(path, .svg) else null;
    const outputs = [_]?Output{ output, preview, drawing };

    const code = try cwd.readFileAlloc(io, opts.source, gpa, .limited(4 << 20));
    defer gpa.free(code);
    var scene: scene_mod.Scene = .{ .strict_manifold = true };
    defer scene.deinit(gpa);
    var observation = try lang.evalWithLoader(gpa, &scene, code, diag, loader);
    defer observation.deinit(gpa);
    const part = try select(&scene, opts.part, diag, gpa);

    // Stage bytes in temporary files before installing any output. Each install is atomic.
    var staged: [outputs.len]?std.Io.File.Atomic = @splat(null);
    defer for (&staged) |*slot| {
        if (slot.*) |*file| file.deinit(io);
    };
    for (outputs, &staged) |maybe_output, *slot| {
        const item = maybe_output orelse continue;
        slot.* = stageOutput(init, item, part, opts.size orelse 512) catch |err| {
            try diag.set(gpa, "{s}: {s}", .{ item.path, @errorName(err) });
            return err;
        };
    }
    for (&staged, outputs) |*slot, item| {
        if (slot.*) |*file| file.link(io) catch |err| {
            try diag.set(gpa, "{s}: {s}", .{ item.?.path, @errorName(err) });
            return err;
        };
    }

    var buf: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buf);
    try observation.writeText(&stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

fn exportPart(init: std.process.Init, scene: *const scene_mod.Scene, path: []const u8, name: ?[]const u8, size: usize, diag: *scene_mod.Diagnostic) !void {
    const gpa = init.gpa;
    const io = init.io;
    const kind = try Kind.fromPath(path);
    const parts = scene.partList();
    if (name == null and parts.len > 1) {
        try diag.set(gpa, "scene has {d} parts; specify the 'part' argument", .{parts.len});
        return error.PartRequired;
    }
    const part = try select(scene, name, diag, gpa);
    var file = try stageOutput(init, .{ .path = path, .kind = kind }, part, size);
    defer file.deinit(io);
    try file.link(io);
}

fn stageOutput(
    init: std.process.Init,
    output: Output,
    part: *const scene_mod.Part,
    size: usize,
) !std.Io.File.Atomic {
    const gpa = init.gpa;
    const io = init.io;
    const bytes = try output.encode(gpa, part, size);
    defer gpa.free(bytes);
    if (output.kind == .blend) return blender.stage(io, gpa, output.path, bytes, init.environ_map);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, output.path, .{});
    errdefer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    return file;
}

fn loadMesh(context: *anyopaque, gpa: Allocator, path: []const u8, yup: ?bool, op_id: u32) !@FieldType(scene_mod.Part, "mesh") {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const format = try formats.ImportFormat.fromPath(path);
    const io: *const std.Io = @ptrCast(@alignCast(context));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io.*, path, gpa, .limited(64 << 20));
    defer gpa.free(bytes);
    return formats.decode(gpa, bytes, format, .{ .yup = yup }, op_id);
}

fn previewOutput(path: []const u8, kind: Kind) !Output {
    if (try Kind.fromPath(path) != kind) return error.WrongPreviewExtension;
    return .{ .path = path, .kind = kind };
}

fn select(
    scene: *const scene_mod.Scene,
    name: ?[]const u8,
    diag: *scene_mod.Diagnostic,
    gpa: Allocator,
) (error{ NoParts, UnknownPart, PartRequired } || Allocator.Error)!*const scene_mod.Part {
    const parts = scene.partList();
    if (parts.len == 0) return error.NoParts;
    if (name) |n| {
        for (parts) |p| if (std.mem.eql(u8, p.name, n)) return p;
        try diag.set(gpa, "unknown part '{s}'", .{n});
        return error.UnknownPart;
    }
    if (parts.len == 1) return parts[0];
    try diag.set(gpa, "scene has {d} parts; choose one with --part NAME", .{parts.len});
    return error.PartRequired;
}
