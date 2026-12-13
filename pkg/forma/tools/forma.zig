//! Forma command-line evaluator and stdio MCP entry point.

const std = @import("std");
const lang = @import("zigui_forma_lang");
const scene_mod = @import("zigui_forma_scene");
const formats = @import("zigui_forma_formats");
const render = @import("zigui_forma_render");
const mcp = @import("forma_mcp.zig");
const blender = @import("blender_export.zig");
const geometry = @import("zigui_forma_mesh");
const Mesh = geometry.Mesh;

const Allocator = std.mem.Allocator;
const usage =
    \\Usage: forma eval [file|-] [--dialect pipe|compact] [--strict|--no-strict] [--json]
    \\       [--part NAME] [--scene] [--out FILE] [--render PNG] [--draw SVG] [--size PIXELS]
    \\       forma render|draw --out FILE [file|-]
    \\       forma spec [--dialect pipe|compact] [--topic NAME] [--gbnf]
    \\       forma version | forma mcp
    \\
    \\Formats: glb, stl, obj, 3mf, step, stp, png, svg, blend (requires Blender).
    \\Strict validation is on by default. Without --part, export the last modified part.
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
    source: ?[]const u8 = null,
    dialect: lang.Dialect = .pipe,
    strict: bool = true,
    json: bool = false,
    scene: bool = false,
    part: ?[]const u8 = null,
    out: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    drawing: ?[]const u8 = null,
    size: ?usize = null,

    fn parse(args: []const [:0]const u8) !Options {
        if (args.len == 0) return error.InvalidArguments;
        const eq = std.mem.eql;
        const mode: enum { eval, render, draw } = if (eq(u8, args[0], "eval")) .eval else if (eq(u8, args[0], "render")) .render else if (eq(u8, args[0], "draw")) .draw else return error.InvalidArguments;
        var opts: Options = .{};
        var i: usize = 1;
        while (i < args.len) {
            const key = args[i];
            i += 1;
            if (eq(u8, key, "--json")) {
                opts.json = true;
                continue;
            }
            if (eq(u8, key, "--scene")) {
                opts.scene = true;
                continue;
            }
            if (eq(u8, key, "--strict") or eq(u8, key, "--no-strict")) {
                opts.strict = eq(u8, key, "--strict");
                continue;
            }
            if (!std.mem.startsWith(u8, key, "-") or eq(u8, key, "-")) {
                if (opts.source != null) return error.DuplicateInput;
                opts.source = key;
                continue;
            }
            if (i == args.len or args[i].len == 0) return error.MissingOptionValue;
            const val = args[i];
            i += 1;
            if (eq(u8, key, "--dialect") or eq(u8, key, "-d")) {
                opts.dialect = lang.Dialect.parse(val) orelse return error.InvalidDialect;
                continue;
            }
            if (std.mem.eql(u8, key, "--size")) {
                if (opts.size != null) return error.DuplicateOption;
                opts.size = std.fmt.parseInt(usize, val, 10) catch return error.InvalidSize;
                if (opts.size.? < 128 or opts.size.? > 2048) return error.InvalidSize;
                continue;
            }
            const slot = if (std.mem.eql(u8, key, "--part"))
                &opts.part
            else if (eq(u8, key, "--out") or eq(u8, key, "-o"))
                switch (mode) {
                    .eval => &opts.out,
                    .render => &opts.preview,
                    .draw => &opts.drawing,
                }
            else if (std.mem.eql(u8, key, "--render"))
                &opts.preview
            else if (std.mem.eql(u8, key, "--draw"))
                &opts.drawing
            else
                return error.UnknownOption;
            if (slot.* != null) return error.DuplicateOption;
            slot.* = val;
        }
        if ((mode == .render and opts.preview == null) or (mode == .draw and opts.drawing == null)) return error.MissingOutput;
        if (opts.scene and (opts.out == null or opts.part != null or try Kind.fromPath(opts.out.?) != .glb)) return error.SceneRequiresGlb;
        return opts;
    }
};

