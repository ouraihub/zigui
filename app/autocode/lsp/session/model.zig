//! Owned launch and document snapshots, and results transferred to the workbench.
const file_uri = @import("../protocol/uri.zig");
const std = @import("std");
const protocol = @import("../protocol/protocol.zig");
const assistance = @import("../document/assistance.zig");
const State = @import("autocode_language_contract").State;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;

pub const Options = struct {
    argv: []const []const u8,
    executable_digest: ?@import("../server/launch.zig").Digest = null,
    env: ?*const std.process.Environ.Map = null,
    cwd: ?[]const u8 = null,
    cwd_inode: ?std.Io.File.INode = null,
    root_uri: []const u8,
    configuration: ?protocol.Value = null,
    initialization_options: ?protocol.Value = null,
    settings_key: ?[]const u8 = null,
};

pub const Launch = struct {
    const CloneError = Allocator.Error || error{ ConfigurationTooLarge, JsonTooDeep };

    arena: Arena,
    options: Options,

    pub fn init(gpa: Allocator, options: Options) !Launch {
        var arena = Arena.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const argv = try a.alloc([]const u8, options.argv.len);
        for (argv, options.argv) |*dst, src| dst.* = try a.dupe(u8, src);
        const env = if (options.env) |source| blk: {
            const map = try a.create(std.process.Environ.Map);
            map.* = try source.clone(a);
            break :blk map;
        } else null;
        if (options.root_uri.len > protocol.max_uri_bytes or !valid(options.root_uri)) return error.InvalidRootUri;
        const owned: Options = .{
            .argv = argv,
            .executable_digest = options.executable_digest,
            .env = env,
            .cwd = if (options.cwd) |cwd| try a.dupe(u8, cwd) else null,
            .cwd_inode = options.cwd_inode,
            .root_uri = try a.dupe(u8, options.root_uri),
            .settings_key = if (options.settings_key) |key| try a.dupe(u8, key) else null,
            .configuration = if (options.configuration) |config| try cloneValue(a, config) else null,
            .initialization_options = if (options.initialization_options) |init_options| try cloneValue(a, init_options) else null,
        };
        return .{ .arena = arena, .options = owned };
    }

    fn cloneValue(a: Allocator, value: protocol.Value) !protocol.Value {
        var remaining: usize = protocol.max_frame_bytes / 4;
        return copyValue(a, value, &remaining, 64);
    }

    fn copyValue(a: Allocator, value: protocol.Value, remaining: *usize, depth: usize) CloneError!protocol.Value {
        if (depth == 0) return error.JsonTooDeep;
        try charge(remaining, @sizeOf(protocol.Value));
        return switch (value) {
            .string => |text| .{ .string = try copyString(a, text, remaining) },
            .number_string => |text| .{ .number_string = try copyString(a, text, remaining) },
            .array => |array| blk: {
                if (array.items.len > remaining.* / @sizeOf(protocol.Value)) return error.ConfigurationTooLarge;
                var copy = try std.json.Array.initCapacity(a, array.items.len);
                for (array.items) |item| copy.appendAssumeCapacity(try copyValue(a, item, remaining, depth - 1));
                break :blk .{ .array = copy };
            },
            .object => |object| blk: {
                var copy: std.json.ObjectMap = .empty;
                var it = object.iterator();
                while (it.next()) |entry| {
                    const key = try copyString(a, entry.key_ptr.*, remaining);
                    try copy.put(a, key, try copyValue(a, entry.value_ptr.*, remaining, depth - 1));
                }
                break :blk .{ .object = copy };
            },
            else => value,
        };
    }

    fn copyString(a: Allocator, text: []const u8, remaining: *usize) ![]const u8 {
        try charge(remaining, text.len);
        return a.dupe(u8, text);
    }

    fn charge(remaining: *usize, amount: usize) !void {
        if (amount > remaining.*) return error.ConfigurationTooLarge;
        remaining.* -= amount;
    }
};

pub const Document = struct { generation: u64, uri: []const u8, language_id: []const u8, text: []const u8 };
pub const OwnedDocument = struct {
    arena: Arena,
    view: Document,

    pub fn init(gpa: Allocator, document: Document) !OwnedDocument {
        // The selected preview is at most 256 KiB; reserve room for escaping in the frame.
        if (document.text.len > 256 * 1024 or document.uri.len > protocol.max_uri_bytes or document.language_id.len > 256)
            return error.DocumentTooLarge;
        if (!valid(document.uri) or !valid(document.language_id) or !std.unicode.utf8ValidateSlice(document.text))
            return error.InvalidDocument;
        var arena = Arena.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const view: Document = .{
            .generation = document.generation,
            .uri = try a.dupe(u8, document.uri),
            .language_id = try a.dupe(u8, document.language_id),
            .text = try a.dupe(u8, document.text),
        };
        return .{ .arena = arena, .view = view };
    }
};

fn valid(text: []const u8) bool {
    return text.len != 0 and std.mem.findScalar(u8, text, 0) == null and std.unicode.utf8ValidateSlice(text);
}

