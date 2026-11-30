//! Language-service status and requests exchanged between the controller and UI.
pub const State = struct {
    /// Zero-based position; `character` counts UTF-16 code units.
    pub const Position = struct { line: u32, character: u32 };
    pub const Range = struct { start: Position, end: Position };
    pub const Notice = enum { unavailable, no_definition, outside, failed, changed };
    pub const Diagnostic = struct { line: u32, severity: enum { unknown, hint, information, warning, @"error" } };

    status: enum { hidden, idle, preparing, approval, starting, ready, denied, failed } = .hidden,
    intent: ?enum { prepare, approve, decline, stop } = null,
    definition: ?Position = null,
    notice: ?Notice = null,
    details: []const u8 = "",
    diagnostics: []const u8 = "",
    /// Borrowed from the controller for the current read-only document generation.
    unnecessary: []const Range = &.{},
    diagnostic_lines: []const Diagnostic = &.{},
    target: ?Position = null,
    reveal: ?usize = null,
};