const Output = struct {
    path: []const u8,
    kind: Kind,

    fn encode(
        self: Output,
        gpa: Allocator,
        mesh: *const Mesh,
        size: usize,
        title: []const u8,
    ) (formats.Error || render.Error)![]u8 {
        return switch (self.kind) {
            .png => render.png(gpa, mesh, size),
            .svg => render.svg(gpa, mesh, title),
            .glb, .blend => formats.encode(gpa, mesh, .glb),
            .stl => formats.encode(gpa, mesh, .stl),
            .obj => formats.encode(gpa, mesh, .obj),
            .three_mf => formats.encode(gpa, mesh, .three_mf),
            .step => formats.encode(gpa, mesh, .step),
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
    if (args.len == 1 or (args.len == 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "help")))) {
        return std.Io.File.stdout().writeStreamingAll(init.io, usage);
    }
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V"))
        return std.Io.File.stdout().writeStreamingAll(init.io, "forma-zig 0.1.0\n");
    if (std.mem.eql(u8, cmd, "spec")) return showSpec(init.io, args[2..]);
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(init.gpa);
    run(init, loader, opts, &diag) catch |err| {
        const message = if (diag.message.len > 0) diag.message else @errorName(err);
        if (opts.json) {
            var buf: [4096]u8 = undefined;
            var out = std.Io.File.stdout().writerStreaming(init.io, &buf);
            try std.json.Stringify.value(.{ .ok = false, .@"error" = message }, .{}, &out.interface);
            try out.interface.writeByte('\n');
            try out.interface.flush();
        } else std.debug.print("Forma: {s}\n", .{message});
        std.process.exit(1);
    };
}

fn showSpec(io: std.Io, args: []const [:0]const u8) !void {
    var dialect: lang.Dialect = .pipe;
    var topic: ?[]const u8 = null;
    var gbnf = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const key = args[i];
        if (std.mem.eql(u8, key, "--gbnf")) {
            gbnf = true;
            continue;
        }
        if (topic == null and !std.mem.startsWith(u8, key, "-")) {
            topic = key;
            continue;
        }
        i += 1;
        if (i == args.len) return error.MissingOptionValue;
        if (std.mem.eql(u8, key, "--dialect") or std.mem.eql(u8, key, "-d")) {
            dialect = lang.Dialect.parse(args[i]) orelse return error.InvalidDialect;
        } else if (std.mem.eql(u8, key, "--topic") or std.mem.eql(u8, key, "-t")) {
            topic = args[i];
        } else return error.UnknownOption;
    }
    const text = lang.spec(dialect, topic, gbnf) orelse return error.UnsupportedSpec;
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, text);
    if (text.len == 0 or text[text.len - 1] != '\n') try stdout.writeStreamingAll(io, "\n");
}

