//! Patches individual settings without rewriting unrelated JSONC.
const std = @import("std");
const json = @import("../config/json.zig");
const contract = @import("autocode_settings_contract");
const terminal_settings = @import("../preferences/terminal.zig");
const Appearance = contract.Appearance;
const Terminal = contract.Terminal;
const Allocator = std.mem.Allocator;
const Span = struct { start: usize, end: usize };
const Scanner = std.json.Scanner;

/// The caller owns the result via its scratch arena. The source is validated before editing.
pub fn patch(
    arena: Allocator,
    source: []const u8,
    name: []const u8,
    target: Appearance,
    system: Appearance,
) (json.Error || error{InvalidSettings})![]const u8 {
    const normalized = try json.normalize(arena, source);
    const root = try json.parseNormalized(arena, normalized);
    if (root != .object) return error.InvalidSettings;
    const quoted = try std.json.Stringify.valueAlloc(arena, name, .{});
    const found = try fields(arena, normalized, .{ "theme", "" });
    const theme = json.field(root, "theme") orelse
        return insert(arena, source, found, try member(arena, "theme", quoted));
    const span = found.values[0].?;
    switch (theme) {
        .string => return splice(arena, source, span, quoted),
        .object => {},
        else => return error.InvalidSettings,
    }

    const side = @tagName(target);
    const current_mode = if (json.field(theme, "mode")) |m| blk: {
        if (m != .string) return error.InvalidSettings;
        break :blk m.string;
    } else "system";
    const mode_needed = !std.mem.eql(u8, current_mode, side) and
        !(std.mem.eql(u8, current_mode, "system") and target == system);
    if (!std.mem.eql(u8, current_mode, "system") and
        !std.mem.eql(u8, current_mode, "light") and
        !std.mem.eql(u8, current_mode, "dark")) return error.InvalidSettings;

    const nested = try fields(arena, normalized[span.start..span.end], .{ side, "mode" });
    const raw = source[span.start..span.end];
    const mode_value = if (target == .light) "\"light\"" else "\"dark\"";
    var additions: []const u8 = "";
    var edits: [2]Edit = undefined;
    var count: usize = 0;
    for ([_][]const u8{ side, "mode" }, [_][]const u8{ quoted, mode_value }, 0..) |key, val, i| {
        if (i == 1 and !mode_needed) break;
        if (nested.values[i]) |value_span| {
            edits[count] = .{ .span = value_span, .text = val };
            count += 1;
        } else {
            const field = try member(arena, key, val);
            additions = if (additions.len == 0) field else try std.mem.concat(arena, u8, &.{ additions, ", ", field });
        }
    }
    if (count == 2 and edits[0].span.start < edits[1].span.start) {
        std.mem.swap(Edit, &edits[0], &edits[1]);
    }
    var updated = raw;
    for (edits[0..count]) |edit| updated = try splice(arena, updated, edit.span, edit.text);
    if (additions.len != 0) updated = try insert(arena, updated, nested, additions);
    return splice(arena, source, span, updated);
}

/// Patches a fixed icon choice or the active side of a dynamic choice, preserving mode.
pub fn patchIcon(
    arena: Allocator,
    source: []const u8,
    name: ?[]const u8,
    system: Appearance,
) (json.Error || error{InvalidSettings})![]const u8 {
    const key = "icon_theme";
    const normalized = try json.normalize(arena, source);
    const root = try json.parseNormalized(arena, normalized);
    if (root != .object) return error.InvalidSettings;
    const quoted = try std.json.Stringify.valueAlloc(arena, name, .{});
    const found = try fields(arena, normalized, .{ key, "" });
    const span = found.values[0] orelse
        return insert(arena, source, found, try member(arena, key, quoted));
    const value = json.field(root, key).?;
    if (value == .string or value == .null) return splice(arena, source, span, quoted);
    if (value != .object) return error.InvalidSettings;
    const mode = json.field(value, "mode") orelse std.json.Value{ .string = "system" };
    if (mode != .string) return error.InvalidSettings;
    const side = if (std.mem.eql(u8, mode.string, "system")) @tagName(system) else mode.string;
    if (!std.mem.eql(u8, side, "light") and !std.mem.eql(u8, side, "dark"))
        return error.InvalidSettings;
    const raw = source[span.start..span.end];
    const nested = try fields(arena, normalized[span.start..span.end], .{ side, "" });
    const updated = if (nested.values[0]) |at|
        try splice(arena, raw, at, quoted)
    else
        try insert(arena, raw, nested, try member(arena, side, quoted));
    return splice(arena, source, span, updated);
}

