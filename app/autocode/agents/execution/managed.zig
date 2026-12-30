//! Project composed metadata into the engine's native launch configuration. Only the
//! child environment carries the decrypted key; generated configuration is not a vault.
const std = @import("std");
const provider = @import("zigui_model_provider");
const Backend = @import("autocode_agent_events").Backend;
const Protocol = @import("autocode_model_services_contract").Protocol;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const env_key = "AUTOCODE_MANAGED_API_KEY";

pub const Selection = struct {
    dir: Io.Dir,
    id: u32,
    name: []const u8,
    url: []const u8,
    model: []const u8,
    key: []const u8,
    protocol: Protocol = .openai_chat,
    reasoning: bool = false,
    efforts: u8 = 0,
    tools: bool = false,
    private_files: []const []const u8 = &.{},

    /// All copied data belongs to the turn arena.
    pub fn clone(self: Selection, a: Allocator) Allocator.Error!Selection {
        var copy = self;
        copy.name = try a.dupe(u8, self.name);
        copy.url = try a.dupe(u8, self.url);
        copy.model = try a.dupe(u8, self.model);
        copy.key = try a.dupe(u8, self.key);
        const files = try a.alloc([]const u8, self.private_files.len);
        for (self.private_files, files) |path, *dest| dest.* = try a.dupe(u8, path);
        copy.private_files = files;
        return copy;
    }
};

pub const Launch = struct {
    dir: Io.Dir,
    filename: []const u8,
    env: Map,
    args: []const []const u8,

    pub fn init(a: Allocator, io: Io, parent: *const Map, backend: Backend, source: Selection) !Launch {
        const suffix: []const u8 = switch (backend) {
            .pi => ".mjs",
            .omp => ".ts",
            .dsh => ".yml",
            .embedded => return error.UnsupportedBackend,
        };
        var resolved = source;
        resolved.url = try provider.launchBaseUrl(a, source.url);
        if (source.protocol == .anthropic_messages) {
            // The engine's Anthropic SDK appends /v1/messages itself.
            const base = std.mem.trimEnd(u8, resolved.url, "/");
            resolved.url = std.mem.cutSuffix(u8, base, "/v1") orelse base;
        }
        const secret = try provider.unseal(a, source.key);
        defer {
            provider.zero(secret);
            a.free(secret);
        }
        var env = Map.init(a);
        errdefer wipeMap(&env);
        // The managed route does not forward unrelated API keys to the engine.
        for ([_][]const u8{ "PATH", "SystemRoot", "WINDIR", "TEMP", "TMP", "USERPROFILE", "HOME", "LOCALAPPDATA", "APPDATA", "COMSPEC", "PATHEXT", "DSH_HOME" }) |key| {
            if (parent.get(key)) |value| try env.put(key, value);
        }
        try env.put(env_key, secret);
        const route = try std.fmt.allocPrint(a, "autocode-{d}", .{source.id});
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const filename = try std.fmt.allocPrint(a, "agent-launch-{s}{s}", .{ &std.fmt.bytesToHex(nonce, .lower), suffix });
        const file = try source.dir.createFile(io, filename, .{ .exclusive = true });
        errdefer source.dir.deleteFile(io, filename) catch {};
        defer file.close(io);
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = path_buf[0..try source.dir.realPath(io, &path_buf)];
        const path = try Io.Dir.path.join(a, &.{ root, filename });
        var buf: [4096]u8 = undefined;
        var writer = file.writerStreaming(io, &buf);
        try encode(a, &writer.interface, backend, resolved, route);
        try writer.interface.flush();
        const args = switch (backend) {
            .pi, .omp => blk: {
                const model_id = try std.fmt.allocPrint(a, "{s}/{s}", .{ route, source.model });
                break :blk try a.dupe([]const u8, &.{ if (backend == .pi) "--extension" else "-e", path, "--model", model_id });
            },
            .dsh => try a.dupe([]const u8, &.{ "--patch", path }),
            .embedded => unreachable,
        };
        return .{ .dir = source.dir, .filename = filename, .env = env, .args = args };
    }

    pub fn deinit(self: *Launch, io: Io) void {
        wipeMap(&self.env);
        self.dir.deleteFile(io, self.filename) catch {};
    }
};

fn wipeMap(env: *Map) void {
    if (env.get(env_key)) |value| provider.zero(@constCast(value));
    env.deinit();
}

fn encode(a: Allocator, out: *Io.Writer, backend: Backend, source: Selection, route: []const u8) !void {
    var effort_names: [7][]const u8 = undefined;
    var effort_count: usize = 0;
    for ([_][]const u8{ "minimal", "low", "medium", "high", "xhigh", "max" }, 1..) |name, bit| {
        if (source.efforts & (@as(u8, 1) << @as(u3, @intCast(bit))) != 0) {
            effort_names[effort_count] = name;
            effort_count += 1;
        }
    }
    const model = .{ .id = source.model, .name = source.model, .input = [_][]const u8{"text"}, .contextWindow = 128_000, .maxTokens = 8192, .reasoning = source.reasoning, .thinking = if (source.reasoning and effort_count != 0) .{ .mode = "effort", .efforts = effort_names[0..effort_count] } else null };
    const api = switch (source.protocol) {
        .openai_chat => "openai-completions",
        .openai_responses => "openai-responses",
        .anthropic_messages => "anthropic-messages",
    };
    if (backend == .dsh) {
        var providers: std.json.ObjectMap = .empty;
        const bytes = try std.json.Stringify.valueAlloc(a, .{
            .displayName = source.name,
            .api = api,
            .baseURL = source.url,
            .apiKeyEnv = env_key,
            .models = .{model},
        }, .{});
        defer a.free(bytes);
        const definition = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer definition.deinit();
        defer providers.deinit(a);
        try providers.put(a, route, definition.value);
        try std.json.Stringify.value(.{
            .{ .id = "llm-pi-ai", .config = .{ .providers = std.json.Value{ .object = providers } } },
            .{ .id = "acp", .config = .{ .provider = route, .model = source.model } },
        }, .{}, out);
        return;
    }
    try out.writeAll("export default function (pi) { pi.registerProvider(");
    try std.json.Stringify.value(route, .{}, out);
    try out.writeAll(", ");
    const item = .{ .id = model.id, .name = model.name, .input = model.input, .contextWindow = model.contextWindow, .maxTokens = model.maxTokens, .reasoning = model.reasoning, .thinking = model.thinking, .cost = .{ .input = 0, .output = 0, .cacheRead = 0, .cacheWrite = 0 } };
    if (backend == .pi) {
        try std.json.Stringify.value(.{ .name = source.name, .baseUrl = source.url, .api = api, .apiKey = "$" ++ env_key, .models = .{item} }, .{}, out);
    } else {
        try std.json.Stringify.value(.{ .name = source.name, .baseUrl = source.url, .api = api, .apiKey = env_key, .auth = "apiKey", .authHeader = source.protocol != .anthropic_messages, .models = .{item} }, .{}, out);
    }
    try out.writeAll("); }\n");
}

test "turn selection owns the private file list and paths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var path = "private.txt".*;
    var files = [_][]const u8{ &path, "second.txt" };
    const source: Selection = .{ .dir = .cwd(), .id = 7, .name = "test", .url = "", .model = "fixture", .key = "", .private_files = &files };
    const copy = try source.clone(arena.allocator());
    path[0] = 'X';
    files[1] = "other.txt";
    try t.expectEqualStrings("private.txt", copy.private_files[0]);
    try t.expectEqualStrings("second.txt", copy.private_files[1]);
}
