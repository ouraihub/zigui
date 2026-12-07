//! Headless Forma HTTP service; evaluated scripts can only see uploaded assets.
const std = @import("std");
const lang = @import("zigui_forma_lang");
const scene_mod = @import("zigui_forma_scene");
const geo = @import("zigui_forma_mesh");
const modeling = @import("zigui_forma_modeling");
const formats = @import("zigui_forma_formats");
const render = @import("zigui_forma_render");
const observation_json = @import("observation_json.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const Value = std.json.Value;
const StreamQueue = Io.Queue(net.Stream);
const version = "0.4.2";
const max_body = 16 << 20;
const max_workers = 64;
const json_type = "application/json; charset=utf-8";
const text_type = "text/plain; charset=utf-8";
const usage =
    \\forma-server 0.4.2 — headless Forma HTTP service
    \\Usage: forma-server [--bind 127.0.0.1:8080] [--workers 4]
    \\  -b, --bind ADDRESS     Override FORMA_BIND (default 127.0.0.1:8080)
    \\  -w, --workers N       Override FORMA_WORKERS
    \\  -h, --help            Show this help
    \\Endpoints:
    \\  GET  /health
    \\  GET  /spec[?gbnf=1|dialect=compact]
    \\  POST /v1/eval
    \\  POST /v1/process
    \\
;

const Config = struct {
    bind: []const u8,
    workers: usize,

    fn parse(args: []const [:0]const u8, env: *const std.process.Environ.Map) ?Config {
        const default = std.math.clamp(std.Thread.getCpuCount() catch 4, 1, 8);
        var cfg: Config = .{
            .bind = env.get("FORMA_BIND") orelse "127.0.0.1:8080",
            .workers = parseWorkers(env.get("FORMA_WORKERS") orelse "", default),
        };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (eq(args[i], "--help") or eq(args[i], "-h")) return null;
            if (i + 1 == args.len) continue;
            if (eq(args[i], "--bind") or eq(args[i], "-b")) {
                i += 1;
                cfg.bind = args[i];
            } else if (eq(args[i], "--workers") or eq(args[i], "-w")) {
                i += 1;
                cfg.workers = parseWorkers(args[i], default);
            }
        }
        return cfg;
    }

    fn parseWorkers(s: []const u8, default: usize) usize {
        return std.math.clamp(std.fmt.parseInt(usize, s, 10) catch default, 1, max_workers);
    }
};

fn listen(io: Io, address: []const u8) !net.Server {
    const options: net.IpAddress.ListenOptions = .{ .reuse_address = @import("builtin").os.tag != .windows };
    const sep = std.mem.lastIndexOfScalar(u8, address, ':') orelse return error.MissingPort;
    if (net.IpAddress.parseLiteral(address)) |ip| return ip.listen(io, options) else |_| {}
    const port = try std.fmt.parseInt(u16, address[sep + 1 ..], 10);
    const host = address[0..sep];
    if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') {
        const ip = try net.IpAddress.resolve(io, host[1 .. host.len - 1], port);
        return ip.listen(io, options);
    }
    const name = try net.HostName.init(host);
    var results: [16]net.HostName.LookupResult = undefined;
    var resolved: Io.Queue(net.HostName.LookupResult) = .init(&results);
    try name.lookup(io, &resolved, .{ .port = port });
    var last_err: net.IpAddress.ListenError = error.AddressUnavailable;
    while (resolved.getOne(io)) |entry| {
        if (entry == .address) return entry.address.listen(io, options) catch |err| {
            last_err = err;
            continue;
        };
    } else |err| switch (err) {
        error.Closed => return last_err,
        error.Canceled => return err,
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cfg = Config.parse(args[1..], init.environ_map) orelse
        return Io.File.stdout().writeStreamingAll(io, usage);
    var server = listen(io, cfg.bind) catch |err| {
        std.debug.print("ERR: failed to bind {s}: {s}\n", .{ cfg.bind, @errorName(err) });
        return err;
    };
    defer server.deinit(io);

    var slots: [max_workers * 8]net.Stream = undefined;
    var queue: StreamQueue = .init(slots[0 .. cfg.workers * 8]);
    var pool: Io.Group = .init;
    defer {
        queue.close(io);
        pool.cancel(io);
        var pending: [1]net.Stream = undefined;
        while ((queue.getUncancelable(io, &pending, 0) catch 0) == 1) pending[0].close(io);
    }
    for (0..cfg.workers) |_| try pool.concurrent(io, worker, .{ io, init.gpa, &queue, cfg.workers });
    std.debug.print("forma-server {s} listening on http://{f} (workers={d})\n", .{ version, server.socket.address, cfg.workers });
    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.BlockedByFirewall => continue,
            else => return err,
        };
        const n = queue.put(io, &.{stream}, 0) catch |err| {
            stream.close(io);
            return err;
        };
        if (n == 0) {
            defer stream.close(io);
            // Do not let a rejected connection delay the accept loop indefinitely.
            var buf: [512]u8 = undefined;
            var output = stream.writer(io, &buf);
            var timeout = Io.concurrent(io, expire, .{ io, stream }) catch continue;
            defer timeout.cancel(io);
            (Response{ .status = .service_unavailable, .body = "{\"error\":\"worker queue saturated\"}" }).send(&output.interface) catch {};
        }
    }
}

