//! EXT06 extension host: package reading, the installed inventory, and safe changes.
//! Does not depend on contribution consumers; they validate candidates through `Check`.
pub const limits = @import("limits.zig");
pub const toml = @import("zigui_toml");
pub const manifest = @import("manifest.zig");
pub const package = @import("package.zig");
pub const language = @import("language.zig");
pub const registry = @import("registry.zig");

pub const Package = package.Package;
pub const Entry = registry.Entry;
pub const Installed = registry.Installed;
pub const Action = registry.Action;
pub const Install = registry.Install;
pub const Check = registry.Check;

test {
    _ = @import("manifest_test.zig");
    _ = @import("registry_test.zig");
}
