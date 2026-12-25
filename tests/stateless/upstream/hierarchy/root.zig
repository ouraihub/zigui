// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
comptime {
    _ = @import("state_representation.zig");
    _ = @import("initial_transition.zig");
    _ = @import("transition.zig");
    _ = @import("async_transition.zig");
}
