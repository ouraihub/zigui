//! One outbound request owns its trace until moved to a queue slot or completed.
const std = @import("std");
const base = @import("zigui_base");
const rpc = @import("../protocol/protocol.zig");
const State = @import("autocode_language_contract").State;

/// Writer-thread transport. Both buffers are borrowed for the duration of each write.
pub const Writer = struct { pipe: *std.Io.Writer, scratch: []u8 };

/// Immutable target plus the wire ID assigned when the session accepts the request.
pub const Request = struct {
    generation: u64,
    id: i64,
    target: Target,
    span: ?base.log.Span = null,

    /// Records a phase without closing the trace.
    pub fn event(self: Request, comptime name: []const u8) void {
        if (self.span) |span| span.event(.debug, name, .{ .kind = self.target.kind() });
    }

    /// Ends the request exactly once, including cancellation or transport failure.
    pub fn finish(self: *Request, outcome: base.log.Outcome) void {
        if (self.span) |*span|
            span.finish("app.lsp.request.finished", outcome, .{ .kind = self.target.kind() });
        self.span = null;
    }

    /// Ends and clears a pending or outstanding request, if any.
    pub fn finishSlot(slot: *?Request, outcome: base.log.Outcome) void {
        if (slot.*) |*req| req.finish(outcome);
        slot.* = null;
    }

    /// Definition and references share a slot; assistance uses kind-specific routing.
    pub const Target = union(enum) {
        definition: struct { point: rpc.Position, references: bool = false },
        assistance: State.AssistRequest,

        const Kind = enum {
            definition,
            references,
            hover,
            signature,
            completion,
            hints,
            lenses,
            colors,
            format,
            actions,
            highlights,
            linked,
            folds,
            symbols,
            semantic,
            pull,
        };

        fn kind(self: Target) Kind {
            return switch (self) {
                .definition => |query| if (query.references) .references else .definition,
                .assistance => |request| switch (request.kind) {
                    inline else => |tag| @field(Kind, @tagName(tag)),
                },
            };
        }

        /// The position validated before enqueueing.
        pub fn position(self: Target) rpc.Position {
            return switch (self) {
                .definition => |query| query.point,
                .assistance => |req| .{
                    .line = req.position.line,
                    .character = req.position.character,
                },
            };
        }

        fn method(self: Target) []const u8 {
            return switch (self) {
                .definition => |query| if (query.references)
                    "textDocument/references"
                else
                    "textDocument/definition",
                .assistance => |req| switch (req.kind) {
                    .hover => "textDocument/hover",
                    .signature => "textDocument/signatureHelp",
                    .completion => "textDocument/completion",
                    .hints => "textDocument/inlayHint",
                    .lenses => "textDocument/codeLens",
                    .colors => "textDocument/documentColor",
                    .format => if (req.end == null)
                        "textDocument/formatting"
                    else
                        "textDocument/rangeFormatting",
                    .actions => "textDocument/codeAction",
                    .highlights => "textDocument/documentHighlight",
                    .linked => "textDocument/linkedEditingRange",
                    .folds => "textDocument/foldingRange",
                    .symbols => "textDocument/documentSymbol",
                    .semantic => "textDocument/semanticTokens/full",
                    .pull => "textDocument/diagnostic",
                },
            };
        }
    };

    /// Writes a dispatched request without touching shared state or consuming its trace.
    pub fn write(req: Request, tx: Writer, uri: []const u8, identifier: ?[]const u8) !void {
        const document = .{ .uri = uri };
        const method = req.target.method();
        if (req.target == .assistance) {
            const query = req.target.assistance;
            const span: State.Range = .{
                .start = query.position,
                .end = query.end orelse query.position,
            };
            const opts = .{ .tabSize = query.tab_size, .insertSpaces = query.insert_spaces };
            switch (query.kind) {
                .hints => return rpc.request(tx.pipe, tx.scratch, req.id, method, .{
                    .textDocument = document,
                    .range = span,
                }),
                .lenses, .colors, .folds, .symbols, .semantic => {},
                .pull => if (identifier) |name| {
                    return rpc.request(tx.pipe, tx.scratch, req.id, method, .{
                        .textDocument = document,
                        .identifier = name,
                    });
                },
                .format => if (query.end != null) {
                    return rpc.request(tx.pipe, tx.scratch, req.id, method, .{
                        .textDocument = document,
                        .range = span,
                        .options = opts,
                    });
                } else return rpc.request(tx.pipe, tx.scratch, req.id, method, .{
                    .textDocument = document,
                    .options = opts,
                }),
                .actions => return rpc.request(tx.pipe, tx.scratch, req.id, method, .{
                    .textDocument = document,
                    .range = span,
                    .context = .{ .diagnostics = [0]rpc.Value{} },
                }),
                else => return rpc.request(tx.pipe, tx.scratch, req.id, method, .{
                    .textDocument = document,
                    .position = req.target.position(),
                }),
            }
            return rpc.request(tx.pipe, tx.scratch, req.id, method, .{ .textDocument = document });
        }
        if (req.target.definition.references)
            return rpc.request(tx.pipe, tx.scratch, req.id, method, .{
                .textDocument = document,
                .position = req.target.position(),
                .context = .{ .includeDeclaration = false },
            });
        try rpc.request(tx.pipe, tx.scratch, req.id, method, .{
            .textDocument = document,
            .position = req.target.position(),
        });
    }
};
