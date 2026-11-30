//! JSONC projection for typography and editor appearance.
const std = @import("std");
const contract = @import("autocode_settings_contract");
const Settings = contract.AppearanceSettings;
const json = @import("settings_json.zig");
const fonts = @import("settings_terminal.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Error = fonts.Error;

pub fn apply(out: *Settings, arena: Allocator, root: Value) Error!void {
    if (json.field(root, "ui_language")) |v| out.language = if (v == .null or (v == .string and std.mem.eql(u8, v.string, "system"))) null else try language(v);
    try face(&out.buffer, arena, root, "buffer", 15);
    try face(&out.ui, arena, root, "ui", 16);
    if (json.field(root, "buffer_line_height")) |v| {
        if (v == .object) {
            out.line_height = .custom;
            out.buffer.line_height = try number(json.field(v, "custom") orelse return error.InvalidSettings, 1, 4);
        } else {
            out.line_height = if (v == .null) .comfortable else try enumeration(Settings.LineHeight, v);
            out.buffer.line_height = switch (out.line_height) {
                .standard => 1.3,
                .comfortable => 1.618,
                .custom => return error.InvalidSettings,
            };
        }
    }
    if (json.field(root, "markdown_preview")) |md| {
        if (md == .null) {
            out.markdown_family = null;
            out.markdown_code_family = null;
            out.markdown_size = null;
            out.markdown_font_fallbacks = null;
        } else {
            if (md != .object) return error.InvalidSettings;
            if (json.field(md, "font_family")) |v| out.markdown_family = try fonts.fontFamily(v);
            if (json.field(md, "code_font_family")) |v| out.markdown_code_family = try fonts.fontFamily(v);
            if (json.field(md, "font_size")) |v| out.markdown_size = if (v == .null) null else try number(v, 6, 96);
            if (json.field(md, "font_fallbacks")) |v| out.markdown_font_fallbacks = try fonts.fontFallbacks(arena, v);
        }
    }
    if (json.field(root, "text_rendering_mode")) |v| out.rendering = if (v == .null) .platform_default else try enumeration(Settings.Rendering, v);
    try applyEditor(&out.editor, arena, root);
}

fn language(v: Value) Error!Settings.Language {
    if (v != .string) return error.InvalidSettings;
    if (std.ascii.eqlIgnoreCase(v.string, "zh-CN") or std.ascii.eqlIgnoreCase(v.string, "zh_cn")) return .zh_cn;
    return enumeration(Settings.Language, v);
}

fn face(out: *contract.Typeface, arena: Allocator, root: Value, comptime prefix: []const u8, default_size: f32) Error!void {
    if (json.field(root, prefix ++ "_font_family")) |v| out.font.family = try fonts.fontFamily(v);
    if (json.field(root, prefix ++ "_font_size")) |v| out.size = if (v == .null) default_size else try number(v, 6, 96);
    if (json.field(root, prefix ++ "_font_weight")) |v| {
        if (v == .null) out.weight = .regular else {
            const n = try number(v, 100, 900);
            if (n != @trunc(n)) return error.InvalidSettings;
            out.weight = @fromBackingInt(@intCast(@as(u16, @intFromFloat(n))));
        }
    }
    if (json.field(root, prefix ++ "_font_fallbacks")) |v| out.font.fallbacks = (try fonts.fontFallbacks(arena, v)) orelse &.{};
    if (json.field(root, prefix ++ "_font_features")) |v| out.font.features = try fonts.fontFeatures(arena, v);
}

fn applyEditor(out: *contract.EditorAppearance, arena: Allocator, root: Value) Error!void {
    const defaults: contract.EditorAppearance = .{};
    const fields = @typeInfo(contract.EditorAppearance).@"struct";
    inline for (fields.field_names, fields.field_types) |key, T| {
        if (comptime !std.mem.eql(u8, key, "wrap_guides")) {
            const field = blk: {
                const v = json.field(root, key) orelse break :blk null;
                if (comptime std.mem.eql(u8, key, "cursor_animation")) {
                    if (v == .null) break :blk v;
                    if (v != .object) return error.InvalidSettings;
                    break :blk json.field(v, "enabled");
                }
                break :blk v;
            };
            if (field) |v| @field(out, key) = try editorValue(T, key, v, @field(defaults, key));
        }
    }
    if (json.field(root, "wrap_guides")) |v| {
        if (v == .null) {
            out.wrap_guides = &.{};
            return;
        }
        if (v != .array or v.array.items.len > 32) return error.InvalidSettings;
        const columns = try arena.alloc(u16, v.array.items.len);
        for (columns, v.array.items) |*column, cell| {
            if (cell != .integer or cell.integer <= 0 or cell.integer > 4096) return error.InvalidSettings;
            column.* = @intCast(cell.integer);
        }
        out.wrap_guides = columns;
    }
}

fn editorValue(comptime T: type, comptime key: []const u8, v: Value, default: T) Error!T {
    if (v == .null) return default;
    switch (T) {
        bool => {
            if (v == .bool) return v.bool;
            if (comptime std.mem.eql(u8, key, "reduce_motion")) {
                if (v == .string and std.mem.eql(u8, v.string, "on")) return true;
                if (v == .string and std.mem.eql(u8, v.string, "off")) return false;
            }
            return error.InvalidSettings;
        },
        f32 => return number(v, 0, if (comptime std.mem.eql(u8, key, "unnecessary_code_fade")) 0.9 else 106),
        else => {
            if (T == contract.EditorAppearance.MultiCursor and v == .string) {
                for ([_][]const u8{ "cmd_or_ctrl", "cmd", "ctrl" }) |alias| if (std.mem.eql(u8, alias, v.string)) return .ctrl_or_cmd;
            }
            return enumeration(T, v);
        },
    }
}

fn enumeration(comptime E: type, v: Value) Error!E {
    if (v != .string) return error.InvalidSettings;
    return std.meta.stringToEnum(E, v.string) orelse error.InvalidSettings;
}

fn number(v: Value, min: f64, max: f64) Error!f32 {
    const n: f64 = switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidSettings,
        else => return error.InvalidSettings,
    };
    if (!(n >= min and n <= max)) return error.InvalidSettings;
    return @floatCast(n);
}
