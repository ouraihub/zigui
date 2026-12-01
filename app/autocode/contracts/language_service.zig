//! Language-service status and requests exchanged between the controller and UI.
pub const State = struct {
    /// Zero-based position; `character` counts UTF-16 code units.
    pub const Position = struct { line: u32 = 0, character: u32 = 0 };
    pub const Range = struct { start: Position, end: Position };
    pub const Notice = enum { unavailable, no_definition, outside, failed, changed };
    pub const Diagnostic = struct {
        line: u32,
        severity: enum { unknown, hint, information, warning, @"error" },
        message: []const u8 = "",
    };
    pub const DiagnosticPublication = struct { serial: u64, revision: ?u64 };
    pub const AssistKind = enum { hover, signature, completion, hints, lenses, colors, format, actions, highlights, linked, folds, symbols, semantic, pull };
    pub const TokenKind = enum { namespace, type, parameter, variable, property, function, keyword, comment, string, number, operator, other };
    pub const document_count = 8;
    pub const format_slot = document_count;
    pub const pull_slot = document_count + 1;
    pub const background_count = document_count + 2;
    pub const max_document_symbols = 128;
    pub const AssistRequest = struct {
        kind: AssistKind,
        position: Position,
        revision: u64,
        token: u64,
        end: ?Position = null,
        tab_size: u8 = 4,
        insert_spaces: bool = true,
    };
    pub const Annotation = struct {
        range: Range,
        text: []const u8 = "",
        hint: enum { other, type, parameter } = .other,
        color: ?[4]f32 = null,
        semantic: ?TokenKind = null,
        /// Document symbols alone fill this: a bounded preorder tree, with parent
        /// indexes into the same result. `range` above is the jump selection.
        symbol: ?Symbol = null,
    };
    pub const Symbol = struct { parent: ?u8, extent: Range };
    pub const TextEdit = struct { range: Range, text: []const u8 };
    pub const CodeAction = struct { title: []const u8, uri: []const u8, edits: []const TextEdit };
    pub const Completion = struct {
        label: []const u8,
        insert: []const u8,
        detail: []const u8 = "",
        documentation: []const u8 = "",
        kind: ?u8 = null,
    };
    pub const AssistResult = struct {
        request: AssistRequest,
        text: []const u8 = "",
        items: []const Completion = &.{},
        annotations: []const Annotation = &.{},
        edits: ?[]const TextEdit = null,
        actions: []const CodeAction = &.{},
    };

    status: enum { hidden, idle, preparing, approval, starting, ready, denied, failed } = .hidden,
    intent: ?enum { approve, decline } = null,
    definition: ?Position = null,
    assist_request: ?AssistRequest = null,
    /// Borrowed until the next host hook; use only for the matching request and revision.
    assist_result: ?AssistResult = null,
    apply_action: ?struct { request: AssistRequest, index: usize } = null,
    document_requests: [document_count]?AssistRequest = @splat(null),
    document_results: [document_count]?AssistResult = @splat(null),
    format_request: ?AssistRequest = null,
    format_result: ?AssistResult = null,
    notice: ?Notice = null,
    wake_after_ms: ?u32 = null,
    details: []const u8 = "",
    diagnostics: []const u8 = "",
    /// Borrowed from the controller for the current document generation.
    unnecessary: []const Range = &.{},
    diagnostic_lines: []const Diagnostic = &.{},
    /// Changes on each accepted publication; labels must match the editable buffer revision.
    diagnostic_publication: ?DiagnosticPublication = null,
    target: ?Position = null,
    reveal: ?usize = null,

    pub fn documentIndex(kind: AssistKind) ?usize {
        return switch (kind) {
            .hints => 0,
            .lenses => 1,
            .colors => 2,
            .highlights => 3,
            .linked => 4,
            .folds => 5,
            .symbols => 6,
            .semantic => 7,
            else => null,
        };
    }

    pub fn backgroundIndex(kind: AssistKind) ?usize {
        return switch (kind) {
            .format => format_slot,
            .pull => pull_slot,
            else => documentIndex(kind),
        };
    }
};