fn worker(io: Io, allocator: Allocator, queue: *StreamQueue, workers: usize) Io.Cancelable!void {
    while (true) {
        const stream = queue.getOne(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        defer stream.close(io);
        var timeout = Io.concurrent(io, expire, .{ io, stream }) catch continue;
        defer timeout.cancel(io);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var read_buf: [16 << 10]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var input = stream.reader(io, &read_buf);
        var output = stream.writer(io, &write_buf);
        const response = handleConnection(arena.allocator(), allocator, io, workers, &input.interface, &output.interface, &timeout) catch internal_error;
        timeout.cancel(io);
        if ((input.err orelse error.Unexpected) == error.Canceled or (output.err orelse error.Unexpected) == error.Canceled) return error.Canceled;
        if (response) |resp| {
            defer resp.deinit();
            var write_timeout = Io.concurrent(io, expire, .{ io, stream }) catch continue;
            defer write_timeout.cancel(io);
            resp.send(&output.interface) catch {};
            if ((output.err orelse error.Unexpected) == error.Canceled) return error.Canceled;
        }
        try io.checkCancel();
    }
}

fn expire(io: Io, stream: net.Stream) void {
    io.sleep(.fromSeconds(15), .awake) catch return;
    stream.shutdown(io, .both) catch {};
}

const internal_error: Response = .{ .status = .internal_server_error, .body = "{\"ok\":false,\"error\":\"internal server error\"}" };

const Response = struct {
    status: std.http.Status = .ok,
    mime: []const u8 = json_type,
    body: []const u8,
    elapsed_ms: ?f64 = null,
    mesh: ?MeshHeaders = null,
    body_allocator: ?Allocator = null,

    const MeshHeaders = struct {
        watertight: bool,
        non_manifold_edges: usize,
        verts: usize,
        faces: usize,
    };

    fn deinit(self: Response) void {
        if (self.body_allocator) |gpa| gpa.free(self.body);
    }

    fn send(self: Response, out: *Io.Writer) Io.Writer.Error!void {
        try out.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{
            @backingInt(self.status), self.status.phrase().?, self.mime, self.body.len,
        });
        if (self.elapsed_ms) |ms| try out.print("X-Forma-Exec-Ms: {f}\r\n", .{geo.decimal.fixed(ms, 2)});
        if (self.mesh) |inv| try out.print(
            "X-Forma-Watertight: {}\r\nX-Forma-NonManifold: {d}\r\nX-Forma-Verts: {d}\r\nX-Forma-Faces: {d}\r\n",
            .{ inv.watertight, inv.non_manifold_edges, inv.verts, inv.faces },
        );
        try out.writeAll("\r\n");
        try out.writeAll(self.body);
        try out.flush();
    }
};

