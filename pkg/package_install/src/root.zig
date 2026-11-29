//! Headless installation and confirmed removal for named CLI packages.
pub const Spec = @import("spec.zig").Spec;
pub const Runner = @import("spec.zig").Runner;
pub const managed = @import("managed.zig");
pub const global = @import("global.zig");

test {
    _ = managed;
    _ = global;
    _ = @import("spec.zig");
}