fn run(init: std.process.Init, loader: lang.Loader, opts: Options, diag: *scene_mod.Diagnostic) !void {
    const cwd = std.Io.Dir.cwd();
    const gpa = init.gpa;
    const io = init.io;
    const output: ?Output = if (opts.out) |path| .{ .path = path, .kind = try Kind.fromPath(path) } else null;
    const preview: ?Output = if (opts.preview) |path| try previewOutput(path, .png) else null;
    const drawing: ?Output = if (opts.drawing) |path| try previewOutput(path, .svg) else null;
    const outputs = [_]?Output{ output, preview, drawing };

    var input_buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &input_buffer);
    const source = opts.source orelse "-";
    const code = if (std.mem.eql(u8, source, "-")) try input.interface.allocRemaining(gpa, .limited(4 << 20)) else try cwd.readFileAlloc(io, source, gpa, .limited(4 << 20));
    defer gpa.free(code);
    var scene: scene_mod.Scene = .{ .strict_manifold = opts.strict };
    defer scene.deinit(gpa);
    var observation = try lang.evalDialect(gpa, &scene, code, diag, opts.dialect, loader);
    defer observation.deinit(gpa);

    // Stage bytes in temporary files before installing any output. Each install is atomic.
    var staged: [outputs.len]?std.Io.File.Atomic = @splat(null);
    defer for (&staged) |*slot| {
        if (slot.*) |*file| file.deinit(io);
    };
    for (outputs, &staged, 0..) |maybe_output, *slot, index| {
        const item = maybe_output orelse continue;
        const whole_scene = index == 0 and opts.scene;
        slot.* = stageOutput(init, item, &scene, opts.part, opts.size orelse 512, whole_scene, null) catch |err| {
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
    if (opts.json) {
        try @import("observation_json.zig").write(gpa, &scene, &observation, &stdout.interface);
    } else try observation.writeText(&stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

fn exportPart(init: std.process.Init, scene: *const scene_mod.Scene, path: []const u8, name: ?[]const u8, size: usize, whole_scene: bool, diag: *scene_mod.Diagnostic, reply: *std.Io.Writer) !void {
    const gpa = init.gpa;
    const io = init.io;
    const kind = try Kind.fromPath(path);
    if (whole_scene and (kind != .glb or name != null)) return error.SceneRequiresGlb;
    var file = stageOutput(init, .{ .path = path, .kind = kind }, scene, name, size, whole_scene, reply) catch |err| {
        if (err == error.UnknownPart) try diag.set(gpa, "unknown part '{s}'", .{name orelse ""});
        return err;
    };
    defer file.deinit(io);
    try file.link(io);
}

fn stageOutput(
    init: std.process.Init,
    output: Output,
    scene: *const scene_mod.Scene,
    name: ?[]const u8,
    size: usize,
    whole_scene: bool,
    reply: ?*std.Io.Writer,
) !std.Io.File.Atomic {
    const gpa = init.gpa;
    const io = init.io;
    var merged: Mesh = .empty;
    defer merged.deinit(gpa);
    const bytes = if (!whole_scene) part: {
        const mesh = try scene.exportMesh(gpa, name, &merged);
        const title = name orelse if (scene.latest) |p| p.name else "FORMA PART";
        const encoded = try output.encode(gpa, mesh, size, title);
        errdefer gpa.free(encoded);
        if (reply) |out| {
            if (output.kind == .png) {
                try out.print("OK rendered {d}x{d} quad preview '{s}'", .{ size, size, output.path });
            } else {
                var inv = try geometry.Invariants.compute(gpa, mesh);
                defer inv.deinit(gpa);
                try out.print("OK exported '{s}' V={d} F={d} WT={s} NM={d} vol={f}", .{
                    output.path, inv.verts, inv.faces, if (inv.watertight) "ok" else "fail", inv.non_manifold_edges, geometry.decimal.fixed(inv.volume, 3),
                });
            }
        }
        break :part encoded;
    } else blk: {
        const parts = scene.partList();
        const entries = try gpa.alloc(formats.GlbPart, parts.len);
        defer gpa.free(entries);
        for (entries, parts) |*entry, p| entry.* = .{ .mesh = &p.mesh, .name = p.name };
        const encoded = try formats.encodeGlbParts(gpa, entries);
        errdefer gpa.free(encoded);
        if (reply) |out| try out.print("OK exported multi-node scene '{s}' ({d} bytes, parts={d})", .{ output.path, encoded.len, parts.len });
        break :blk encoded;
    };
    defer gpa.free(bytes);
    if (output.kind == .blend) return blender.stage(io, gpa, output.path, bytes, init.environ_map);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, output.path, .{});
    errdefer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    return file;
}

fn loadMesh(context: *anyopaque, gpa: Allocator, path: []const u8, yup: ?bool, op_id: u32) !@FieldType(scene_mod.Part, "mesh") {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const format = try formats.fromPath(path);
    const io: *const std.Io = @ptrCast(@alignCast(context));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io.*, path, gpa, .limited(64 << 20));
    defer gpa.free(bytes);
    return formats.decode(gpa, bytes, format, .{ .yup = yup }, op_id);
}

fn previewOutput(path: []const u8, kind: Kind) !Output {
    if (try Kind.fromPath(path) != kind) return error.WrongPreviewExtension;
    return .{ .path = path, .kind = kind };
}