/// Edits only the selected terminal member, inserting its parent when needed.
pub fn patchTerminal(
    arena: Allocator,
    source: []const u8,
    change: Terminal.Change,
) (json.Error || error{InvalidSettings})![]const u8 {
    const normalized = try json.normalize(arena, source);
    const root = try json.parseNormalized(arena, normalized);
    if (root != .object) return error.InvalidSettings;
    const key = @tagName(change);
    const encoded = try switch (change) {
        .shell => |choice| switch (choice) {
            .system => std.json.Stringify.valueAlloc(arena, "system", .{}),
            .program => |program| if (program.args.len == 0)
                std.json.Stringify.valueAlloc(arena, .{ .program = program.program }, .{})
            else
                std.json.Stringify.valueAlloc(arena, .{ .with_arguments = program }, .{}),
        },
        .working_directory => |choice| switch (choice) {
            .always => |path| std.json.Stringify.valueAlloc(arena, .{ .always = .{ .directory = path } }, .{}),
            else => std.json.Stringify.valueAlloc(arena, @tagName(choice), .{}),
        },
        .font_size => |size| blk: {
            if (size) |n| {
                if (!(n >= Terminal.min_font_size and n <= Terminal.max_font_size)) return error.InvalidSettings;
            }
            break :blk std.json.Stringify.valueAlloc(arena, size, .{});
        },
        .font_family => |family| blk: {
            const current = if (json.field(root, "terminal")) |terminal| json.field(terminal, key) else null;
            if (family) |name| {
                _ = try terminal_settings.fontFamily(.{ .string = name });
                if (current) |value| {
                    if (value == .string and std.mem.eql(u8, value.string, name)) return source;
                }
            } else if (current) |value| {
                if (value == .null) return source;
            }
            break :blk std.json.Stringify.valueAlloc(arena, family, .{});
        },
        inline else => |value| blk: {
            if (@TypeOf(value) == f32) {
                if (!std.math.isFinite(value)) return error.InvalidSettings;
            }
            break :blk std.json.Stringify.valueAlloc(arena, value, .{});
        },
    };
    const path: []const []const u8 = switch (change) {
        .breadcrumbs => &.{ "terminal", "toolbar", key },
        .scrollbar => &.{ "terminal", "scrollbar", "show" },
        else => &.{ "terminal", key },
    };
    return patchMember(arena, source, normalized, path, encoded);
}

pub fn patchGeneral(arena: Allocator, source: []const u8, change: contract.General.Change) (json.Error || error{InvalidSettings})![]const u8 {
    const normalized = try json.normalize(arena, source);
    const root = try json.parseNormalized(arena, normalized);
    if (root != .object) return error.InvalidSettings;
    const key = @tagName(change);
    const path: []const []const u8 = switch (change) {
        .log_level => &.{ "logs", "level" },
        .log_visible => &.{ "logs", "visible" },
        .restore_unsaved_buffers, .trust_all_worktrees => &.{ "session", key },
        else => &.{key},
    };
    const value = try switch (change) {
        inline else => |item| std.json.Stringify.valueAlloc(arena, item, .{}),
    };
    return patchMember(arena, source, normalized, path, value);
}

