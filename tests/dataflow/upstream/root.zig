//! dotnet/runtime v8.0.0 Dataflow ports. See LICENSE.TXT for upstream attribution.
comptime {
    _ = @import("batch/root.zig");
    _ = @import("execute/root.zig");
    _ = @import("many/root.zig");
    _ = @import("storage/root.zig");
    _ = @import("network/root.zig");
    _ = @import("links/root.zig");
    _ = @import("extensions/receive.zig");
    _ = @import("extensions/stream.zig");
    _ = @import("extensions/choose.zig");
    _ = @import("extensions/composition.zig");
    _ = @import("extensions/observers.zig");
    _ = @import("options.zig");
    _ = @import("names.zig");
    _ = @import("negotiation.zig");
    _ = @import("delegates.zig");
}