fn jsonResponse(gpa: Allocator, status: std.http.Status, data: anytype) Allocator.Error!Response {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(gpa, data, .{}) };
}

fn failure(gpa: Allocator, status: std.http.Status, message: []const u8) Allocator.Error!Response {
    return jsonResponse(gpa, status, .{ .ok = false, .@"error" = message });
}

fn handleConnection(scratch: Allocator, gpa: Allocator, io: Io, workers: usize, in: *Io.Reader, out: *Io.Writer, timeout: ?*Io.Future(void)) !?Response {
    var server: std.http.Server = .init(in, out);
    var req = server.receiveHead() catch |err| return switch (err) {
        error.HttpConnectionClosing, error.ReadFailed => null,
        error.HttpHeadersOversize => .{ .status = .request_header_fields_too_large, .body = "{\"error\":\"HTTP headers too large\"}" },
        else => .{ .status = .bad_request, .body = "{\"error\":\"malformed HTTP request\"}" },
    };
    var lines = std.mem.splitSequence(u8, req.head_buffer, "\r\n");
    _ = lines.first();
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        if (std.mem.indexOfScalar(u8, line, ':') == null) return .{ .status = .bad_request, .body = "{\"error\":\"malformed HTTP request\"}" };
        count += 1;
        if (count > 64) return .{ .status = .request_header_fields_too_large, .body = "{\"error\":\"too many headers\"}" };
    }
    const len = req.head.content_length orelse 0;
    if (len > max_body) return .{ .status = .payload_too_large, .body = "{\"error\":\"payload exceeds 16777216 bytes\"}" };
    if (req.head.transfer_encoding != .none or req.head.transfer_compression != .identity)
        return .{ .status = .bad_request, .body = "{\"error\":\"unsupported request encoding\"}" };
    const target = req.head.target;
    if (!std.unicode.utf8ValidateSlice(target)) return .{ .status = .bad_request, .body = "{\"error\":\"malformed HTTP request\"}" };
    const method = req.head.method;
    if (method == .GET) {
        if (eq(target, "/health")) return try jsonResponse(scratch, .ok, .{ .status = "ok", .version = version, .workers = workers });
        var query = std.mem.splitScalar(u8, target, '?');
        if (eq(query.first(), "/spec")) {
            var dialect: lang.Dialect = .pipe;
            var gbnf = false;
            var params = std.mem.splitScalar(u8, query.rest(), '&');
            while (params.next()) |param| {
                if (eq(param, "dialect=compact")) dialect = .compact;
                if (eq(param, "gbnf=1")) gbnf = true;
            }
            const spec = lang.spec(if (gbnf) .pipe else dialect, null, gbnf) orelse return error.MissingSpec;
            return .{ .mime = text_type, .body = spec };
        }
    }
    const is_eval = method == .POST and eq(target, "/v1/eval");
    if (!is_eval and !(method == .POST and eq(target, "/v1/process"))) {
        return try jsonResponse(scratch, .not_found, .{ .@"error" = try std.fmt.allocPrint(scratch, "unknown route {s} {s}", .{ @tagName(method), target }) });
    }
    const body = try scratch.alloc(u8, @intCast(len));
    if (body.len != 0) {
        const reader = req.readerExpectContinue(&.{}) catch |err| switch (err) {
            error.HttpExpectationFailed => return .{ .status = .expectation_failed, .body = "{\"error\":\"unsupported expectation\"}" },
            error.WriteFailed => return null,
        };
        reader.readSliceAll(body) catch return .{ .status = .bad_request, .body = "{\"error\":\"incomplete request body\"}" };
    }
    if (timeout) |timer| timer.cancel(io);
    const start = Io.Clock.awake.now(io);
    const data = std.json.parseFromSliceLeaky(Value, scratch, body, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return try failure(scratch, .bad_request, try std.fmt.allocPrint(scratch, "invalid JSON: {s}", .{@errorName(err)})),
    };
    return if (is_eval) try eval(scratch, gpa, io, start, data) else try process(scratch, gpa, io, start, data);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn string(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn boolean(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}

fn uint(value: Value) ?usize {
    return switch (value) {
        .integer => std.math.cast(usize, value.integer),
        .number_string => std.fmt.parseInt(usize, value.number_string, 10) catch null,
        else => null,
    };
}

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        .number_string => blk: {
            const val = std.fmt.parseFloat(f64, value.number_string) catch break :blk null;
            break :blk if (std.math.isFinite(val)) val else null;
        },
        else => null,
    };
}

