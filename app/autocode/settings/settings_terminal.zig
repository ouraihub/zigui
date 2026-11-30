//! User terminal preferences from an Autocode JSONC settings layer.
const std = @import("std");
const json = @import("settings_json.zig");
const Terminal = @import("autocode_settings_contract").Terminal;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Error = Allocator.Error || error{InvalidSettings};

/// A present field replaces the previous layer's value; missing fields inherit.
pub fn apply(out: *Terminal, arena: Allocator, root: Value) Error!void {
    const terminal = json.field(root, "terminal") orelse return;
    if (terminal != .object) return error.InvalidSettings;
    if (json.field(terminal, "shell")) |value| out.shell = try shell(arena, value);
    if (json.field(terminal, "working_directory")) |value| out.working_directory = try directory(value);
    if (json.field(terminal, "env")) |value| out.env = try environment(arena, value);
    if (json.field(terminal, "font_size")) |value| out.font_size = try fontSize(value);
    if (json.field(terminal, "font_family")) |value| out.font_family = try fontFamily(value);
    if (json.field(terminal, "font_fallbacks")) |value| out.font_fallbacks = try fontFallbacks(arena, value);
}

fn shell(arena: Allocator, value: Value) Error!Terminal.Shell {
    if (value == .string and std.mem.eql(u8, value.string, "system")) return .system;
    if (value != .object or value.object.count() != 1) return error.InvalidSettings;
    if (json.field(value, "program")) |program| return .{ .program = .{ .program = try text(program, false) } };
    const options = json.field(value, "with_arguments") orelse return error.InvalidSettings;
    const program = try text(json.field(options, "program") orelse return error.InvalidSettings, false);
    const args = json.field(options, "args") orelse return error.InvalidSettings;
    if (args != .array) return error.InvalidSettings;
    const parsed = try arena.alloc([]const u8, args.array.items.len);
    for (parsed, args.array.items) |*arg, raw| arg.* = try text(raw, true);
    return .{ .program = .{ .program = program, .args = parsed } };
}

fn directory(value: Value) Error!Terminal.Directory {
    if (value == .string) {
        const Tag = std.meta.Tag(Terminal.Directory);
        return switch (std.meta.stringToEnum(Tag, value.string) orelse return error.InvalidSettings) {
            .always => error.InvalidSettings,
            inline else => |tag| @unionInit(Terminal.Directory, @tagName(tag), {}),
        };
    }
    if (value != .object or value.object.count() != 1) return error.InvalidSettings;
    const always = json.field(value, "always") orelse return error.InvalidSettings;
    return .{ .always = try text(json.field(always, "directory") orelse return error.InvalidSettings, false) };
}

fn text(value: Value, allow_empty: bool) Error![]const u8 {
    if (value != .string or (!allow_empty and value.string.len == 0) or
        std.mem.findScalar(u8, value.string, 0) != null or
        !std.unicode.utf8ValidateSlice(value.string)) return error.InvalidSettings;
    return value.string;
}

pub fn fontFamily(value: Value) Error!?[]const u8 {
    if (value == .null) return null;
    return try text(value, false);
}

pub fn fontFallbacks(arena: Allocator, value: Value) Error!?[]const []const u8 {
    if (value == .null) return null;
    if (value != .array) return error.InvalidSettings;
    const families = try arena.alloc([]const u8, value.array.items.len);
    for (families, value.array.items) |*family, name| family.* = try text(name, false);
    return families;
}

const EnvName = struct {
    // Match the Windows environment even when validating on another host.
    pub fn hash(_: EnvName, key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var it = std.unicode.Wtf8View.initUnchecked(key).iterator();
        while (it.nextCodepoint()) |cp| {
            const upper: u21 = if (std.math.cast(u16, cp)) |ch| std.os.windows.toUpperWtf16(ch) else cp;
            h.update(&.{ @truncate(upper), @truncate(upper >> 8), @truncate(upper >> 16) });
        }
        return h.final();
    }

    pub fn eql(_: EnvName, a: []const u8, b: []const u8) bool {
        return std.os.windows.eqlIgnoreCaseWtf8(a, b);
    }
};

fn environment(arena: Allocator, value: Value) Error![]const Terminal.Variable {
    if (value != .object) return error.InvalidSettings;
    var names: std.HashMapUnmanaged([]const u8, void, EnvName, 80) = .empty;
    defer names.deinit(arena);
    const out = try arena.alloc(Terminal.Variable, value.object.count());
    var it = value.object.iterator();
    for (out) |*var_entry| {
        const item = it.next().?;
        const name = try text(.{ .string = item.key_ptr.* }, false);
        if (std.mem.findScalar(u8, name, '=') != null or (try names.getOrPut(arena, name)).found_existing)
            return error.InvalidSettings;
        var_entry.* = .{ .name = name, .value = try text(item.value_ptr.*, true) };
    }
    return out;
}

fn fontSize(value: Value) Error!?f32 {
    const number: f64 = switch (value) {
        .null => return null,
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => return error.InvalidSettings,
    };
    if (!(number >= Terminal.min_font_size and number <= Terminal.max_font_size)) return error.InvalidSettings;
    return @floatCast(number);
}
