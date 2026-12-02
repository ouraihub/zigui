//! JSONC projection for the editor page. Global values sit at the settings root; per-language
//! overrides sit under `languages.<name>`. A present field replaces the previous layer.
const std = @import("std");
const contract = @import("autocode_settings_contract");
const E = contract.editor;
const json = @import("settings_json.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
pub const Error = Allocator.Error || error{InvalidSettings};

/// Accumulates layers in order; `finish` publishes borrowed language names.
pub const Merge = struct {
    global: [E.count]?E.Value = @splat(null),
    languages: std.ArrayList(E.Override) = .empty,

    pub fn apply(self: *Merge, arena: Allocator, root: Value) Error!void {
        try self.applyMode(arena, root, .all);
    }

    const Mode = enum { all, authorization, profile };

    fn applyMode(self: *Merge, arena: Allocator, root: Value, comptime mode: Mode) Error!void {
        try read(arena, &self.global, root, .global, mode);
        const languages = json.field(root, "languages") orelse return;
        if (languages == .null) return;
        if (languages != .object) return error.InvalidSettings;
        var it = languages.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == .null) continue;
            if (entry.value_ptr.* != .object) return error.InvalidSettings;
            const slot = for (self.languages.items) |*item| {
                if (std.mem.eql(u8, item.name, entry.key_ptr.*)) break item;
            } else blk: {
                try self.languages.append(arena, .{ .name = try arena.dupe(u8, entry.key_ptr.*) });
                break :blk &self.languages.items[self.languages.items.len - 1];
            };
            try read(arena, &slot.values, entry.value_ptr.*, .language, mode);
        }
    }

    /// Execution consent comes from user roots, not from the selected profile.
    pub fn applyFormatterAuthorization(self: *Merge, arena: Allocator, root: Value) Error!void {
        try self.applyMode(arena, root, .authorization);
    }

    pub fn applyProfile(self: *Merge, arena: Allocator, root: Value) Error!void {
        try self.applyMode(arena, root, .profile);
    }

    pub fn finish(self: *Merge) E.Settings {
        return .{ .global = self.global, .languages = self.languages.items };
    }
};

fn read(arena: Allocator, out: *[E.count]?E.Value, root: Value, scope: E.Scope, comptime mode: Merge.Mode) Error!void {
    @setEvalBranchQuota(12000);
    inline for (E.fields, 0..) |f, i| {
        const id: E.Id = @fromBackingInt(i);
        const authorization = id == .prettier_allowed or id == .prettier_executable;
        if ((mode == .all or authorization == (mode == .authorization)) and (scope == .global or f.scope == .language)) {
            if (try lookup(root, f.path)) |raw| out[i] = try decode(arena, id, raw);
        }
    }
}

fn lookup(root: Value, comptime path: []const u8) Error!?Value {
    // Variant payloads: the parent object carries the variant name as its only key.
    if (comptime std.mem.eql(u8, path, "autosave.after_delay.milliseconds")) {
        const parent = json.field(root, "autosave") orelse return null;
        if (parent != .object) return null;
        const delay = json.field(parent, "after_delay") orelse return null;
        return if (delay == .object) json.field(delay, "milliseconds") else error.InvalidSettings;
    }
    if (comptime std.mem.eql(u8, path, "gutter.git_gutter_width.custom")) {
        const parent = json.field(json.field(root, "gutter") orelse return null, "git_gutter_width") orelse return null;
        return if (parent == .object) json.field(parent, "custom") else null;
    }
    if (comptime std.mem.eql(u8, path, "project_panel.title_tooltip_delay.custom")) {
        const delay = json.field(json.field(root, "project_panel") orelse return null, "title_tooltip_delay") orelse return null;
        return if (delay == .object) json.field(delay, "custom") else null;
    }
    var current = root;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| {
        if (current == .null) return null;
        if (current != .object) return error.InvalidSettings;
        current = json.field(current, part) orelse return null;
    }
    return current;
}

