//! User preferences as a standalone workbench document, independent of the project buffer.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const Shell = @import("../../root.zig").Shell;
const Tab = @import("../../layout/center.zig").Tab;
const tr = @import("autocode_i18n").localized;
const Run = ui.TextFieldOptions.Decorations.StyledRun;

pub const State = struct {
    pub const Kind = enum {
        settings,
        keymap,

        pub fn filename(kind: Kind) []const u8 {
            return if (kind == .settings) "settings.json" else "keymap.json";
        }
    };
    pub const Notice = enum { saved, invalid, conflict, failed, close_window };
    const Action = enum { save, reload, close };
    pub const Digest = [32]u8;

    kind: Kind = .settings,
    buffer: ?ui.EditBuffer = null,
    path: []const u8 = "",
    epoch: u64 = 0,
    previous: Tab = .overview,
    saved_hash: Digest = undefined,
    saved_revision: u64 = 0,
    notice: ?Notice = null,
    action: ?Action = null,
    confirm: ?enum { reload, close } = null,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        if (s.buffer) |*b| {
            b.deinit();
            a.free(s.path);
        }
        const epoch = s.epoch;
        s.* = .{ .epoch = epoch };
    }

    pub fn dirty(s: *const State) bool {
        const b = if (s.buffer) |*b| b else return false;
        if (b.revision == s.saved_revision) return false;
        return !std.mem.eql(u8, &s.saved_hash, &hash(b.text()));
    }

    pub fn markSaved(s: *State) void {
        const b = &s.buffer.?;
        s.saved_hash = hash(b.text());
        s.saved_revision = b.revision;
    }

    pub fn reveal(s: *State, app: *Shell) void {
        if (app.active_tab != .settings_file) s.previous = app.active_tab;
        app.active_tab = .settings_file;
        app.focus_request = .center;
    }

    pub fn close(s: *State, app: *Shell, a: std.mem.Allocator) void {
        if (app.active_tab == .settings_file) {
            app.active_tab = switch (s.previous) {
                .workspace => if (app.workspace_open) .workspace else .overview,
                .chat => if (app.hasChatTab()) .chat else .overview,
                .extensions => if (app.extensions_open) .extensions else .overview,
                .keymap => if (app.keymap.open) .keymap else .overview,
                else => .overview,
            };
            app.focus_request = .center;
        }
        s.deinit(a);
    }

    pub fn requestClose(s: *State, app: *Shell, c: *ui.Context) void {
        if (s.dirty()) {
            s.reveal(app);
            s.confirm = .close;
        } else s.action = .close;
        c.changed = true;
    }

    pub fn drawTab(s: *State, app: *Shell, c: *ui.Context) void {
        c.key("preferences-file-tab");
        const row = ui.div(c).row().hFull().itemsCenter().shrink(0);
        defer row.end();
        const tab = ui.workbench_controls.tabContent(c, "file", s.kind.filename(), app.active_tab == .settings_file);
        if (app.workspace.editor_settings.flag(.tabs_file_icons, null)) app.workspace.icons.file(c, s.kind.filename());
        ui.text(c, s.kind.filename(), .{});
        if (s.dirty()) ui.div(c).size(6, 6).rounded(3).bg(c.theme.accent).end();
        tab.box.end();
        if (tab.response.clicked) s.reveal(app);
        if (!app.general.accessible_mode) s.drawClose(app, c);
    }

    pub fn drawClose(s: *State, app: *Shell, c: *ui.Context) void {
        if (ui.iconButton(c, "close-preferences-file", tr(app.locale, "Close preferences file", "关闭设置文件"), .close, .{ .size = 24 }).clicked) s.requestClose(app, c);
    }

    pub fn draw(s: *State, app: *Shell, c: *ui.Context, height: f32) void {
        const buffer = if (s.buffer) |*b| b else return;
        const l = app.locale;
        const header_h: f32 = 32;
        const note_h: f32 = if (s.notice != null) 24 else 0;
        const modified = s.dirty();
        {
            const header = ui.div(c).row().wFull().h(header_h).shrink(0).px(8).itemsCenter().gap(4);
            defer header.end();
            const path = ui.div(c).w(0).grow(1).clip();
            ui.text(c, c.alloc().dupe(u8, s.path) catch @panic("settings path"), .{ .mono = true, .size = 12, .truncate = true, .color = c.theme.muted });
            path.end();
            if (ui.iconButton(c, "reload-settings-document", tr(l, "Reload file from disk", "从磁盘重新加载文件"), .refresh, .{ .size = 26 }).clicked) {
                if (modified) s.confirm = .reload else s.action = .reload;
            }
            if (ui.button(c, tr(l, "Save", "保存"), .{ .key = "save-settings-document", .height = 25, .disabled = !modified }).clicked) s.action = .save;
        }
        ui.divider(c);
        if (s.notice) |notice| {
            const line = ui.div(c).wFull().h(note_h).shrink(0).px(8).justifyCenter().clip();
            ui.text(c, noticeText(notice, l), .{ .size = 12, .truncate = true, .color = if (notice == .saved) c.theme.muted else c.theme.accent });
            line.end();
        }
        const space = &app.workspace;
        const face = space.buffer_typeface orelse @import("autocode_settings_contract").Typeface{ .size = space.font_size };
        var opts: ui.TextFieldOptions = .{
            .viewport_height = @max(0, height - header_h - note_h - c.theme.controls.stroke - 12),
            .borderless = true,
            .key = "preferences-file-editor",
            .padding = 6,
            .background = c.theme.content_background orelse c.theme.background,
            .mono = true,
            .font = face.font,
            .font_size = face.size,
            .font_weight = face.weight,
            .line_height = face.line_height,
        };
        @import("../../editor/editor_options.zig").project(
            c.alloc(),
            &opts,
            space.editor_appearance,
            &space.editor_settings,
            "JSON",
            true,
        );
        opts.decorations.styled_runs = colors(c.alloc(), buffer.text(), &space.syntax);
        c.keyInt(s.epoch);
        const view = ui.div(c).wFull();
        defer view.end();
        const reply = ui.textField(c, tr(l, "Preferences file editor", "设置文件编辑器"), buffer, opts);
        if (reply.changed and s.notice == .saved) {
            s.notice = null;
            c.changed = true;
        }
        if (c.focus == reply.id and !reply.composing and !app.settingsOpen() and !app.menu.open and !app.center.split_menu and s.dirty() and
            c.input.keyPressed(.s, .{ .ctrl = true })) s.action = .save;
    }

    pub fn drawConfirm(s: *State, app: *Shell, c: *ui.Context) void {
        var open = s.confirm != null;
        const modal = ui.dialog(c, "confirm-settings-document", &open, .{ .w = 420, .h = 130 }) orelse {
            if (!open) s.confirm = null;
            return;
        };
        defer {
            modal.end();
            if (!open) s.confirm = null;
        }
        const l = app.locale;
        const title = tr(l, "Discard unsaved changes?", "放弃未保存的修改？");
        modal.setName(title);
        ui.text(c, title, .{ .wrap = true, .weight = .semibold });
        ui.text(c, s.kind.filename(), .{ .color = c.theme.muted });
        const row = ui.div(c).row().gap(8).justifyEnd();
        defer row.end();
        if (ui.button(c, tr(l, "Cancel", "取消"), .{}).clicked) modal.dismiss();
        if (open and ui.button(c, tr(l, "Discard", "放弃修改"), .{}).clicked) {
            s.action = if (s.confirm.? == .reload) .reload else .close;
            modal.dismiss();
        }
        if (open and c.focus == 0) c.setFocus(c.preferredFocusWithin(modal.panel.id()) orelse 0);
    }
};