pub const Status = enum { starting, ready, failed };
pub const Update = struct {
    status: Status = .starting,
    failure: ?anyerror = null,
    diagnostics: ?Diagnostics = null,
    diagnostic_refresh: bool = false,
    definition: ?Definition = null,
    assistance: ?Assistance = null,
    background: [State.background_count]?Assistance = @splat(null),

    pub const Diagnostics = struct {
        generation: u64,
        items: []const protocol.Diagnostic,
        arena: Arena,
    };
    pub const Definition = struct {
        generation: u64,
        locations: []const protocol.Location,
        point: protocol.Position,
        references: bool,
        empty: bool,
        arena: Arena,
    };
    pub const Assistance = struct {
        generation: u64,
        result: State.AssistResult,
        arena: Arena,
    };

    pub fn deinit(self: *Update) void {
        if (self.diagnostics) |*event| event.arena.deinit();
        if (self.definition) |*event| event.arena.deinit();
        if (self.assistance) |*event| event.arena.deinit();
        for (&self.background) |*event| if (event.*) |*value| value.arena.deinit();
        self.* = .{};
    }
};

pub const WireDocument = struct {
    generation: u64,
    uri: []const u8,
    version: i32,
    unversioned: bool,

    pub fn accepts(self: WireDocument, uri: []const u8, version: ?protocol.Value, generation: ?u64) bool {
        if (generation != self.generation or !sameDocumentUri(uri, self.uri)) return false;
        if (version) |v| if (v != .null) return protocol.integer(v) == self.version;
        return self.unversioned;
    }
};

pub fn sameDocumentUri(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    // ZLS lowercases the Windows drive letter when publishing diagnostics.
    // Keep the rest exact: Windows directories can be case-sensitive.
    const prefix = "file:///";
    if (!std.mem.startsWith(u8, a, prefix) or !std.mem.startsWith(u8, b, prefix)) return false;
    const left = a[prefix.len..];
    const right = b[prefix.len..];
    if (file_uri.localPath(left) == null or file_uri.localPath(right) == null)
        return false;
    return std.ascii.toLower(left[0]) == std.ascii.toLower(right[0]) and
        std.mem.eql(u8, left[1..], right[1..]);
}

test "stale document generations and versions cannot replace current diagnostics" {
    const t = std.testing;
    const wire: WireDocument = .{
        .generation = 30,
        .uri = "file:///C:/src/a.zig",
        .version = 9,
        .unversioned = false,
    };
    try t.expect(wire.accepts(wire.uri, .{ .integer = 9 }, 30));
    try t.expect(wire.accepts("file:///c:/src/a.zig", .{ .integer = 9 }, 30));
    try t.expect(!wire.accepts("file:///c:/src/A.zig", .{ .integer = 9 }, 30));
    try t.expect(!wire.accepts(wire.uri, .{ .integer = 8 }, 30));
    try t.expect(!wire.accepts(wire.uri, .{ .integer = 9 }, 31));
    try t.expect(!wire.accepts("file:///b.zig", .{ .integer = 9 }, 30));
    try t.expect(!wire.accepts(wire.uri, null, 30));
    try t.expect(!wire.accepts(wire.uri, .{ .string = "9" }, 30));
    const fresh: WireDocument = .{ .generation = 30, .uri = wire.uri, .version = 9, .unversioned = true };
    try t.expect(fresh.accepts(wire.uri, null, 30));
    try t.expect(fresh.accepts(wire.uri, .null, 30));
}

pub fn copyDiagnostics(gpa: Allocator, generation: u64, list: []const protocol.Value) !Update.Diagnostics {
    var arena = Arena.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const items = try a.alloc(protocol.Diagnostic, @min(list.len, protocol.max_diagnostics));
    var len: usize = 0;
    for (list[0..items.len]) |item| {
        var parsed = protocol.diagnostic(item) orelse continue;
        parsed.message = try a.dupe(u8, parsed.message);
        items[len] = parsed;
        len += 1;
    }
    return .{ .generation = generation, .items = items[0..len], .arena = arena };
}

pub fn copyDefinition(gpa: Allocator, generation: u64, point: protocol.Position, references: bool, success: bool, result: protocol.Value) !Update.Definition {
    var arena = Arena.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var tmp: [protocol.max_locations]protocol.Location = undefined;
    const locations = try a.dupe(protocol.Location, protocol.locations(result, &tmp));
    for (locations) |*loc| loc.uri = try a.dupe(u8, loc.uri);
    return .{ .generation = generation, .locations = locations, .point = point, .references = references, .empty = success and (result == .null or (result == .array and result.array.items.len == 0)), .arena = arena };
}

pub fn copyAssistance(
    gpa: Allocator,
    generation: u64,
    request: State.AssistRequest,
    result: protocol.Value,
    legend: *const @import("../document/features.zig").Legend,
) !Update.Assistance {
    var arena = Arena.init(gpa);
    errdefer arena.deinit();
    const parsed = try assistance.decode(arena.allocator(), request, result, legend);
    return .{ .generation = generation, .result = parsed, .arena = arena };
}
