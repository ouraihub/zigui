//! Location prompt. The shell owns the field until the dialog closes or is replaced.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("../settings/settings_content.zig").localized;

/// Host operation requested by a file or project command.
pub const OpenKind = enum { file, folder, close_project, save_as, create_file };

/// Release the owned input when replacing or dismissing a prompt.
pub fn clear(value: *?ui.EditBuffer) void {
    if (value.*) |*buffer| buffer.deinit();
    value.* = null;
}

/// Draw the current prompt, leaving submission and any I/O to the host.
pub fn draw(
    c: *ui.Context,
    locale: Locale,
    kind: OpenKind,
    open: *bool,
    value: *?ui.EditBuffer,
    submitted: *bool,
    failed: *bool,
) void {
    const m = c.theme.controls;
    const line = c.text.lineHeight(.{ .size = c.theme.font_size });
    const dialog = ui.dialog(c, "open-location-path", open, .{
        .w = @min(c.size.w, 620),
        .h = @min(c.size.h, 5 * line + 2 * m.button_pad_y + 8 * m.gap),
    }) orelse return clear(value);
    defer dialog.end();
    const title = switch (kind) {
        .create_file => tr(locale, "New File", "新建文件"),
        .save_as => locale.text(.save_as),
        .folder => locale.text(.open_folder),
        .file, .close_project => locale.text(.open_file),
    };
    dialog.setName(title);
    ui.text(c, title, .{ .weight = .semibold });
    const label = switch (kind) {
        .create_file => tr(locale, "Project-relative file path", "项目内的相对文件路径"),
        .save_as => tr(locale, "New file path", "新文件路径"),
        .folder => tr(locale, "Existing folder path", "现有文件夹路径"),
        .file, .close_project => tr(locale, "Existing file path", "现有文件路径"),
    };
    if (value.* == null) {
        value.* = ui.EditBuffer.init(c.gpa);
        value.*.?.max_bytes = std.Io.Dir.max_path_bytes;
        value.*.?.reject_nul = true;
    }
    const field = ui.textField(c, label, &value.*.?, .{
        .key = "location-path",
        .placeholder = label,
    });
    if (c.focus == 0) c.setFocus(c.preferredFocusWithin(dialog.panel.id()) orelse 0);
    if (field.changed) failed.* = false;
    if (failed.*) {
        const message = switch (kind) {
            .create_file => tr(
                locale,
                "Could not create the file. Check access, its parent folder, " ++
                    "and whether it already exists.",
                "无法新建文件。请检查访问权限、父文件夹，以及该文件是否已存在。",
            ),
            .save_as => locale.text(.save_as_failed),
            .file, .folder, .close_project => locale.text(.open_location_failed),
        };
        ui.text(c, message, .{ .wrap = true });
    }
    const actions = ui.div(c).row().wFull().itemsCenter().gap(m.gap);
    defer actions.end();
    const submit = ui.button(c, title, .{ .key = "open" });
    const cancel = ui.button(c, tr(locale, "Cancel", "取消"), .{
        .key = "cancel",
        .variant = .ghost,
    });
    if (cancel.clicked) dialog.dismiss() else if (submit.clicked or field.submitted) {
        submitted.* = true;
    }
}