fn decode(arena: Allocator, comptime id: E.Id, raw: Value) Error!?E.Value {
    if (raw == .null) return null;
    const f = comptime E.field(id);
    switch (f.kind) {
        .text => return if (raw == .string) .{ .text = raw.string } else error.InvalidSettings,
        .json => switch (id) {
            .wrap_guides => {
                if (raw != .array or raw.array.items.len > 32) return error.InvalidSettings;
                var columns: [32]u16 = undefined;
                for (columns[0..raw.array.items.len], raw.array.items) |*column, cell| {
                    if (cell != .integer or cell.integer <= 0 or cell.integer > 4096) return error.InvalidSettings;
                    column.* = @intCast(cell.integer);
                }
                return .{ .columns = try arena.dupe(u16, columns[0..raw.array.items.len]) };
            },
            .whitespace_map_space, .whitespace_map_tab => {
                if (raw != .string or raw.string.len == 0 or raw.string.len > 4 or
                    raw.string[0] <= ' ' or raw.string[0] == 0x7f or
                    (std.unicode.utf8CountCodepoints(raw.string) catch 0) != 1) return error.InvalidSettings;
                return .{ .glyph = raw.string };
            },
            .language_servers, .debuggers, .prettier_plugins, .file_scan_exclusions, .file_scan_inclusions, .hidden_files => return .{ .names = try decodeNames(arena, raw) },
            .prettier_parser => {
                if (raw != .string or (raw.string.len != 0 and !validName(raw.string))) return error.InvalidSettings;
                return .{ .text = raw.string };
            },
            .prettier_options => {
                if (raw != .object or raw.object.count() > 64) return error.InvalidSettings;
                return .{ .json = raw };
            },
            .prettier_executable => {
                if (raw != .object or raw.object.count() != 2) return error.InvalidSettings;
                const path = json.field(raw, "path") orelse return error.InvalidSettings;
                const sha256 = json.field(raw, "sha256") orelse return error.InvalidSettings;
                if (path != .string or path.string.len == 0 or path.string.len > 4096 or
                    !std.unicode.utf8ValidateSlice(path.string) or
                    sha256 != .string or sha256.string.len != 64) return error.InvalidSettings;
                for (path.string) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidSettings;
                var digest: [32]u8 = undefined;
                _ = std.fmt.hexToBytes(&digest, sha256.string) catch return error.InvalidSettings;
                const spelling = try arena.dupe(u8, path.string);
                for (spelling) |*byte| if (byte.* == '/') {
                    byte.* = '\\';
                };
                return .{ .formatter_executable = .{ .path = spelling, .sha256 = digest } };
            },
            .file_type_associations => {
                if (raw != .object or raw.object.count() > 256) return error.InvalidSettings;
                const associations = try arena.alloc(E.Association, raw.object.count());
                for (associations, raw.object.keys(), raw.object.values()) |*item, language, patterns| {
                    if (!validName(language)) return error.InvalidSettings;
                    item.* = .{ .language = language, .patterns = try decodeNames(arena, patterns) };
                }
                return .{ .associations = associations };
            },
            else => return null,
        },
        .toggle => return if (raw == .bool) .{ .flag = raw.bool } else error.InvalidSettings,
        .number => |n| {
            const value: f32 = switch (raw) {
                .integer => |v| @floatFromInt(v),
                .float => |v| @floatCast(v),
                else => return error.InvalidSettings,
            };
            if (id == .activity_bar_icon_size and value == 0) return .{ .number = 0 };
            if (!(value >= n.min and value <= n.max)) return error.InvalidSettings;
            if (n.integer and value != @trunc(value)) return error.InvalidSettings;
            return .{ .number = value };
        },
        .choice => |choices| {
            if (id == .project_panel_title_tooltip_delay) switch (raw) {
                .string => if (std.mem.eql(u8, raw.string, "custom")) return error.InvalidSettings,
                .object => if (raw.object.count() != 1 or json.field(raw, "custom") == null or json.field(raw, "custom").? == .null) return error.InvalidSettings,
                else => return error.InvalidSettings,
            };
            if (id == .title_bar_button_layout) {
                if (raw != .string) return error.InvalidSettings;
                for (choices[0..2], 0..) |choice, i| {
                    if (std.mem.eql(u8, choice.json, raw.string)) return .{ .choice = @intCast(i) };
                }
                return .{ .text = raw.string };
            }
            // Variants with payloads are objects keyed by the variant name.
            if ((id == .debugger_stepping_granularity or E.version_control.groupIndex(f) != null or E.agent_chat.groupIndex(f) != null) and raw != .string) return error.InvalidSettings;
            const name = switch (raw) {
                .string => |text| text,
                .object => |object| if (object.count() == 1) object.keys()[0] else return error.InvalidSettings,
                else => return error.InvalidSettings,
            };
            const alias = if (id == .soft_wrap and std.mem.eql(u8, name, "preferred_line_length")) "bounded" else name;
            if (id == .agent_chat_commit_message_agent and std.mem.eql(u8, alias, "automatic")) return null;
            for (choices, 0..) |choice, i| if (std.mem.eql(u8, choice.json, alias)) return .{ .choice = @intCast(i) };
            return error.InvalidSettings;
        },
    }
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 256 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

fn decodeNames(arena: Allocator, raw: Value) Error![]const []const u8 {
    if (raw != .array or raw.array.items.len > 128) return error.InvalidSettings;
    const out = try arena.alloc([]const u8, raw.array.items.len);
    for (out, raw.array.items) |*name, cell| {
        if (cell != .string or !validName(cell.string)) return error.InvalidSettings;
        name.* = cell.string;
    }
    return out;
}

/// Registry languages plus names that appear only in overrides, sorted for the picker.
pub fn languageNames(arena: Allocator, registry: []const []const u8, settings: E.Settings) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = try .initCapacity(arena, registry.len + settings.languages.len);
    names.appendSliceAssumeCapacity(registry);
    for (settings.languages) |entry| for (names.items) |name| {
        if (std.mem.eql(u8, name, entry.name)) break;
    } else names.appendAssumeCapacity(entry.name);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    return names.items;
}