fn elapsed(io: Io, start: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(start.durationTo(Io.Clock.awake.now(io)).nanoseconds)) / std.time.ns_per_ms;
}

fn base64(gpa: Allocator, text: []const u8) ![]u8 {
    // Only copy when converting URL-safe or wrapped input to the standard alphabet.
    const normalized: ?[]u8 = for (text) |c| {
        if (std.ascii.isWhitespace(c) or c == '-' or c == '_') break try gpa.alloc(u8, text.len);
    } else null;
    defer if (normalized) |buf| gpa.free(buf);
    const src = if (normalized) |buf| blk: {
        var n: usize = 0;
        for (text) |c| {
            if (std.ascii.isWhitespace(c)) continue;
            buf[n] = switch (c) {
                '-' => '+',
                '_' => '/',
                else => c,
            };
            n += 1;
        }
        break :blk buf[0..n];
    } else text;
    const decoder = if (std.mem.endsWith(u8, src, "=")) std.base64.standard.Decoder else std.base64.standard_no_pad.Decoder;
    const bytes = try gpa.alloc(u8, try decoder.calcSizeForSlice(src));
    errdefer gpa.free(bytes);
    try decoder.decode(bytes, src);
    return bytes;
}

const Assets = std.StringHashMapUnmanaged([]const u8);

fn loadAsset(context: *anyopaque, gpa: Allocator, path: []const u8, yup: ?bool, op_id: u32) !geo.Mesh {
    const assets: *const Assets = @ptrCast(@alignCast(context));
    const data = assets.get(path) orelse return error.FilesystemImportDisabled;
    const ext = std.fs.path.extension(path);
    const fmt = if (ext.len == 0) .glb else try formats.fromPath(ext);
    return formats.decode(gpa, data, fmt, .{ .yup = if (fmt == .glb) yup else null }, op_id);
}

fn eval(scratch: Allocator, gpa: Allocator, io: Io, start: Io.Timestamp, data: Value) !Response {
    const code = string(field(data, "code")) orelse return failure(scratch, .bad_request, "missing 'code' string");
    const dialect_name = string(field(data, "dialect")) orelse "pipe";
    const dialect = lang.Dialect.parse(dialect_name) orelse return failure(scratch, .bad_request, try std.fmt.allocPrint(scratch, "unknown dialect '{s}' (use 'pipe' or 'compact')", .{dialect_name}));
    const fmt = std.mem.trimStart(u8, string(field(data, "format")) orelse "json", ".");
    const part = string(field(data, "part"));
    var scene: scene_mod.Scene = .{ .strict_manifold = boolean(field(data, "strict")) orelse true, .max_statements = 1024 };
    defer scene.deinit(gpa);
    var diag: scene_mod.Diagnostic = .empty;
    defer diag.deinit(gpa);
    var assets: Assets = .empty;
    const uploads = field(data, "assets");
    if (uploads == .object) {
        var it = uploads.object.iterator();
        while (it.next()) |entry| {
            const encoded = string(entry.value_ptr.*) orelse continue;
            const decoded = base64(scratch, encoded) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return failure(scratch, .bad_request, try std.fmt.allocPrint(scratch, "asset '{s}' base64 decode: {s}", .{ entry.key_ptr.*, @errorName(err) })),
            };
            try assets.put(scratch, entry.key_ptr.*, decoded);
        }
    }
    const loader: lang.Loader = .{ .context = &assets, .load = loadAsset };
    var obs = lang.evalDialect(gpa, &scene, code, &diag, dialect, loader) catch |err| {
        if (err == error.OutOfMemory) return err;
        return failure(scratch, .unprocessable_entity, if (diag.message.len == 0) @errorName(err) else diag.message);
    };
    defer obs.deinit(gpa);
    if (std.ascii.eqlIgnoreCase(fmt, "json") or std.ascii.eqlIgnoreCase(fmt, "text")) {
        const ms = elapsed(io, start);
        obs.elapsed_ms = @round(ms * 100) / 100;
        var body: Io.Writer.Allocating = .init(scratch);
        errdefer body.deinit();
        try observation_json.write(gpa, &scene, &obs, &body.writer);
        return .{ .mime = json_type, .body = try body.toOwnedSlice(), .elapsed_ms = ms };
    }
    var merged: geo.Mesh = .empty;
    defer merged.deinit(gpa);
    const mesh = scene.exportMesh(gpa, part, &merged) catch |err| switch (err) {
        error.NoParts => return failure(scratch, .unprocessable_entity, "empty scene"),
        error.UnknownPart => return failure(scratch, .unprocessable_entity, try std.fmt.allocPrint(scratch, "unknown part '{s}'", .{part.?})),
        else => return err,
    };
    return exportMesh(scratch, gpa, io, start, mesh, fmt, size(data), part orelse "FORMA PART");
}


