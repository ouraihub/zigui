//! User terminal preferences from an Autocode JSONC settings layer.
const std = @import("std");
const json = @import("../config/json.zig");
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
    if (json.field(terminal, "font_features")) |value|
        out.font_features = if (value == .null) Terminal.default_font_features else try fontFeatures(arena, value);
    if (json.field(terminal, "line_height")) |value| out.line_height = try lineHeight(value);
    if (json.field(terminal, "detect_venv")) |value| out.detect_venv = try venv(arena, value);
    const fields = @typeInfo(Terminal.Change).@"union";
    inline for (fields.field_names, fields.field_types) |key, T| {
        const tag = @field(std.meta.Tag(Terminal.Change), key);
        switch (tag) {
            .shell, .working_directory, .font_size, .font_family => {},
            else => {
                const value = switch (tag) {
                    .breadcrumbs => try nested(terminal, "toolbar", key),
                    .scrollbar => try nested(terminal, key, "show"),
                    else => json.field(terminal, key),
                };
                if (value) |v| @field(out, key) = try settingValue(T, tag, v);
            },
        }
    }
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
    if (value == .null) return null;
    return try number(value, Terminal.min_font_size, Terminal.max_font_size);
}

fn nested(terminal: Value, parent: []const u8, key: []const u8) Error!?Value {
    const obj = json.field(terminal, parent) orelse return null;
    if (obj != .object) return error.InvalidSettings;
    return json.field(obj, key);
}

fn settingValue(comptime T: type, comptime tag: std.meta.Tag(Terminal.Change), value: Value) Error!T {
    if (value == .null) return @field(@as(Terminal, .{}), @tagName(tag));
    return switch (T) {
        bool => if (value == .bool) value.bool else error.InvalidSettings,
        u16 => if (value == .integer and value.integer >= 100 and value.integer <= 900) @intCast(value.integer) else error.InvalidSettings,
        u32 => if (value == .integer and value.integer >= 0) @intCast(@min(value.integer, Terminal.max_history)) else error.InvalidSettings,
        f32 => switch (tag) {
            .minimum_contrast => number(value, 0, 106),
            .scroll_multiplier => number(value, 0.1, Terminal.max_scroll_multiplier),
            else => number(value, 1, Terminal.max_dock_extent),
        },
        else => std.meta.stringToEnum(T, try text(value, false)) orelse error.InvalidSettings,
    };
}

fn number(value: Value, min: f64, max: f64) Error!f32 {
    const n: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.InvalidSettings,
    };
    if (!(n >= min and n <= max)) return error.InvalidSettings;
    return @floatCast(n);
}

fn lineHeight(value: Value) Error!f32 {
    if (value == .null) return 1.3;
    if (value == .object) return number(json.field(value, "custom") orelse return error.InvalidSettings, 1, 4);
    const name = try text(value, false);
    if (std.mem.eql(u8, name, "standard")) return 1.3;
    if (std.mem.eql(u8, name, "comfortable")) return 1.618;
    return error.InvalidSettings;
}

fn venv(arena: Allocator, value: Value) Error!?[]const []const u8 {
    if (value == .string and std.mem.eql(u8, value.string, "off")) return null;
    const on = json.field(value, "on") orelse return error.InvalidSettings;
    if (on != .object) return error.InvalidSettings;
    return (try fontFallbacks(arena, json.field(on, "directories") orelse .null)) orelse Terminal.venv_directories;
}

const Feature = @import("zigui_ui").text_system.Feature;

pub fn fontFeatures(arena: Allocator, value: Value) Error![]const Feature {
    if (value == .null) return &.{};
    if (value != .object or value.object.count() > 128) return error.InvalidSettings;
    const result = try arena.alloc(Feature, value.object.count());
    var it = value.object.iterator();
    for (result) |*feature| {
        const item = it.next().?;
        const tag = item.key_ptr.*;
        if (tag.len != 4) return error.InvalidSettings;
        for (tag) |ch| if (ch < 0x20 or ch > 0x7e) return error.InvalidSettings;
        const amount: u32 = switch (item.value_ptr.*) {
            .bool => |enabled| @intFromBool(enabled),
            .integer => |n| std.math.cast(u32, n) orelse return error.InvalidSettings,
            else => return error.InvalidSettings,
        };
        feature.* = .{ .tag = tag[0..4].*, .value = amount };
    }
    return result;
}