pub fn patchAppearance(arena: Allocator, source: []const u8, change: contract.AppearanceSettings.Change) (json.Error || error{InvalidSettings})![]const u8 {
    const normalized = try json.normalize(arena, source);
    if (try json.parseNormalized(arena, normalized) != .object) return error.InvalidSettings;
    const path: []const []const u8 = switch (change) {
        .theme_name, .theme_variant => &.{"theme"},
        .theme_mode => &.{ "theme", "mode" },
        .theme_light => &.{ "theme", "light" },
        .theme_dark => &.{ "theme", "dark" },
        .icon_name, .icon_variant => &.{"icon_theme"},
        .icon_mode => &.{ "icon_theme", "mode" },
        .icon_light => &.{ "icon_theme", "light" },
        .icon_dark => &.{ "icon_theme", "dark" },
        .cursor_animation => &.{ "cursor_animation", "enabled" },
        .custom_line_height => &.{"buffer_line_height"},
        .markdown_font_family => &.{ "markdown_preview", "font_family" },
        .markdown_code_font_family => &.{ "markdown_preview", "code_font_family" },
        .markdown_font_size => &.{ "markdown_preview", "font_size" },
        else => &.{@tagName(change)},
    };
    const encoded = try switch (change) {
        .theme_variant, .icon_variant => |selection| if (selection.variant == .fixed)
            std.json.Stringify.valueAlloc(arena, selection.fixed, .{})
        else
            std.json.Stringify.valueAlloc(arena, .{ .mode = selection.mode, .light = selection.light, .dark = selection.dark }, .{}),
        .ui_language => |value| std.json.Stringify.valueAlloc(arena, if (value) |lang| (if (lang == .en) "en" else "zh-CN") else "system", .{}),
        .reduce_motion => |value| std.json.Stringify.valueAlloc(arena, if (value) "on" else "off", .{}),
        .multi_cursor_modifier => |value| std.json.Stringify.valueAlloc(arena, if (value == .alt) "alt" else "cmd_or_ctrl", .{}),
        .custom_line_height => |value| std.json.Stringify.valueAlloc(arena, .{ .custom = value }, .{}),
        inline else => |value| std.json.Stringify.valueAlloc(arena, value, .{}),
    };
    return patchMember(arena, source, normalized, path, encoded);
}

