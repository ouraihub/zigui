//! JSONC icon theme selection. Names borrow the configuration snapshot.
const std = @import("std");
const contract = @import("autocode_settings_contract");
const json = @import("../config/json.zig");
const Appearance = contract.Appearance;
const Settings = contract.AppearanceSettings;
const Error = error{InvalidSettings};

pub const IconThemeSetting = struct {
    mode: Settings.Mode = .system,
    light: ?[]const u8 = null,
    dark: ?[]const u8 = null,
    fixed: bool = false,

    pub fn describe(self: IconThemeSetting) Settings.ThemeSelection {
        return .{
            .variant = if (self.fixed) .fixed else .dynamic,
            .mode = self.mode,
            .light = self.light,
            .dark = self.dark,
            .fixed = if (self.fixed) self.light else null,
        };
    }

    pub fn apply(self: *IconThemeSetting, root: std.json.Value) Error!void {
        const v = json.field(root, "icon_theme") orelse return;
        switch (v) {
            .null => self.* = .{ .fixed = true },
            .string => |name| self.* = .{ .light = name, .dark = name, .fixed = true },
            .object => {
                if (self.fixed) self.* = .{};
                if (json.field(v, "mode")) |m| {
                    if (m != .string) return error.InvalidSettings;
                    self.mode = std.meta.stringToEnum(Settings.Mode, m.string) orelse
                        return error.InvalidSettings;
                }
                if (json.field(v, "light")) |l| self.light = try iconName(l);
                if (json.field(v, "dark")) |d| self.dark = try iconName(d);
            },
            else => return error.InvalidSettings,
        }
    }

    fn iconName(value: std.json.Value) Error!?[]const u8 {
        return switch (value) {
            .null => null,
            .string => |name| name,
            else => error.InvalidSettings,
        };
    }

    pub fn effectiveAppearance(self: IconThemeSetting, system: Appearance) Appearance {
        return switch (self.mode) {
            .system => system,
            .light => .light,
            .dark => .dark,
        };
    }

    pub fn pick(self: IconThemeSetting, system: Appearance) ?[]const u8 {
        return if (self.effectiveAppearance(system) == .dark) self.dark else self.light;
    }
};
