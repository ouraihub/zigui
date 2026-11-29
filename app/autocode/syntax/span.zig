//! Source offsets and semantic scope, independent of the highlighting engine.
pub const Span = struct { start: u32, end: u32, scope: []const u8 };
