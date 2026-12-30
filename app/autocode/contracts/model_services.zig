//! Model-service commands and read models. No UI or persistence types cross this boundary.
const std = @import("std");

pub const Target = struct { id: u32, index: usize };
pub const KeyTarget = struct { id: u32, key_id: u32 };
pub const Protocol = enum { openai_chat, openai_responses, anthropic_messages };
pub const Purpose = enum { chat, image, video, tts, stt, embedding, rerank, unknown };
pub const ModelSettings = struct {
    name: []const u8 = "",
    group: []const u8 = "",
    purpose: Purpose = .chat,
    vision: bool = false,
    reasoning: bool = false,
    tools: bool = false,
    efforts: u8 = 0,
};
pub const Model = struct { id: []const u8, settings: ModelSettings, synced: bool };
pub const ModelEdit = struct { id: []const u8, purpose: Purpose };
pub const Key = struct { id: u32, label: []const u8, enabled: bool };
pub const Provider = struct {
    id: u32,
    name: []const u8,
    /// Built-in identifier or `png:` followed by standard base64 PNG bytes.
    avatar: ?[]const u8 = null,
    enabled: bool,
    preferred: bool,
    can_delete: bool,
    has_key_site: bool,
    lines: []const []const u8,
    line_names: []const []const u8,
    line_protocols: []const Protocol,
    models: []const Model,
    keys: []const Key,
    available: bool,
};

/// Existing route indices are meaningful only against the revision supplied with a command.
pub const Command = union(enum) {
    create: struct {
        name: []const u8,
        url: []const u8 = "",
        protocol: Protocol = .openai_chat,
        /// Plaintext input consumed by the service; only its sealed form is stored.
        key: ?[]const u8 = null,
        avatar: ?[]const u8 = null,
    },
    rename: struct { id: u32, name: []const u8 },
    delete: u32,
    enable: struct { id: u32, enabled: bool },
    save_key: struct { id: u32, key_id: ?u32 = null, label: []const u8 = "", key: ?[]const u8 },
    test_key: struct { id: u32, index: usize, key: []const u8 },
    remove_key: KeyTarget,
    enable_key: struct { id: u32, key_id: u32, enabled: bool },
    save_line: struct { id: u32, index: ?usize, name: ?[]const u8 = null, url: []const u8, protocol: ?Protocol = null },
    remove_line: Target,
    detect: Target,
    sync: Target,
    cancel_probe,
    save_model: struct { id: u32, model_id: []const u8, settings: ModelSettings, create: bool },
    remove_model: struct { id: u32, model: []const u8 },
    remove_model_group: struct { id: u32, group: []const u8 },
    pick_models: struct { target: Target, selection: Selection },
};
pub const Selection = union(enum) {
    toggle: struct { model: ModelEdit, add: bool },
    bulk: struct { models: []const ModelEdit, add: bool },
    purpose: ModelEdit,
};
pub const Outcome = union(enum) { saved: ?u32, probing, synced, canceled, unchanged };
pub const KeyCheck = struct {
    id: u32,
    result: union(enum) { success: usize, unauthorized, tls_failed, timeout, failed },
};
pub const ProbeResult = struct {
    target: Target,
    revision: u64,
    result: union(enum) { detected: []const KeyCheck, candidates: []const []const u8, tls_failed, request_failed },
};

/// Only explicit credential reads return plaintext. The caller must deinit it.
pub const Secret = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    pub fn deinit(self: *Secret) void {
        const volatile_bytes: [*]volatile u8 = self.bytes.ptr;
        for (0..self.bytes.len) |i| volatile_bytes[i] = 0;
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Backend-to-launcher projection only; `key` is sealed, not part of a view snapshot.
pub const LaunchSource = struct {
    id: u32,
    name: []const u8,
    url: []const u8,
    model: []const u8,
    key: []const u8,
    protocol: Protocol,
    reasoning: bool,
    tools: bool,
    efforts: u8,
};