/// Writes one editor value, or null to inherit, under the root or `languages.<name>`.
pub fn patchEditor(arena: Allocator, source: []const u8, change: contract.editor.Change) (json.Error || error{InvalidSettings})![]const u8 {
    const E = contract.editor;
    const normalized = try json.normalize(arena, source);
    const root = try json.parseNormalized(arena, normalized);
    if (root != .object) return error.InvalidSettings;
    const f = E.field(change.id);
    const language = if (f.scope == .language) change.language else null;
    var path: std.ArrayList([]const u8) = .empty;
    if (language) |name| {
        // Path parts are written verbatim as JSON keys.
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "\"\\") != null) return error.InvalidSettings;
        for (name) |byte| if (byte < 0x20) return error.InvalidSettings;
        try path.appendSlice(arena, &.{ "languages", name });
    }
    // Variant payloads replace their parent value with a single-key object.
    const target = switch (change.id) {
        .autosave_delay => "autosave",
        .git_gutter_custom_width => "gutter.git_gutter_width",
        .project_panel_title_tooltip_delay_ms => "project_panel.title_tooltip_delay",
        else => f.path,
    };
    var parts = std.mem.splitScalar(u8, target, '.');
    while (parts.next()) |part| try path.append(arena, part);
    const scope = if (language) |name| json.field(json.field(root, "languages") orelse .null, name) orelse .null else root;
    const value = change.value orelse return patchMember(arena, source, normalized, path.items, "null");
    const encoded = switch (change.id) {
        .autosave => if (value.choice == 1)
            try std.fmt.allocPrint(arena, "{{\"after_delay\": {{\"milliseconds\": {d}}}}}", .{existing(scope, &.{ "autosave", "after_delay", "milliseconds" }) orelse 1000})
        else
            try std.json.Stringify.valueAlloc(arena, f.kind.choice[value.choice].json, .{}),
        .autosave_delay => try std.fmt.allocPrint(arena, "{{\"after_delay\": {{\"milliseconds\": {d}}}}}", .{value.number}),
        .gutter_git_gutter_width => if (value.choice == 1)
            try std.fmt.allocPrint(arena, "{{\"custom\": {d}}}", .{existing(scope, &.{ "gutter", "git_gutter_width", "custom" }) orelse 3})
        else
            "\"default\"",
        .git_gutter_custom_width => try std.fmt.allocPrint(arena, "{{\"custom\": {d}}}", .{value.number}),
        .project_panel_title_tooltip_delay => if (value.choice == @backingInt(E.panels.TitleTooltipDelay.custom))
            try std.fmt.allocPrint(arena, "{{\"custom\": {d}}}", .{existing(scope, &.{ "project_panel", "title_tooltip_delay", "custom" }) orelse E.panels.default_tooltip_delay_ms})
        else
            try std.json.Stringify.valueAlloc(arena, f.kind.choice[value.choice].json, .{}),
        .project_panel_title_tooltip_delay_ms => try std.fmt.allocPrint(arena, "{{\"custom\": {d}}}", .{value.number}),
        .title_bar_button_layout => switch (value) {
            .choice => |i| switch (i) {
                0, 1 => try std.json.Stringify.valueAlloc(arena, f.kind.choice[i].json, .{}),
                2 => try std.json.Stringify.valueAlloc(arena, E.window_layout.default_custom_button_layout, .{}),
                else => return error.InvalidSettings,
            },
            .text => |text| try std.json.Stringify.valueAlloc(arena, text, .{}),
            else => return error.InvalidSettings,
        },
        .window_title_format, .window_title_separator, .git_panel_fallback_branch_name => switch (value) {
            .text => |text| if (change.id == .window_title_format and text.len == 0)
                "null"
            else
                try std.json.Stringify.valueAlloc(arena, text, .{}),
            else => return error.InvalidSettings,
        },
        else => switch (value) {
            .flag => |b| if (b) "true" else "false",
            .choice => |i| try std.json.Stringify.valueAlloc(arena, f.kind.choice[i].json, .{}),
            .number => |n| if (n == 0 and (change.id == .max_tabs or change.id == .activity_bar_icon_size)) "null" else try std.fmt.allocPrint(arena, "{d}", .{n}),
            .names => |names| if (change.id == .debuggers)
                try std.json.Stringify.valueAlloc(arena, names, .{})
            else
                return error.InvalidSettings,
            .glyph, .columns, .associations, .text, .json, .formatter_executable => return error.InvalidSettings, // Edited through JSONC.
        },
    };
    return patchMember(arena, source, normalized, path.items, encoded);
}

fn existing(root: std.json.Value, path: []const []const u8) ?f64 {
    var current = root;
    for (path) |part| {
        if (current != .object) return null;
        current = json.field(current, part) orelse return null;
    }
    return switch (current) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => null,
    };
}

/// Appends exact-context user overrides while preserving existing JSONC comments and commas.
pub fn patchKeymap(arena: Allocator, source: []const u8, edit: contract.KeymapEdit) (json.Error || error{InvalidKeymap})![]const u8 {
    const normalized = try json.normalize(arena, source);
    const root = try json.parseNormalized(arena, normalized);
    if (root != .array) return error.InvalidKeymap;
    const at = std.mem.findScalarLast(u8, normalized, ']') orelse return error.InvalidKeymap;
    const context = try std.json.Stringify.valueAlloc(arena, edit.context, .{});
    const key = try std.json.Stringify.valueAlloc(arena, edit.keys, .{});
    const value = if (edit.action) |action| try std.json.Stringify.valueAlloc(arena, action, .{}) else "null";
    const previous = if (edit.previous_keys) |old| try std.json.Stringify.valueAlloc(arena, old, .{}) else null;
    const removal = if (previous) |old| try std.mem.concat(arena, u8, &.{ old, ":null," }) else "";
    const item = try std.fmt.allocPrint(arena, "{{\"context\":{s},\"use_key_equivalents\":{s},\"bindings\":{{{s}{s}:{s}}}}}", .{
        context, if (edit.use_key_equivalents) "true" else "false", removal, key, value,
    });
    var before = at;
    while (before > 0 and std.ascii.isWhitespace(normalized[before - 1])) before -= 1;
    // Insert before trailing comments/commas so neither needs to be rewritten.
    const comma = if (root.array.items.len == 0) "" else ",";
    return std.mem.concat(arena, u8, &.{ source[0..before], comma, "\n  ", item, "\n", source[before..] });
}

