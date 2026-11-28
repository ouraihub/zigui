//! UTF-8 text storage primitives used by the editor and UI.
pub const SumTree = @import("sum_tree.zig").SumTree;
pub const Dimension = @import("sum_tree.zig").Dimension;
pub const Bias = @import("sum_tree.zig").Bias;
pub const Rope = @import("rope.zig").Rope;
pub const RopeSummary = @import("rope.zig").Summary;
pub const Point = @import("rope.zig").Point;
pub const Buffer = @import("buffer.zig").Buffer;
pub const Anchor = @import("buffer.zig").Anchor;
pub const Range = @import("buffer.zig").Range;

test {
    _ = @import("sum_tree.zig");
    _ = @import("rope.zig");
    _ = @import("buffer.zig");
}
