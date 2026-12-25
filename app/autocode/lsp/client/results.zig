//! UI-thread owner of result arenas, projected diagnostics and navigation buffers.
const std = @import("std");
const settings = @import("autocode_settings");
const View = @import("autocode_language_contract").State;
const protocol = @import("../protocol/protocol.zig");
const uri = @import("../protocol/uri.zig");
const lsp = @import("../session/session.zig");

/// Targets borrow the controller's navigation buffer and the caller's path storage.
pub const Navigation = struct {
    targets: []const Target,
    references: bool,
    pub const Target = struct { path: []const u8, point: View.Position };
};

/// Slices published to the view remain valid until cleared or replaced here.
pub const Results = struct {
    diagnostics: ?lsp.Update.Diagnostics = null,
    assistance: ?lsp.Update.Assistance = null,
    background: [View.document_count + 1]?lsp.Update.Assistance = @splat(null),
    navigation: [protocol.max_locations]Navigation.Target = undefined,
    unnecessary: [protocol.max_diagnostics]View.Range = undefined,
    diagnostic_lines: [protocol.max_diagnostics]View.Diagnostic = undefined,
    diagnostic_serial: u64 = 0,
    diagnostic_policy: DiagnosticPolicy = .{},

    /// Clears all slices borrowed by the editor and releases their arenas.
    pub fn clear(self: *Results, view: *View) void {
        self.clearDiagnostics(view);
        self.clearEditorResults(view);
    }

    fn clearDiagnostics(self: *Results, view: *View) void {
        view.diagnostics = "";
        view.unnecessary = &.{};
        view.diagnostic_lines = &.{};
        view.diagnostic_publication = null;
        if (self.diagnostics) |*d| d.arena.deinit();
        self.diagnostics = null;
    }

    const DiagnosticPolicy = struct {
        max_severity: settings.editor.DiagnosticSeverity = .all,
        include_warnings: bool = true,

        fn allows(self: DiagnosticPolicy, severity: @FieldType(View.Diagnostic, "severity")) bool {
            if (severity == .warning and !self.include_warnings) return false;
            const minimum: @FieldType(View.Diagnostic, "severity") = switch (self.max_severity) {
                .off => return false,
                .@"error" => .@"error",
                .warning => .warning,
                .info => .information,
                .hint => .hint,
                .all => .unknown,
            };
            return @backingInt(severity) >= @backingInt(minimum);
        }
    };

    fn projectDiagnostics(self: *Results, view: *View, items: []const protocol.Diagnostic) void {
        var count: usize = 0;
        var unnecessary_count: usize = 0;
        view.diagnostics = "";
        for (items) |item| {
            const severity: @FieldType(View.Diagnostic, "severity") = switch (item.severity) {
                .@"error" => .@"error",
                .warning => .warning,
                .information => .information,
                .hint => .hint,
                .unknown => .unknown,
            };
            if (!self.diagnostic_policy.allows(severity)) continue;
            if (view.diagnostics.len == 0) view.diagnostics = item.message;
            const end = std.mem.indexOfAny(u8, item.message, "\r\n") orelse item.message.len;
            const first_line = item.message[0..end];
            self.diagnostic_lines[count] = .{
                .line = item.range.start.line,
                .severity = severity,
                .message = protocol.textPrefix(first_line, 192),
            };
            count += 1;
            if (!item.unnecessary) continue;
            self.unnecessary[unnecessary_count] = .{
                .start = .{
                    .line = item.range.start.line,
                    .character = item.range.start.character,
                },
                .end = .{ .line = item.range.end.line, .character = item.range.end.character },
            };
            unnecessary_count += 1;
        }
        const lines = self.diagnostic_lines[0..count];
        std.mem.sort(View.Diagnostic, lines, {}, struct {
            fn less(_: void, a: View.Diagnostic, b: View.Diagnostic) bool {
                return a.line < b.line or
                    (a.line == b.line and @backingInt(a.severity) > @backingInt(b.severity));
            }
        }.less);
        view.diagnostic_lines = lines;
        view.unnecessary = self.unnecessary[0..unnecessary_count];
    }

    fn clearEditorResults(self: *Results, view: *View) void {
        self.clearAssistance(view);
        for (&self.background) |*slot| {
            if (slot.*) |*event| event.arena.deinit();
            slot.* = null;
        }
        view.document_results = @splat(null);
        view.format_result = null;
    }

    fn clearAssistance(self: *Results, view: *View) void {
        view.assist_result = null;
        if (self.assistance) |*event| event.arena.deinit();
        self.assistance = null;
    }

    /// Deliver an empty result when submitting the request failed.
    pub fn assistFailed(self: *Results, view: *View, request: View.AssistRequest) void {
        const result: View.AssistResult = .{ .request = request };
        if (View.documentIndex(request.kind)) |index| {
            view.document_results[index] = result;
        } else if (request.kind == .format) {
            view.format_result = result;
        } else {
            self.clearAssistance(view);
            view.assist_result = result;
        }
    }

    /// Move only fresh results from the update. Unconsumed arenas stay with the caller.
    pub fn publish(
        self: *Results,
        view: *View,
        update: *lsp.Update,
        synced: ?u64,
        revision: ?u64,
        max_severity: settings.editor.DiagnosticSeverity,
        include_warnings: bool,
    ) void {
        const policy: DiagnosticPolicy = .{
            .max_severity = max_severity,
            .include_warnings = include_warnings,
        };
        const policy_changed = !std.meta.eql(self.diagnostic_policy, policy);
        self.diagnostic_policy = policy;
        if (update.diagnostics != null and update.diagnostics.?.generation == synced) {
            const event = update.diagnostics.?;
            self.clearDiagnostics(view);
            self.diagnostics = event;
            update.diagnostics = null;
            self.diagnostic_serial +%= 1;
            view.diagnostic_publication = .{
                .serial = self.diagnostic_serial,
                .revision = revision,
            };
            self.projectDiagnostics(view, event.items);
        } else if (policy_changed) {
            if (self.diagnostics) |event| self.projectDiagnostics(view, event.items);
        }
        if (update.assistance) |event| if (event.generation == synced and
            event.result.request.revision == revision)
        {
            self.clearAssistance(view);
            self.assistance = event;
            update.assistance = null;
            view.assist_result = event.result;
        };
        const background = update.background[0..self.background.len];
        for (background, &self.background, 0..) |*incoming, *slot, index| {
            const event = incoming.* orelse continue;
            if (event.generation != synced or event.result.request.revision != revision) continue;
            if (slot.*) |*previous| previous.arena.deinit();
            slot.* = event;
            incoming.* = null;
            if (index < view.document_results.len) {
                view.document_results[index] = event.result;
            } else {
                view.format_result = event.result;
            }
        }
    }

    /// Copy distinct workspace-relative destinations before the update is released.
    pub fn navigate(
        self: *Results,
        view: *View,
        event: lsp.Update.Definition,
        root: []const u8,
        storage: []u8,
    ) ?Navigation {
        var scratch: [protocol.max_uri_bytes]u8 = undefined;
        var used: usize = 0;
        var count: usize = 0;
        for (event.locations) |location| {
            const path = uri.relative(root, location.uri, &scratch) orelse continue;
            if (path.len > storage.len - used) continue;
            const point: View.Position = .{
                .line = location.position.line,
                .character = location.position.character,
            };
            for (self.navigation[0..count]) |old| {
                if (std.meta.eql(old.point, point) and
                    std.os.windows.eqlIgnoreCaseWtf8(old.path, path)) break;
            } else {
                @memcpy(storage[used..][0..path.len], path);
                self.navigation[count] = .{ .path = storage[used..][0..path.len], .point = point };
                used += path.len;
                count += 1;
            }
        }
        if (count == 0) {
            view.notice = if (event.locations.len > 0) .outside else .no_definition;
            return null;
        }
        return .{ .targets = self.navigation[0..count], .references = event.references };
    }
};