test "editor settings merge global values, variant payloads and language overrides" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var merge: Merge = .{};
    try merge.apply(a, try json.parse(a, a,
        \\{"tab_size": 2, "autosave": {"after_delay": {"milliseconds": 500}},
        \\ "gutter": {"line_numbers": false, "git_gutter_width": {"custom": 5}},
        \\ "soft_wrap": "preferred_line_length", "scrollbar": {"show": "never"},
        \\ "wrap_guides": [72], "whitespace_map": {"space":"·"},
        \\ "languages": {"Zig": {"tab_size": 8, "hard_tabs": true, "wrap_guides": [80,120], "scrollbar": {"show": "always"}}}}
    ));
    try merge.apply(a, try json.parse(a, a, "{\"languages\":{\"Zig\":{\"hard_tabs\":false}}}"));
    const s = merge.finish();
    try t.expectEqual(@as(f32, 8), s.number(.tab_size, "Zig"));
    try t.expectEqual(@as(f32, 2), s.number(.tab_size, "Rust"));
    try t.expect(!s.flag(.hard_tabs, "Zig"));
    try t.expectEqualSlices(u16, &.{ 80, 120 }, s.get(.wrap_guides, "Zig").?.columns);
    try t.expectEqualSlices(u16, &.{72}, s.get(.wrap_guides, "Rust").?.columns);
    try t.expectEqualStrings("·", s.get(.whitespace_map_space, "Zig").?.glyph);
    try t.expectEqual(E.Autosave.after_delay, s.choice(E.Autosave, .autosave, null));
    try t.expectEqual(@as(f32, 500), s.number(.autosave_delay, null));
    try t.expectEqual(@as(f32, 5), s.number(.git_gutter_custom_width, null));
    try t.expect(!s.flag(.gutter_line_numbers, null));
    try t.expectEqual(E.SoftWrap.bounded, s.choice(E.SoftWrap, .soft_wrap, null));
    // Global-only fields ignore language sections.
    try t.expectEqual(E.ShowScrollbar.never, s.choice(E.ShowScrollbar, .scrollbar_show, "Zig"));
    try t.expectError(error.InvalidSettings, merge.apply(a, try json.parse(a, a, "{\"tab_size\":0}")));
    try t.expectError(error.InvalidSettings, merge.apply(a, try json.parse(a, a, "{\"soft_wrap\":\"sideways\"}")));
}

