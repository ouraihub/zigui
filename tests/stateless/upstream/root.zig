//! Behavioural ports of dotnet-state-machine/stateless v5.21.0 (Apache-2.0, see LICENSE).
//! Each test retains Fixture.Method; InlineData rows append #1, #2, ... in source order.
//! DIFF and CLR annotations distinguish adapted contracts from directly comparable assertions.
comptime {
    _ = @import("events/root.zig");
    _ = @import("machine/root.zig");
    _ = @import("guards/root.zig");
    _ = @import("hierarchy/root.zig");
    _ = @import("async_ops/root.zig");
    _ = @import("dynamic/root.zig");
    _ = @import("metadata/root.zig");
    _ = @import("graphs/root.zig");
}
