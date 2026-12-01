//! Shared private-path policy for local workspace tools.
const std = @import("std");
const settings = @import("autocode_settings_contract");
const project = @import("autocode_project");

pub fn private(general: settings.General, path: []const u8) bool {
    return project.privatePath(general.private_files, path);
}

test "workspace checks use configured private patterns" {
    const t = std.testing;
    try t.expect(private(.{}, "dir/secrets.yml"));
    try t.expect(!private(.{}, "dir/public.txt"));
}