test "Prettier JSONC values merge by language without granting consent through profiles" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try json.parse(a, a,
        \\{
        \\  // Only the user root can grant formatting and choose an executable.
        \\  "prettier": {"allowed":false, "options":{"semi":false}, "plugins":["example"],
        \\    "executable":{"path":"C:/Tools/prettier.exe","sha256":"00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"}},
        \\  "languages":{"JavaScript":{"prettier":{"allowed":true,"parser":"babel","plugins":[],},},},
        \\}
    );
    var merge: Merge = .{};
    try merge.apply(a, root);
    try merge.applyProfile(a, try json.parse(a, a,
        \\{"prettier":{"allowed":true,"executable":null},"languages":{"JavaScript":{"prettier":{"allowed":false,"parser":"babel-flow"}}}}
    ));
    const effective = merge.finish();
    try t.expect(!effective.flag(.prettier_allowed, null));
    try t.expect(effective.flag(.prettier_allowed, "JavaScript"));
    try t.expectEqualStrings("babel-flow", effective.get(.prettier_parser, "JavaScript").?.text);
    try t.expectEqual(@as(usize, 0), effective.get(.prettier_plugins, "JavaScript").?.names.len);
    try t.expect(!effective.get(.prettier_options, "JavaScript").?.json.object.get("semi").?.bool);
    try t.expectEqual(@as(u8, 0xff), effective.get(.prettier_executable, null).?.formatter_executable.sha256[31]);
    try t.expectEqualStrings("C:\\Tools\\prettier.exe", effective.get(.prettier_executable, null).?.formatter_executable.path);
    var factory: Merge = .{};
    try factory.applyFormatterAuthorization(a, root);
    try t.expect(factory.finish().flag(.prettier_allowed, "JavaScript"));
    try t.expect(factory.finish().get(.prettier_options, null) == null);
    try t.expectError(error.InvalidSettings, merge.apply(a, try json.parse(a, a, "{\"prettier\":{\"executable\":{\"path\":\"prettier.exe\",\"sha256\":\"bad\"}}}")));
}

test "Search & Files settings roundtrip through the editor change path" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const patch = @import("theme_save.zig").patchEditor;
    const initial = "{\"search\": {\"regex\": true}, \"file_scan_inclusions\": [\"**/my files/*\"]}";
    const centered = try patch(a, initial, .{ .id = .search_center_on_match, .language = "Zig", .value = .{ .flag = true } });
    const typed = try patch(a, centered, .{ .id = .search_on_type, .value = .{ .flag = false } });
    const ignored = try patch(a, typed, .{ .id = .finder_include_ignored, .value = .{ .choice = @backingInt(E.search_files.IncludeIgnored.indexed) } });
    const changed = try patch(a, ignored, .{ .id = .file_scan_depth, .value = .{ .number = 0 } });
    var merge: Merge = .{};
    const root = try json.parse(a, a, changed);
    const search = json.field(root, "search").?;
    try t.expect(json.field(search, "center_on_match").?.bool);
    try t.expect(!json.field(search, "search_on_type").?.bool);
    try t.expect(json.field(root, "editor") == null and json.field(root, "languages") == null);
    try merge.apply(a, root);
    const settings = merge.finish();
    try t.expect(settings.flag(.search_center_on_match, null));
    try t.expect(!settings.flag(.search_on_type, null));
    try t.expect(settings.flag(.search_regex, null));
    try t.expectEqual(E.search_files.IncludeIgnored.indexed, settings.choice(E.search_files.IncludeIgnored, .finder_include_ignored, null));
    try t.expectEqual(@as(f32, 0), settings.number(.file_scan_depth, null));
    try t.expectEqualStrings("**/my files/*", settings.get(.file_scan_inclusions, null).?.names[0]);
    try t.expectEqualStrings("**/.git", settings.get(.file_scan_exclusions, null).?.names[0]);
    const invalid = try json.parse(a, a, "{\"file_scan_exclusions\": [42]}");
    try t.expectError(error.InvalidSettings, merge.apply(a, invalid));
}