test "diagnostic presentation filters severity, warnings and unnecessary ranges" {
    var controller: Results = .{};
    var view: View = .{};
    const point: protocol.Position = .{ .line = 1, .character = 0 };
    const items = [_]protocol.Diagnostic{
        .{
            .range = .{ .start = point, .end = point },
            .severity = .warning,
            .message = "warning",
            .unnecessary = true,
        },
        .{
            .range = .{ .start = point, .end = point },
            .severity = .@"error",
            .message = "error\r\nmore details",
        },
        .{
            .range = .{ .start = point, .end = point },
            .severity = .information,
            .message = "info",
        },
    };
    controller.projectDiagnostics(&view, &items);
    try std.testing.expectEqualStrings("warning", view.diagnostics);
    try std.testing.expectEqualStrings("error", view.diagnostic_lines[0].message);
    try std.testing.expectEqual(@as(usize, 1), view.unnecessary.len);
    controller.diagnostic_policy = .{ .max_severity = .warning, .include_warnings = false };
    controller.projectDiagnostics(&view, &items);
    try std.testing.expectEqualStrings("error\r\nmore details", view.diagnostics);
    try std.testing.expectEqual(@as(usize, 1), view.diagnostic_lines.len);
    try std.testing.expectEqual(@as(usize, 0), view.unnecessary.len);
    controller.diagnostic_policy.max_severity = .off;
    controller.projectDiagnostics(&view, &items);
    try std.testing.expectEqual(@as(usize, 0), view.diagnostic_lines.len);
}
