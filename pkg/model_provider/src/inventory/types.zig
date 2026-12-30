//! Inventory data and mutation requests shared by the provider modules.
const std = @import("std");
const model_type = @import("model_type.zig");
const Purpose = model_type.Purpose;

pub const max_providers = 64;
pub const max_keys = 16;
pub const max_line_name_bytes = 128;

const Protocol = @import("protocol.zig").Protocol;
pub const Preset = struct {
    id: u32,
    slug: []const u8,
    name: []const u8,
    base_url: []const u8,
    api_key_url: []const u8,
    protocol: Protocol = .openai_chat,
};

// Mirror crates/model_provider/src/presets.rs. Keep these identities stable after renames.
pub const presets = [_]Preset{
    .{ .id = 1, .slug = "qiniu", .name = "七牛云", .base_url = "https://api.qnaigc.com", .api_key_url = "https://s.qiniu.com/BfyeU3" },
    .{ .id = 2, .slug = "siliconflow", .name = "硅基流动", .base_url = "https://api.siliconflow.cn/v1", .api_key_url = "https://cloud.siliconflow.cn/i/ieP7r6Bx" },
    .{ .id = 3, .slug = "fenno", .name = "Fenno", .base_url = "https://api.fenno.ai/v1", .api_key_url = "https://api.fenno.ai/s/vWbM" },
};

pub fn preset(id: u32) ?Preset {
    for (presets) |item| if (item.id == id) return item;
    return null;
}

pub const Key = struct {
    id: u32,
    /// Empty when the user has not assigned a label.
    label: []const u8,
    enabled: bool,
    /// Current-user DPAPI ciphertext (base64), never a plaintext key.
    ciphertext: []const u8,
};

pub const ModelEdit = struct { id: []const u8, purpose: Purpose };

pub const ModelSettings = struct {
    name: []const u8 = "",
    group: []const u8 = "",
    purpose: Purpose = .chat,
    vision: bool = false,
    reasoning: bool = false,
    tools: bool = false,
    /// Bits 0–6: off, minimal, low, medium, high, xhigh, max.
    efforts: u8 = 0,

    fn normalized(self: ModelSettings) ModelSettings {
        if (self.purpose == .chat) return self;
        var result = self;
        result.reasoning = false;
        result.tools = false;
        result.efforts = 0;
        return result;
    }
};

pub const ModelMetadata = struct {
    purpose: Purpose,
    synced: bool = false,
    name: []const u8 = "",
    group: []const u8 = "",
    vision: bool = false,
    reasoning: bool = false,
    tools: bool = false,
    efforts: u8 = 0,

    pub fn fromSettings(input: ModelSettings, synced: bool) ModelMetadata {
        const s = input.normalized();
        return .{
            .purpose = s.purpose,
            .synced = synced,
            .name = s.name,
            .group = s.group,
            .vision = s.vision,
            .reasoning = s.reasoning,
            .tools = s.tools,
            .efforts = s.efforts,
        };
    }

    /// Return the stored settings as-is so validation can catch invalid values.
    pub fn settings(self: ModelMetadata) ModelSettings {
        return .{
            .purpose = self.purpose,
            .name = self.name,
            .group = self.group,
            .vision = self.vision,
            .reasoning = self.reasoning,
            .tools = self.tools,
            .efforts = self.efforts,
        };
    }
};

const ModelMetadataMap = std.json.ArrayHashMap(ModelMetadata);

