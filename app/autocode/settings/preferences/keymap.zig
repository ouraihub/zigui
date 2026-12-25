//! Exact-context keymap merge. Shortcut dispatch and context evaluation belong to the host.
const std = @import("std");
const json = @import("../config/json.zig");
const contract = @import("autocode_settings_contract");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;
const whitespace = " \t\r\n";

const Action = contract.Action;
const Binding = contract.Binding;

/// Shape errors in known keymap fields, or allocation failure.
pub const Error = Allocator.Error || error{InvalidKeymap};
/// Applies the native portion of a reference scheme. Context predicates and parameterized
/// actions are deliberately omitted: native dispatch cannot safely evaluate or execute them.
pub fn applyPreset(arena: Allocator, merge: *Merge, preset: contract.BaseKeymap) Error!void {
    if (preset == .none) return;
    for (contract.default_keymap) |binding| {
        const keys = try normalizeKeys(arena, binding.keystrokes);
        const key: Identity = .{ .context = binding.context, .keystrokes = keys };
        try merge.indices.put(arena, key, merge.entries.items.len);
        try merge.entries.append(arena, .{ .context = binding.context, .keystrokes = keys, .action = binding.action, .use_key_equivalents = binding.use_key_equivalents });
    }
    if (preset == .autocode or preset == .cursor) return;
    const source = switch (preset) {
        .vscode => vscode_overlay,
        .jetbrains => jetbrains_overlay,
        .sublime_text => sublime_overlay,
        .atom => atom_overlay,
        .textmate => textmate_overlay,
        .emacs => emacs_overlay,
        .autocode, .cursor, .none => unreachable,
    };
    const overlay = json.parse(arena, arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => unreachable, // Constant sources below.
    };
    merge.source = .base;
    try merge.apply(arena, overlay);
}

// Executable Workspace/global entries of assets/keymaps/linux/*.json (Windows uses the
// Linux overlays). VSCode and TextMate match the default.
const vscode_overlay = "[]";
const jetbrains_overlay =
    \\[{"bindings":{"ctrl-alt-s":"autocode::OpenSettings"}},
    \\ {"context":"Workspace","bindings":{"ctrl-e":"file_finder::Toggle","ctrl-shift-n":"file_finder::Toggle",
    \\  "ctrl-alt-n":"file_finder::Toggle","ctrl-shift-a":"command_palette::Toggle","alt-1":"project_panel::ToggleFocus"}}]
;
const sublime_overlay =
    \\[{"context":"Workspace","bindings":{"ctrl-k ctrl-b":"workspace::ToggleLeftDock"}}]
;
const atom_overlay =
    \\[{"context":"Workspace","bindings":{"ctrl-k ctrl-b":"workspace::ToggleLeftDock","ctrl-t":"file_finder::Toggle"}}]
;
const textmate_overlay = "[]";
const emacs_overlay =
    \\[{"context":"Workspace","bindings":{"alt-x":"command_palette::Toggle","ctrl-x ctrl-c":"autocode::Quit",
    \\  "ctrl-x ctrl-f":"file_finder::Toggle","ctrl-x ctrl-w":"workspace::SaveAs"}}]
;

const Identity = struct {
    context: []const u8,
    keystrokes: []const u8,
};

const IdentityContext = struct {
    pub fn hash(_: @This(), key: Identity) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(key.context);
        h.update(&.{0});
        h.update(key.keystrokes);
        return h.final();
    }

    pub fn eql(_: @This(), a: Identity, b: Identity) bool {
        return std.mem.eql(u8, a.context, b.context) and
            std.mem.eql(u8, a.keystrokes, b.keystrokes);
    }
};