fn size(data: Value) usize {
    return std.math.clamp(uint(field(data, "size")) orelse 512, 128, 2048);
}

fn process(scratch: Allocator, gpa: Allocator, io: Io, start: Io.Timestamp, data: Value) !Response {
    const text = string(field(data, "asset_base64")) orelse return failure(scratch, .bad_request, "missing 'asset_base64'");
    const raw = base64(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return failure(scratch, .bad_request, @errorName(err)),
    };
    defer gpa.free(raw);
    const in_fmt = extensionEnum(formats.ImportFormat, std.mem.trimStart(u8, string(field(data, "input_format")) orelse "glb", ".")) orelse
        return failure(scratch, .unprocessable_entity, "unsupported input format (use glb, obj, or stl)");
    const out_fmt = std.mem.trimStart(u8, string(field(data, "output_format")) orelse "glb", ".");
    var mesh = formats.decode(gpa, raw, in_fmt, .{ .yup = if (in_fmt == .glb) boolean(field(data, "yup")) else null }, 0) catch |err| {
        if (err == error.OutOfMemory) return err;
        return failure(scratch, .unprocessable_entity, @errorName(err));
    };
    defer mesh.deinit(gpa);

    const scale = field(data, "scale");
    if (scale == .array and scale.array.items.len == 3) {
        const a = scale.array.items;
        const s = geo.Vec3.init(number(a[0]) orelse 1, number(a[1]) orelse 1, number(a[2]) orelse 1);
        if (@abs(s.x) > 1e-6 and @abs(s.y) > 1e-6 and @abs(s.z) > 1e-6) mesh.scaleBy(s);
    }
    if (boolean(field(data, "center_z0")) orelse false) {
        const bounds = mesh.aabb();
        const center = bounds.center();
        mesh.translate(.init(-center.x, -center.y, -bounds.min.z));
    }
    for (mesh.verts.items) |v| if (!v.isFinite()) return failure(scratch, .unprocessable_entity, "scale or centering produced non-finite geometry");
    if (number(field(data, "decimate"))) |ratio| {
        const target = uint(field(data, "target_faces"));
        const simplified = modeling.surface_features.decimate(gpa, &mesh, ratio, target, 1) catch |err| {
            if (err == error.OutOfMemory) return err;
            return failure(scratch, .unprocessable_entity, @errorName(err));
        };
        mesh.deinit(gpa);
        mesh = simplified;
    }
    return exportMesh(scratch, gpa, io, start, &mesh, out_fmt, size(data), "PROCESSED ITEM");
}

fn extensionEnum(comptime T: type, s: []const u8) ?T {
    inline for (@typeInfo(T).@"enum".field_names) |name| if (std.ascii.eqlIgnoreCase(s, name)) return @field(T, name);
    return null;
}