/// Stores the selected base scheme outside profile definitions.
pub fn patchBaseKeymap(arena: Allocator, source: []const u8, preset: contract.BaseKeymap) (json.Error || error{InvalidSettings})![]const u8 {
    const normalized = try json.normalize(arena, source);
    const root = try json.parseNormalized(arena, normalized);
    if (root != .object) return error.InvalidSettings;
    const value = try std.json.Stringify.valueAlloc(arena, preset.name(), .{});
    return patchMember(arena, source, normalized, &.{"base_keymap"}, value);
}

fn patchMember(arena: Allocator, source: []const u8, normalized: []const u8, path: []const []const u8, value: []const u8) (json.Error || error{InvalidSettings})![]const u8 {
    const found = try fields(arena, normalized, .{ path[0], "" });
    if (found.values[0]) |span| {
        if (path.len == 1) return splice(arena, source, span, value);
        if (std.mem.eql(u8, normalized[span.start..span.end], "null")) {
            const inner = try patchMember(arena, "{}", "{}", path[1..], value);
            return splice(arena, source, span, inner);
        }
        if (normalized[span.start] != '{') return error.InvalidSettings;
        const inner = try patchMember(arena, source[span.start..span.end], normalized[span.start..span.end], path[1..], value);
        return splice(arena, source, span, inner);
    }
    var encoded = value;
    var i = path.len;
    while (i > 1) {
        i -= 1;
        encoded = try std.mem.concat(arena, u8, &.{ "{", try member(arena, path[i], encoded), "}" });
    }
    return insert(arena, source, found, try member(arena, path[0], encoded));
}

const Edit = struct { span: Span, text: []const u8 };
const Fields = struct {
    after_open: usize,
    has_members: bool = false,
    values: [2]?Span = @splat(null),
};

fn fields(arena: Allocator, bytes: []const u8, names: [2][]const u8) json.Error!Fields {
    var scan = Scanner.initCompleteInput(arena, bytes);
    defer scan.deinit();
    if (try peek(&scan) != .object_begin) return error.InvalidJson;
    _ = scan.next() catch |err| return translate(err);
    var result: Fields = .{ .after_open = scan.cursor };
    while (try peek(&scan) != .object_end) {
        const token = scan.nextAllocMax(arena, .alloc_if_needed, bytes.len) catch |err|
            return translate(err);
        const key = switch (token) {
            .string => |text| text,
            .allocated_string => |text| text,
            else => return error.InvalidJson,
        };
        _ = try peek(&scan); // Skip the colon and whitespace before capturing the value span.
        const start = scan.cursor;
        scan.skipValue() catch |err| return translate(err);
        result.has_members = true;
        for (names, &result.values) |name, *value| {
            if (std.mem.eql(u8, key, name)) value.* = .{ .start = start, .end = scan.cursor };
        }
    }
    return result;
}

fn peek(scan: *Scanner) json.Error!std.json.TokenType {
    return scan.peekNextTokenType() catch |err| return translate(err);
}

fn translate(err: anyerror) json.Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
}

fn member(arena: Allocator, key: []const u8, value: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ "\"", key, "\": ", value });
}

fn insert(arena: Allocator, source: []const u8, at: Fields, text: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{
        source[0..at.after_open], text, if (at.has_members) ", " else "", source[at.after_open..],
    });
}

fn splice(arena: Allocator, source: []const u8, span: Span, text: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ source[0..span.start], text, source[span.end..] });
}
