//! Autocode completion policy over the reusable text field and suggestion popup.
const std = @import("std");
const ui = @import("zigui_ui");
const i18n = @import("autocode_i18n");
const nav = @import("../../navigation/navigation.zig");
const menu = @import("../../menus/app_menu.zig");
const Entry = @import("autocode_project_contract").Entry;
pub const Sources = struct {
    files: []const Entry = &.{},
    commands: menu.Commands = .{},
    pane_height: ?f32 = null,
    providers: []const @import("zigui_model_services_view").catalog.Provider = &.{},
    picker_blocked: bool = false,
};

pub const State = struct {
    popup: ui.CompletionState = .{},
    query: ?u64 = null,
    dismissed: bool = false,
    reference_requested: bool = false,

    fn reset(self: *State) void {
        self.* = .{};
    }
};

pub const Action = union(enum) { command: menu.Command, stop };
const Command = struct { name: []const u8, action: Action };
const commands = [_]Command{
    .{ .name = "/files", .action = .{ .command = .project_panel } },
    .{ .name = "/settings", .action = .{ .command = .open_settings } },
    .{ .name = "/terminal", .action = .{ .command = .terminal } },
    .{ .name = "/stop", .action = .stop },
};
const limit = 128;
pub const line_height = 1.35;

pub const Result = struct {
    field: ui.TextFieldResponse,
    submitted: bool = false,
    action: ?Action = null,
    failed: bool = false,
};

/// Draws the multiline composer and its candidates in one call. Only edits the draft;
/// slash commands are returned to the shell, and submission is returned to the caller.
pub fn draw(
    c: *ui.Context,
    state: *State,
    draft: *ui.EditBuffer,
    label: []const u8,
    locale: i18n.Locale,
    anchor: ui.Id,
    submit: ui.TextFieldSubmit,
    sources: Sources,
    can_stop: bool,
    max_rows: u16,
) Result {
    const field = ui.textField(c, label, draft, .{
        .key = "conversation-composer",
        .rows = if (draft.text().len == 0) @min(2, max_rows) else 1,
        .max_rows = max_rows,
        .wrap = true,
        .submit = submit,
        .placeholder = locale.text(.agent_composer_hint),
        .inset = true,
        .borderless = true,
        .padding = 0,
        .line_height = line_height,
    });
    if (field.failure != null) return .{ .field = field, .failed = true };
    if (field.composing) return .{ .field = field };
    const selection = field.selection orelse {
        state.reset();
        return .{ .field = field };
    };
    if (state.reference_requested) {
        state.reference_requested = false;
        // Insert after the current word, so accepting a completion cannot replace its suffix.
        const value = draft.text();
        var at = @max(selection.start, selection.end);
        while (at < value.len and !std.ascii.isWhitespace(value[at])) : (at += 1) {}
        const marker = if (at == 0 or separator(draft.text()[at - 1])) "@" else " @";
        ui.replaceCompletion(c, field, draft, .{ .start = at, .end = at }, marker) catch
            return .{ .field = field, .failed = true };
        return .{ .field = field };
    }
    const word = if (selection.start == selection.end) tokenAt(draft.text(), selection.end) else null;
    const token = word orelse {
        state.reset();
        return .{ .field = field, .submitted = field.submitted };
    };
    const hash = fingerprint(draft.text(), token, selection.end);
    if (state.query != hash) state.* = .{ .query = hash };
    if (field.completion == .dismiss) state.dismissed = true;
    if (state.dismissed) return .{ .field = field, .submitted = field.submitted };

    var items: [limit]ui.CompletionItem = undefined;
    var actions: [commands.len]Action = undefined;
    var count: usize = 0;
    if (token.kind == .file) {
        for (sources.files) |entry| {
            if (entry.kind != .file or !nav.matches(entry.relative_path, token.query)) continue;
            items[count] = .{ .key = entry.id, .label = entry.relative_path };
            count += 1;
            if (count == items.len) break;
        }
    } else {
        for (commands) |command| {
            const available = switch (command.action) {
                .command => |cmd| sources.commands.contains(cmd),
                .stop => can_stop,
            };
            if (!available or !std.ascii.startsWithIgnoreCase(command.name[1..], token.query)) continue;
            items[count] = .{ .key = command.name, .label = command.name };
            actions[count] = command.action;
            count += 1;
        }
    }
    const name = locale.text(if (token.kind == .file) .agent_file_suggestions else .agent_command_suggestions);
    const empty = locale.text(if (token.kind == .file) .agent_no_file_suggestions else .agent_no_command_suggestions);
    const picked = ui.completionPopup(
        c,
        "composer-suggestions",
        name,
        empty,
        anchor,
        field,
        items[0..count],
        &state.popup,
    ) orelse return .{ .field = field, .submitted = field.submitted };
    const insertion = if (token.kind == .file) blk: {
        const after = draft.text()[token.range.end..];
        const space = if (after.len > 0 and std.ascii.isWhitespace(after[0])) "" else " ";
        break :blk std.fmt.allocPrint(c.alloc(), "@{s}{s}", .{ items[picked].label, space }) catch
            @panic("composer completion: out of memory");
    } else "";
    ui.replaceCompletion(c, field, draft, token.range, insertion) catch return .{ .field = field, .failed = true };
    // When whitespace already follows a mention, the caret stays immediately before it.
    // Suppress that completed token, not the token we just replaced.
    const caret = token.range.start + insertion.len;
    state.* = if (tokenAt(draft.text(), caret)) |accepted|
        .{ .query = fingerprint(draft.text(), accepted, caret), .dismissed = true }
    else
        .{};
    return .{ .field = field, .action = if (token.kind == .command) actions[picked] else null };
}

const Kind = enum { file, command };
const Token = struct { kind: Kind, range: ui.EditRange, query: []const u8 };

fn fingerprint(text: []const u8, token: Token, caret: usize) u64 {
    var hash = std.hash.Wyhash.init(token.range.start);
    hash.update(text[token.range.start..token.range.end]);
    hash.update(std.mem.asBytes(&caret));
    return hash.final();
}

fn tokenAt(text: []const u8, caret: usize) ?Token {
    if (caret == 0 or caret > text.len) return null;
    var start = caret;
    while (start > 0 and !separator(text[start - 1])) start -= 1;
    if (start == caret) return null;
    const kind: Kind = switch (text[start]) {
        '@' => .file,
        '/' => .command,
        else => return null,
    };
    var end = start + 1;
    while (end < text.len and accepts(kind, text[end])) end += 1;
    if (caret > end) return null;
    if (kind == .command and end < text.len and (text[end] == '/' or text[end] == '\\'))
        return null;
    return .{ .kind = kind, .range = .{ .start = start, .end = end }, .query = text[start + 1 .. caret] };
}

fn separator(ch: u8) bool {
    return std.ascii.isWhitespace(ch) or switch (ch) {
        '(', '[', '{', '>' => true,
        else => false,
    };
}

fn accepts(kind: Kind, ch: u8) bool {
    return switch (kind) {
        .file => !std.ascii.isWhitespace(ch) and ch != '@' and ch != '`',
        .command => std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_',
    };
}
