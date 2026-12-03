//! Host-facing configuration and action payloads for the provider workbench.
const std = @import("std");
const catalog = @import("catalog.zig");
const picker = @import("model_picker.zig");
const model_editor = @import("root.zig");
const route_editor = model_editor.route;

pub const Preset = struct { name: []const u8, url: []const u8, protocol: usize };

pub const Options = struct {
    protocols: []const []const u8 = &.{},
    presets: []const Preset = &.{},
    can_import_avatar: bool = false,
    preview_url: @FieldType(route_editor.Props, "validate_url") = noPreview,
    candidate_purpose: *const fn ([]const u8) model_editor.Purpose = catalog.defaultPurpose,
    candidate_group: *const fn ([]const u8) []const u8 = catalog.defaultGroup,
    max_lines: usize = 64,
    max_keys: usize = 64,
    allow_remove_last_line: bool = false,
    key_strategy: ?enum { round_robin } = null,

    fn noPreview(_: std.mem.Allocator, _: []const u8, _: usize) ?[]const u8 {
        return null;
    }
};

pub const Item = struct { id: u32, index: usize };
pub const KeyTarget = struct { id: u32, key_id: u32 };
pub const Action = union(enum) {
    create: struct { name: []const u8, url: []const u8, protocol: usize = 0, key: ?[]const u8 = null, avatar: ?[]const u8 = null },
    pick_provider_avatar: u64,
    rename: struct { id: u32, name: []const u8 },
    delete: u32,
    enable: struct { id: u32, enabled: bool },
    save_key: struct { id: u32, key_id: ?u32 = null, label: []const u8 = "", key: ?[]const u8 },
    test_key: struct { id: u32, index: usize, key: []const u8 },
    remove_key: struct { id: u32, key_id: u32 },
    enable_key: struct { id: u32, key_id: u32, enabled: bool },
    copy_key: KeyTarget,
    reveal_key: struct { target: KeyTarget, requested_at: u64 },
    save_line: struct { id: u32, index: ?usize, name: []const u8, url: []const u8, protocol: usize },
    edit_line: struct { id: u32, index: usize, url: []const u8 },
    remove_line: Item,
    detect: Item,
    sync: Item,
    cancel_probe,
    save_model: struct { id: u32, model_id: []const u8, settings: model_editor.Settings, create: bool },
    copy_model_id: []const u8,
    remove_model: struct { id: u32, model: []const u8 },
    remove_model_group: struct { id: u32, group: []const u8 },
    pick_models: struct { id: u32, intent: picker.Intent },
    copy_endpoint: Item,
    key_site: u32,
};

pub const Status = enum {
    idle,
    saved,
    detected,
    synced,
    invalid_url,
    request_failed,
    tls_failed,
    storage_failed,
    key_failed,
    duplicate,
    invalid_input,
    canceled,
    key_origin_changed,
    key_limit,
    key_missing,
    key_copied,
    endpoint_copied,
    clipboard_failed,
    model_id_copied,
    model_id_copy_failed,
    model_limit,
    catalog_changed,
    invalid_model_settings,
    invalid_line_name,
    last_line,
    avatar_failed,
};

/// Borrowed action/status slots shared by subviews during a draw. Check blocked
/// at the control, since an earlier control may have just emitted an action.
pub const Frame = struct {
    options: *const Options,
    action: *?Action,
    status: *Status,
    busy: bool,

    pub fn blocked(self: Frame) bool {
        return self.busy or self.action.* != null;
    }
};
