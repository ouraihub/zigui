// Adapted from Stateless 5.21.0 tests (Apache-2.0); see ../LICENSE.
comptime {
    _ = @import("common.zig");
    _ = @import("trigger_behaviour.zig");
    _ = @import("trigger_behaviour_async.zig");
    _ = @import("async_behaviour.zig");
    _ = @import("async_trigger_behaviour_async.zig");
}