/// Arena-backed accumulator; entries and identities are internal.
pub const Merge = struct {
    indices: std.HashMapUnmanaged(Identity, usize, IdentityContext, 80) = .empty,
    entries: std.ArrayList(Binding) = .empty,
    source: @FieldType(Binding, "source") = .user,

    /// Applies sections in source order; an `unbind` map precedes its section's `bindings` map.
    pub fn apply(self: *Merge, arena: Allocator, root: Value) Error!void {
        if (root != .array) return error.InvalidKeymap;
        for (root.array.items) |section| {
            if (section != .object) return error.InvalidKeymap;
            const context: []const u8 = if (json.field(section, "context")) |v| blk: {
                if (v != .string) return error.InvalidKeymap;
                break :blk std.mem.trim(u8, v.string, whitespace);
            } else "";
            const equivalent = if (json.field(section, "use_key_equivalents")) |v| blk: {
                if (v != .bool) return error.InvalidKeymap;
                break :blk v.bool;
            } else false;
            if (json.field(section, "unbind")) |map| {
                try self.applyMap(arena, context, equivalent, map, true);
            }
            if (json.field(section, "bindings")) |map| {
                try self.applyMap(arena, context, equivalent, map, false);
            }
        }
    }

    fn applyMap(
        self: *Merge,
        arena: Allocator,
        context: []const u8,
        equivalent: bool,
        map: Value,
        unbinding: bool,
    ) Error!void {
        if (map == .null) return;
        if (map != .object) return error.InvalidKeymap;
        var it = map.object.iterator();
        while (it.next()) |entry| {
            const keys = try normalizeKeys(arena, entry.key_ptr.*);
            const key: Identity = .{ .context = context, .keystrokes = keys };
            const action = try parseAction(entry.value_ptr.*);
            const no_action = if (action) |a| eql(u8, a.name, "autocode::NoAction") else true;
            const targeted = if (action) |a| eql(u8, a.name, "autocode::Unbind") else false;
            if (unbinding or no_action or targeted) {
                if (unbinding and (no_action or targeted)) return error.InvalidKeymap;
                const target = if (unbinding) action.?.name else if (targeted) blk: {
                    const input = action.?.input orelse return error.InvalidKeymap;
                    if (input != .string or input.string.len == 0) return error.InvalidKeymap;
                    break :blk input.string;
                } else null;
                if (self.indices.get(key)) |index| {
                    const previous = self.entries.items[index].action.name;
                    if (target == null or eql(u8, target.?, previous)) _ = self.indices.remove(key);
                }
            } else {
                try self.indices.put(arena, key, self.entries.items.len);
                try self.entries.append(arena, .{
                    .context = context,
                    .keystrokes = keys,
                    .action = action.?,
                    .use_key_equivalents = equivalent,
                    .source = self.source,
                });
            }
        }
    }

    /// Compacts in last-definition order. No further merges are allowed after finishing.
    pub fn finish(self: *Merge) []const Binding {
        var len: usize = 0;
        for (self.entries.items, 0..) |entry, index| {
            const key: Identity = .{ .context = entry.context, .keystrokes = entry.keystrokes };
            if (self.indices.get(key) != index) continue;
            self.entries.items[len] = entry;
            len += 1;
        }
        self.entries.items.len = len;
        return self.entries.items;
    }
};

fn parseAction(value: Value) Error!?Action {
    if (value == .null) return null;
    const action: Action = switch (value) {
        .string => .{ .name = value.string },
        .array => blk: {
            const items = value.array.items;
            if (items.len != 2 or items[0] != .string) return error.InvalidKeymap;
            break :blk .{ .name = items[0].string, .input = items[1] };
        },
        else => return error.InvalidKeymap,
    };
    if (std.mem.trim(u8, action.name, whitespace).len == 0) return error.InvalidKeymap;
    return action;
}

fn normalizeKeys(arena: Allocator, text: []const u8) Error![]const u8 {
    const trimmed = std.mem.trim(u8, text, whitespace);
    if (trimmed.len == 0) return error.InvalidKeymap;
    var parts = std.mem.tokenizeAny(u8, trimmed, whitespace);
    var len: usize = parts.next().?.len;
    while (parts.next()) |part| len += 1 + part.len;
    if (len == trimmed.len and std.mem.indexOfAny(u8, trimmed, "\t\r\n") == null) return trimmed;

    const result = try arena.alloc(u8, len);
    parts.reset();
    var end: usize = 0;
    while (parts.next()) |part| {
        if (end != 0) {
            result[end] = ' ';
            end += 1;
        }
        @memcpy(result[end..][0..part.len], part);
        end += part.len;
    }
    return result;
}