const Export = enum {
    glb,
    obj,
    stl,
    @"3mf",
    step,
    stp,
    png,
    svg,

    fn mime(self: Export) []const u8 {
        return switch (self) {
            .glb => "model/gltf-binary",
            .obj => text_type,
            .stl => "model/stl",
            .@"3mf" => "model/3mf",
            .step, .stp => "application/step",
            .png => "image/png",
            .svg => "image/svg+xml",
        };
    }

    fn encode(self: Export, gpa: Allocator, mesh: *const geo.Mesh, pixels: usize, title: []const u8) ![]u8 {
        return switch (self) {
            .glb => formats.encode(gpa, mesh, .glb),
            .obj => formats.encode(gpa, mesh, .obj),
            .stl => formats.encode(gpa, mesh, .stl),
            .@"3mf" => formats.encode(gpa, mesh, .three_mf),
            .step, .stp => formats.encode(gpa, mesh, .step),
            .png => render.png(gpa, mesh, pixels),
            .svg => render.svg(gpa, mesh, title),
        };
    }
};

fn exportMesh(scratch: Allocator, gpa: Allocator, io: Io, start: Io.Timestamp, mesh: *const geo.Mesh, fmt: []const u8, pixels: usize, title: []const u8) !Response {
    const kind = extensionEnum(Export, fmt) orelse return failure(scratch, .bad_request, try std.fmt.allocPrint(scratch, "unsupported output format '{s}'", .{fmt}));
    const bytes = kind.encode(gpa, mesh, pixels, title) catch |err| {
        if (err == error.OutOfMemory) return err;
        return failure(scratch, .bad_request, @errorName(err));
    };
    errdefer gpa.free(bytes);
    var inv = try geo.Invariants.compute(gpa, mesh);
    defer inv.deinit(gpa);
    return .{
        .mime = kind.mime(),
        .body = bytes,
        .body_allocator = gpa,
        .elapsed_ms = elapsed(io, start),
        .mesh = .{
            .watertight = inv.watertight,
            .non_manifold_edges = inv.non_manifold_edges,
            .verts = inv.verts,
            .faces = inv.faces,
        },
    };
}