test "Panels settings roundtrip through the editor and shared terminal change paths" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = @import("theme_save.zig");
    const initial = "{\"terminal\":{\"dock\":\"left\"},\"project_panel\":{\"title_tooltip_delay\":\"default\"}}";
    const mode = try save.patchEditor(a, initial, .{ .id = .project_panel_title_tooltip_delay, .value = .{ .choice = @backingInt(E.panels.TitleTooltipDelay.custom) } });
    const delay = try save.patchEditor(a, mode, .{ .id = .project_panel_title_tooltip_delay_ms, .value = .{ .number = 700 } });
    const start = try save.patchEditor(a, delay, .{ .id = .terminal_starts_open, .value = .{ .flag = true } });
    const branch = try save.patchEditor(a, start, .{ .id = .git_panel_fallback_branch_name, .value = .{ .text = "trunk" } });
    const terminal = try save.patchTerminal(a, branch, .{ .dock = .right });
    var merge: Merge = .{};
    const root = try json.parse(a, a, terminal);
    try merge.apply(a, root);
    const s = merge.finish();
    try t.expectEqual(E.panels.TitleTooltipDelay.custom, s.choice(E.panels.TitleTooltipDelay, .project_panel_title_tooltip_delay, null));
    try t.expectEqual(@as(f32, 700), s.number(.project_panel_title_tooltip_delay_ms, null));
    try t.expect(s.flag(.terminal_starts_open, null));
    try t.expectEqualStrings("trunk", s.get(.git_panel_fallback_branch_name, null).?.text);
    try t.expectEqualStrings("right", json.field(json.field(root, "terminal").?, "dock").?.string);
    try t.expectEqualStrings("**/.*", s.get(.hidden_files, null).?.names[0]);
    try t.expect(s.get(.project_panel_scrollbar_show, null) == null);
    try t.expect(E.available.contains(.search_panel_dock));
    try t.expect(E.available.contains(.outline_panel_auto_fold_dirs));
}

test "Debugger settings defaults and JSONC patch roundtrip" {
    const t = std.testing;
    const Granularity = E.debugger.SteppingGranularity;
    const defaults: E.Settings = .{};
    try t.expectEqual(Granularity.line, defaults.choice(Granularity, .debugger_stepping_granularity, null));
    try t.expectEqual(@as(f32, 2000), defaults.number(.debugger_timeout, null));
    try t.expect(defaults.flag(.debugger_save_breakpoints, null));
    try t.expect(defaults.flag(.debugger_log_dap_communications, null));
    try t.expect(defaults.flag(.debugger_format_dap_log_messages, null));

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: []const u8 = "{ // retain comment\n\"debugger\": {\"unrelated\":true,},\n}";
    const changes = [_]E.Change{
        .{ .id = .debugger_stepping_granularity, .value = .{ .choice = @backingInt(Granularity.instruction) } },
        .{ .id = .debugger_save_breakpoints, .value = .{ .flag = false } },
        .{ .id = .debugger_timeout, .value = .{ .number = 0 } },
        .{ .id = .debugger_log_dap_communications, .value = .{ .flag = false } },
        .{ .id = .debugger_format_dap_log_messages, .value = .{ .flag = false } },
    };
    for (changes) |change| source = try @import("theme_save.zig").patchEditor(a, source, change);
    try t.expect(std.mem.find(u8, source, "// retain comment") != null);
    const root = try json.parse(a, a, source);
    try t.expect(json.field(json.field(root, "debugger").?, "unrelated").?.bool);
    var merge: Merge = .{};
    try merge.apply(a, root);
    const settings = merge.finish();
    for (changes) |change| try t.expectEqualDeep(change.value, settings.explicit(change.id, null));
}