pub const Provider = struct {
    id: u32,
    name: []const u8,
    /// Built-in identifier or `png:` followed by standard base64 PNG bytes.
    avatar: ?[]const u8 = null,
    enabled: bool = false,
    /// Base URLs in user-defined order. The first line is the default.
    lines: []const []const u8,
    models: []const []const u8 = &.{},
    keys: []const Key = &.{},
    /// Sparse display names keyed by the exact stored base URL.
    line_names: ?std.json.ArrayHashMap([]const u8) = null,
    /// Sparse non-Chat protocols keyed by the exact stored base URL.
    line_protocols: ?std.json.ArrayHashMap(Protocol) = null,
    /// Sparse metadata keyed by model ID. Legacy and unconfigured manual rows need no entry.
    model_metadata: ?ModelMetadataMap = null,

    pub fn lineName(self: Provider, index: usize) []const u8 {
        if (index >= self.lines.len) return "";
        const names = self.line_names orelse return "";
        return names.map.get(self.lines[index]) orelse "";
    }

    pub fn lineProtocol(self: Provider, index: usize) Protocol {
        if (index >= self.lines.len) return .openai_chat;
        const protocols = self.line_protocols orelse return .openai_chat;
        return protocols.map.get(self.lines[index]) orelse .openai_chat;
    }

    fn savedModel(self: Provider, id: []const u8) ?ModelMetadata {
        const metadata = self.model_metadata orelse return null;
        return metadata.map.get(id);
    }

    pub fn modelPurpose(self: Provider, id: []const u8) Purpose {
        return if (self.savedModel(id)) |saved| saved.purpose else model_type.infer(id);
    }

    pub fn modelSettings(self: Provider, id: []const u8) ModelSettings {
        return if (self.savedModel(id)) |saved| saved.settings().normalized() else .{ .purpose = model_type.infer(id) };
    }

    pub fn modelGroupName(self: Provider, id: []const u8) []const u8 {
        if (self.savedModel(id)) |saved| {
            if (saved.group.len != 0) return saved.group;
        }
        return model_type.group(id);
    }

    pub fn isSyncedModel(self: Provider, id: []const u8) bool {
        return if (self.savedModel(id)) |saved| saved.synced else false;
    }

    pub fn firstChatModel(self: Provider) ?[]const u8 {
        for (self.models) |id| if (self.modelPurpose(id) == .chat) return id;
        return null;
    }

    pub fn enabledKeyCount(self: Provider) usize {
        var count: usize = 0;
        for (self.keys) |key| {
            if (key.enabled) count += 1;
        }
        return count;
    }

    /// Select from enabled keys in stored order, wrapping at the end.
    pub fn enabledKey(self: Provider, ordinal: usize) ?Key {
        const count = self.enabledKeyCount();
        if (count == 0) return null;
        var remaining = ordinal % count;
        for (self.keys) |key| {
            if (!key.enabled) continue;
            if (remaining == 0) return key;
            remaining -= 1;
        }
        unreachable;
    }
};

pub const Draft = struct {
    name: []const u8,
    lines: []const []const u8,
    models: []const []const u8 = &.{},
    enabled: bool = false,
    /// Protocol for the initial route, if any.
    protocol: Protocol = .openai_chat,
    /// Optional initial key, already sealed with the provider vault.
    ciphertext: ?[]const u8 = null,
    avatar: ?[]const u8 = null,
};

pub const Mutation = union(enum) {
    add: Draft,
    /// Replaces only name and lines. Retained URLs keep their display names and protocols.
    edit: struct { id: u32, draft: Draft },
    /// Null index appends a line. Null name preserves the current name; empty clears it.
    /// Null protocol preserves an existing protocol or defaults a new line to Chat.
    save_line: struct { id: u32, index: ?usize, name: ?[]const u8 = null, url: []const u8, protocol: ?Protocol = null },
    /// Remove exactly this line, unless it is the provider's only line.
    remove_line: struct { id: u32, index: usize },
    remove: u32,
    set_enabled: struct { id: u32, enabled: bool },
    /// Null key_id adds an enabled key; null ciphertext edits only an existing label.
    /// Use `seal` to obtain ciphertext for additions and replacements.
    save_key: struct { id: u32, key_id: ?u32, label: []const u8, ciphertext: ?[]const u8 },
    remove_key: struct { id: u32, key_id: u32 },
    enable_key: struct { id: u32, key_id: u32, enabled: bool },
    /// Replace the ordered list; retained rows keep their metadata, new rows are manual.
    set_models: struct { id: u32, models: []const []const u8 },
    /// Add new rows, or remove only synced rows among the explicitly listed IDs.
    sync_models: struct { id: u32, models: []const ModelEdit, add: bool },
    /// Remove listed rows regardless of provenance.
    remove_models: struct { id: u32, models: []const []const u8 },
    model_purpose: struct { id: u32, model: ModelEdit },
    /// Create appends a new manual row; edit requires an existing row and preserves its provenance.
    model_settings: struct { id: u32, model_id: []const u8, settings: ModelSettings, create: bool },
};

// Internal v2 record. Its field names and defaults are part of the on-disk schema.
pub const Store = struct {
    version: u32,
    revision: u64,
    // Never recycle IDs: a stale event must not accidentally address a new provider.
    next_id: u32,
    // Keep key IDs stable and never recycle them, even after removing a provider.
    next_key_id: u32,
    providers: []const Provider,
};

/// Owns its arena. The caller must deinit; values are valid until then.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    providers: []const Provider,
    revision: u64,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