fn hash(text: []const u8) State.Digest {
    var result: State.Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &result, .{});
    return result;
}

fn noticeText(notice: State.Notice, l: Locale) []const u8 {
    return switch (notice) {
        .saved => tr(l, "Saved and applied.", "已保存并应用。"),
        .invalid => tr(l, "Invalid JSONC or setting value. The draft was kept.", "JSONC 或设置值无效，草稿已保留。"),
        .conflict => tr(l, "The file changed on disk. The draft was kept; reload to use the disk version.", "磁盘文件已更改。草稿已保留，可重新加载磁盘版本。"),
        .failed => tr(l, "Could not write or reload the file. The draft was kept.", "无法写入或重新加载文件，草稿已保留。"),
        .close_window => tr(l, "Save or discard the preferences draft before closing the window.", "关闭窗口前，请保存或放弃设置文件草稿。"),
    };
}

// A tolerant color pass keeps incomplete strings/comments useful while typing.
fn colors(a: std.mem.Allocator, text: []const u8, palette: *const @import("autocode_settings_contract").SyntaxPalette) []const Run {
    var out: std.ArrayList(Run) = .empty;
    var i: usize = 0;
    while (i < text.len and out.items.len < 8192) {
        const start = i;
        const byte = text[i];
        i += 1;
        const scope: []const u8 = switch (byte) {
            '"' => blk: {
                while (i < text.len and text[i] != '\n') {
                    const next = text[i];
                    i += 1;
                    if (next == '"') break;
                    if (next == '\\' and i < text.len and text[i] != '\n') i += 1;
                }
                const tail = std.mem.trimStart(u8, text[i..], " \t\r\n");
                break :blk if (tail.len != 0 and tail[0] == ':') "property" else "string";
            },
            '/' => blk: {
                if (i == text.len) continue;
                switch (text[i]) {
                    '/' => i = std.mem.indexOfScalarPos(u8, text, i + 1, '\n') orelse text.len,
                    '*' => i = if (std.mem.indexOfPos(u8, text, i + 1, "*/")) |at| at + 2 else text.len,
                    else => continue,
                }
                break :blk "comment";
            },
            '-', '0'...'9' => blk: {
                while (i < text.len and (std.ascii.isDigit(text[i]) or std.mem.indexOfScalar(u8, ".eE+-", text[i]) != null)) : (i += 1) {}
                break :blk "number";
            },
            'a'...'z', 'A'...'Z', '_' => blk: {
                while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}
                const word = text[start..i];
                if (std.mem.eql(u8, word, "null")) break :blk "constant";
                if (std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false")) break :blk "boolean";
                continue;
            },
            else => continue,
        };
        if (palette.color(scope)) |ink| out.append(a, .{ .range = .{ .start = start, .end = i }, .color = ink }) catch break;
    }
    return out.items;
}