fn testRequest(scratch: Allocator, method: []const u8, path: []const u8, payload: []const u8) !Response {
    const wire = try std.fmt.allocPrint(scratch, "{s} {s} HTTP/1.1\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, path, payload.len, payload });
    var in: Io.Reader = .fixed(wire);
    var out: Io.Writer.Discarding = .init(&.{});
    return (try handleConnection(scratch, std.testing.allocator, std.testing.io, 3, &in, &out.writer, null)) orelse error.NoResponse;
}

test "HTTP evaluates, isolates uploaded assets, and processes geometry" {
    const expect = std.testing.expect;
    const expectEqual = std.testing.expectEqual;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source = "v 1 2 3\nv 2 2 3\nv 1 4 3\nv 1 2 6\nf 1 3 2\nf 1 2 4\nf 1 4 3\nf 2 3 4\n";
    const encoder = std.base64.standard.Encoder;
    var b64: [encoder.calcSize(source.len)]u8 = undefined;
    const asset = encoder.encode(&b64, source);
    const payload = try std.json.Stringify.valueAlloc(a, .{
        .code = "piece=load(\"item.obj\")",
        .assets = .{ .@"item.obj" = asset },
    }, .{});
    const reply = try testRequest(a, "POST", "/v1/eval", payload);
    try expectEqual(.ok, reply.status);
    const body = try std.json.parseFromSliceLeaky(Value, a, reply.body, .{});
    try expectEqual(true, field(body, "ok").bool);
    const part = field(field(body, "parts"), "piece");
    try expectEqual(@as(i64, 4), field(part, "faces").integer);
    try expect(field(part, "tags") == .object);
    try expect(reply.elapsed_ms != null);

    const denied = try testRequest(a, "POST", "/v1/eval", "{\"code\":\"piece=load(\\\"item.obj\\\")\"}");
    try expectEqual(.unprocessable_entity, denied.status);
    try expect(std.mem.indexOf(u8, denied.body, "FilesystemImportDisabled") != null);
    const blend = try testRequest(a, "POST", "/v1/eval", "{\"code\":\"piece=box(1,1,1)\",\"format\":\".BLEND\"}");
    try expectEqual(.bad_request, blend.status);

    const request = try std.json.Stringify.valueAlloc(a, .{
        .asset_base64 = asset,
        .input_format = ".OBJ",
        .output_format = "obj",
        .scale = [3]f64{ 2, 3, 4 },
        .center_z0 = true,
    }, .{});
    const processed = try testRequest(a, "POST", "/v1/process", request);
    defer processed.deinit();
    try expectEqual(.ok, processed.status);
    var mesh = try formats.decode(std.testing.allocator, processed.body, .obj, .{}, 1);
    defer mesh.deinit(std.testing.allocator);
    try expectEqual([3]f64{ -1, -3, 0 }, mesh.aabb().min.toArray());
    try expectEqual([3]f64{ 1, 3, 12 }, mesh.aabb().max.toArray());
    var response_buf: Io.Writer.Allocating = .init(a);
    try processed.send(&response_buf.writer);
    try expect(std.mem.indexOf(u8, response_buf.written(), "X-Forma-Watertight: true\r\n") != null);
    try expect(std.mem.indexOf(u8, response_buf.written(), "X-Forma-Faces: 4\r\n") != null);

    const stl = try testRequest(a, "POST", "/v1/eval", "{\"code\":\"ball=sphere(1,segs=20)\",\"format\":\"stl\"}");
    defer stl.deinit();
    try expectEqual(.ok, stl.status);
    const unpadded = std.base64.url_safe_no_pad.Encoder;
    const stl_b64 = try a.alloc(u8, unpadded.calcSize(stl.body.len));
    const simplify = try std.json.Stringify.valueAlloc(a, .{
        .asset_base64 = unpadded.encode(stl_b64, stl.body),
        .input_format = "stl",
        .decimate = 1,
        .target_faces = 120,
    }, .{});
    const simplified = try testRequest(a, "POST", "/v1/process", simplify);
    defer simplified.deinit();
    try expectEqual(.ok, simplified.status);
    try expect(std.mem.startsWith(u8, simplified.body, "glTF"));
    try expect(simplified.mesh.?.watertight);
    try expect(stl.mesh.?.faces > simplified.mesh.?.faces);
    try expectEqual(@as(usize, 120), simplified.mesh.?.faces);
}

test "HTTP negotiates grammar and rejects oversized or malformed input" {
    const expectEqual = std.testing.expectEqual;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const health = try testRequest(a, "GET", "/health", "");
    try expectEqual(.ok, health.status);
    const state = try std.json.parseFromSliceLeaky(Value, a, health.body, .{});
    try expectEqual(@as(i64, 3), field(state, "workers").integer);
    const spec = try testRequest(a, "GET", "/spec?dialect=compact&gbnf=1", "");
    try expectEqual(.ok, spec.status);
    try std.testing.expectEqualStrings(text_type, spec.mime);
    try std.testing.expect(std.mem.startsWith(u8, spec.body, "root ::="));
    const compact = try testRequest(a, "POST", "/v1/eval", "{\"dialect\":\"FORMA-DSL\",\"code\":\"box piece 1 2 3\"}");
    try expectEqual(.ok, compact.status);
    const unknown = try testRequest(a, "GET", "/specification", "");
    try expectEqual(.not_found, unknown.status);
    const invalid = try testRequest(a, "POST", "/v1/process", "{\"asset_base64\":\"?\"}");
    try expectEqual(.bad_request, invalid.status);

    var in: Io.Reader = .fixed("POST /v1/eval HTTP/1.1\r\nContent-Length: 16777217\r\n\r\n");
    var out: Io.Writer.Discarding = .init(&.{});
    const oversized = (try handleConnection(a, std.testing.allocator, std.testing.io, 1, &in, &out.writer, null)).?;
    try expectEqual(.payload_too_large, oversized.status);
}