test "Debugger settings reject invalid granularity and out-of-range timeouts" {
    const t = std.testing;
    for ([_]i64{ 0, 60000 }) |n|
        try t.expectEqual(@as(f32, @floatFromInt(n)), (try decode(t.allocator, .debugger_timeout, .{ .integer = n })).?.number);
    for ([_]i64{ -1, 60001 }) |n|
        try t.expectError(error.InvalidSettings, decode(t.allocator, .debugger_timeout, .{ .integer = n }));
    try t.expectError(error.InvalidSettings, decode(t.allocator, .debugger_timeout, .{ .float = 0.5 }));
    try t.expectError(error.InvalidSettings, decode(t.allocator, .debugger_stepping_granularity, .{ .string = "word" }));
}

test "Version Control settings preserve nested keys and JSONC comments" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: []const u8 = "{\"git\": {\"inline_blame\": {\"delay_ms\": 250, // keep\n}, \"branch_picker\": {\"show_author_name\": false,},},}";
    const changes = [_]E.Change{
        .{ .id = .git_disable_git, .value = .{ .flag = true } },
        .{ .id = .git_inline_blame_location, .value = .{ .choice = @backingInt(E.version_control.InlineBlameLocation.status_bar) } },
        .{ .id = .git_file_diff_show_full_file, .value = .{ .flag = false } },
        .{ .id = .git_remote_avatars, .value = .{ .flag = true } },
    };
    for (changes) |change| source = try @import("theme_save.zig").patchEditor(a, source, change);
    try t.expect(std.mem.find(u8, source, "// keep") != null);
    var merge: Merge = .{};
    try merge.apply(a, try json.parse(a, a, source));
    const settings = merge.finish();
    for (changes) |change| try t.expectEqualDeep(change.value, settings.explicit(change.id, null));
    try t.expectEqual(@as(f32, 250), settings.number(.git_inline_blame_delay_ms, null));
    try t.expect(!settings.flag(.git_branch_picker_show_author_name, null));
}

test "Agent Chat JSONC roundtrip preserves inactive settings and normalizes automatic commit agent" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const patch = @import("theme_save.zig").patchEditor;
    const source =
        \\{"agent_chat":{"commit_message":{"agent":"automatic","model":"small",},
        \\ "notifications":true, // keep
        \\ "default_permission":{"claude_code":"accept_edits",},},}
    ;
    const denied = try patch(a, source, .{ .id = .agent_chat_omp_permission, .value = .{ .choice = @backingInt(E.agent_chat.Permission.deny) } });
    const hidden = try patch(a, denied, .{ .id = .agent_chat_dsh, .value = .{ .flag = false } });
    try t.expect(std.mem.find(u8, hidden, "// keep") != null);
    var merge: Merge = .{};
    try merge.apply(a, try json.parse(a, a, hidden));
    const s = merge.finish();
    try t.expectEqual(E.agent_chat.Permission.deny, s.choice(E.agent_chat.Permission, .agent_chat_omp_permission, null));
    try t.expect(!s.flag(.agent_chat_dsh, null));
    try t.expect(s.flag(.agent_chat_notifications, null));
    try t.expectEqualStrings("small", s.get(.agent_chat_commit_message_model, null).?.text);
    try t.expectEqual(@as(u8, 1), s.get(.agent_chat_claude_code_permission, null).?.choice);
    try t.expect(s.explicit(.agent_chat_commit_message_agent, null) == null);
    try t.expectEqual(E.agent_chat.CommitMessageAgent.automatic, s.choice(E.agent_chat.CommitMessageAgent, .agent_chat_commit_message_agent, null));
    const chosen = try patch(a, hidden, .{ .id = .agent_chat_commit_message_agent, .value = .{ .choice = @backingInt(E.agent_chat.CommitMessageAgent.pi) } });
    try merge.apply(a, try json.parse(a, a, chosen));
    try t.expectEqual(E.agent_chat.CommitMessageAgent.pi, merge.finish().choice(E.agent_chat.CommitMessageAgent, .agent_chat_commit_message_agent, null));
    const reset = try patch(a, chosen, .{ .id = .agent_chat_commit_message_agent, .value = null });
    try merge.apply(a, try json.parse(a, a, reset));
    try t.expectEqual(E.agent_chat.CommitMessageAgent.automatic, merge.finish().choice(E.agent_chat.CommitMessageAgent, .agent_chat_commit_message_agent, null));
}
