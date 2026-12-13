//! Draft controls emit requests; the host decides when saves and discards succeed.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const tr = @import("../settings/settings_content.zig").localized;

/// Pending operation for the host to consume after the frame.
pub const EditAction = enum { save, discard };

/// Status of the current edit or the host's last operation.
pub const EditNote = enum {
    saved,
    discarded,
    conflict,
    failed,
    invalid_edit,
    private_draft,
    memory_only,
    recovered,
    restricted,
    limit,
};

/// All paths are borrowed for this frame. Only the controls below may change.
pub const Bar = struct {
    dirty: bool,
    masked: bool,
    read_only: bool,
    can_compare: bool,
    comparing: *bool,
    show_source: *bool,
    confirm_discard: *bool,
    action: *?EditAction,
    drafts: []const []const u8,
    selection: ?[]const u8,
    request: *?[]const u8,
    note: ?EditNote,

    /// Return the height to reserve, including the gap below each row.
    pub fn draw(bar: Bar, c: *ui.Context, lang: Locale) f32 {
        const m = c.theme.controls;
        const row_height = c.theme.font_size * 1.5 + 2 * m.button_pad_y;
        var rows: f32 = 0;
        if (bar.dirty) {
            const row = ui.div(c).row().wFull().h(row_height).gap(m.inset).itemsCenter();
            defer row.end();
            rows += 1;
            const save = if (bar.masked)
                tr(lang, "Save hidden changes", "保存隐藏的修改")
            else
                tr(lang, "Save", "保存");
            if (ui.button(c, save, .{
                .key = "save-document",
                .disabled = bar.read_only,
            }).clicked) bar.action.* = .save;
            if (bar.can_compare) {
                const compare = if (bar.comparing.*)
                    tr(lang, "Back to editor", "返回编辑")
                else
                    tr(lang, "Compare with disk", "与磁盘比较");
                if (ui.button(c, compare, .{ .key = "compare-draft" }).clicked) {
                    bar.comparing.* = !bar.comparing.*;
                    bar.show_source.* = true;
                }
            }
            const discard = if (bar.confirm_discard.*)
                tr(lang, "Confirm discard changes", "确认放弃修改")
            else
                tr(lang, "Discard changes…", "放弃修改…");
            if (ui.button(c, discard, .{ .key = "discard-document" }).clicked) {
                if (!bar.confirm_discard.*) {
                    bar.confirm_discard.* = true;
                    c.changed = true;
                } else bar.action.* = .discard;
            }
        }
        if (bar.drafts.len != 0) {
            const row = ui.div(c).row().wFull().h(row_height).gap(m.inset).itemsCenter().scrollX();
            defer row.end();
            rows += 1;
            ui.text(c, tr(lang, "Unsaved:", "未保存："), .{});
            for (bar.drafts) |path| {
                const name = c.alloc().dupe(u8, path) catch @panic("draft tab: out of memory");
                const active = if (bar.selection) |p| std.mem.eql(u8, path, p) else false;
                if (ui.tabButton(c, path, name, active).clicked) bar.request.* = path;
            }
        }
        if (bar.note) |note| {
            if (message(lang, note)) |text| {
                ui.text(c, text, .{ .color = c.theme.muted, .truncate = true });
                rows += 1;
            }
        }
        return rows * (row_height + m.gap);
    }
};

fn message(lang: Locale, note: EditNote) ?[]const u8 {
    return switch (note) {
        .saved, .discarded => null,
        .conflict => tr(
            lang,
            "File changed on disk or is unsafe; your draft was kept.",
            "磁盘文件已变更或不安全；草稿仍保留。",
        ),
        .failed => tr(
            lang,
            "Operation failed; your draft was not discarded.",
            "操作失败；未放弃草稿。",
        ),
        .invalid_edit => tr(
            lang,
            "Edit rejected. Only bounded UTF-8 text is supported.",
            "编辑未应用。仅支持有限大小的 UTF-8 文本。",
        ),
        .private_draft => tr(
            lang,
            "Private drafts are never written to recovery storage.",
            "私有文件草稿不会写入恢复日志。",
        ),
        .memory_only => tr(
            lang,
            "This draft is only in memory. Save it before closing.",
            "此草稿仅保存在内存中。请保存后再关闭。",
        ),
        .recovered => tr(
            lang,
            "Recovered an unsaved draft.",
            "已恢复未保存的草稿。",
        ),
        .restricted => tr(
            lang,
            "Restricted projects are read-only. Trust this project to save.",
            "受限项目只允许预览。信任此项目后才能保存。",
        ),
        .limit => tr(
            lang,
            "Draft limit reached. Save or discard a draft before editing another file.",
            "草稿数量已达上限。请保存或放弃现有草稿。",
        ),
    };
}
