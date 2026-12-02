//! Workspace trust affordance and app-modal presentation of general confirmations.
const std = @import("std");
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const confirm = @import("zigui_package_install_view");

pub const Prompt = struct {
    pub const Kind = enum { trust, revoke, blanket, close_project, replace_project, close_window, close_agent_window };
    pub const Decision = confirm.Decision;
    pub const Copy = struct { title: []const u8, message: []const u8, action: []const u8 };

    kind: ?Kind = null,
    details: []const u8 = "",
    native: bool = false,
    open: bool = false,
    result: ?Decision = null,

    pub fn cancel(self: *Prompt) void {
        self.open = false;
        self.result = .cancel;
    }

    pub fn copy(kind: Kind, locale: Locale) Copy {
        return switch (kind) {
            .trust => .{
                .title = tr(locale, "Trust this project?", "信任此项目？"),
                .message = tr(locale, "Trust this folder only if you trust its contents. This permits the terminal, language servers, and external agents to run in the project. Individual tool permissions still apply.", "仅在信任文件夹内容时信任此项目。信任后可在项目中运行终端、语言服务器和外部代理。各项工具权限仍然适用。"),
                .action = tr(locale, "Trust Project", "信任项目"),
            },
            .revoke => .{
                .title = tr(locale, "Revoke trust for this project?", "撤销对此项目的信任？"),
                .message = tr(locale, "The project will remain open for browsing, but its terminal, language servers, and external agents will stop. This folder will stay restricted even when Trust All Worktrees is on.", "项目仍可浏览，但其终端、语言服务器和外部代理将停止运行。即使启用了信任所有工作树，此文件夹也将保持受限。"),
                .action = tr(locale, "Revoke Trust", "撤销信任"),
            },
            .blanket => .{
                .title = tr(locale, "Trust all worktrees?", "信任所有工作树？"),
                .message = tr(locale, "This allows execution in unfamiliar folders, including projects you download or clone later. Enable this only if you trust every project you open. Explicitly restricted projects remain restricted, and individual tool permissions still apply.", "这将允许在不熟悉的文件夹中执行代码，包括以后下载或克隆的项目。仅在信任所有打开的项目时启用。明确限制的项目仍然受限，各项工具权限仍然适用。"),
                .action = tr(locale, "Trust All Worktrees", "信任所有工作树"),
            },
            .close_project => .{
                .title = tr(locale, "Close current project?", "关闭当前项目？"),
                .message = tr(locale, "Closing this project stops its running terminal, language servers, and agents.", "关闭项目将停止其正在运行的终端、语言服务器和代理。"),
                .action = tr(locale, "Close Project", "关闭项目"),
            },
            .replace_project => .{
                .title = tr(locale, "Replace current project?", "替换当前项目？"),
                .message = tr(locale, "Opening this location closes the current project and stops its running terminal, language servers, and agents.", "打开此位置将关闭当前项目，并停止其正在运行的终端、语言服务器和代理。"),
                .action = tr(locale, "Replace Project", "替换项目"),
            },
            .close_window => .{
                .title = tr(locale, "Close window and project?", "关闭窗口及项目？"),
                .message = tr(locale, "Closing this window also closes the current project and stops its terminal, language servers, and agents.", "关闭窗口也将关闭当前项目，并停止其终端、语言服务器和代理。"),
                .action = tr(locale, "Close Window", "关闭窗口"),
            },
            .close_agent_window => .{
                .title = tr(locale, "Quit while an agent is working?", "智能体仍在工作，是否退出？"),
                .message = tr(locale, "Closing the window stops the current agent turn.", "关闭窗口会停止智能体当前的工作。"),
                .action = tr(locale, "Close Window", "关闭窗口"),
            },
        };
    }

    pub fn draw(self: *Prompt, c: *ui.Context, locale: Locale) void {
        const labels = copy(self.kind orelse .trust, locale);
        const details = if (self.open) c.alloc().dupe(u8, self.details) catch blk: {
            self.cancel();
            break :blk "";
        } else "";
        if (confirm.draw(c, "workspace-confirmation", &self.open, details, .{
            .title = labels.title,
            .warning = labels.message,
            .confirm = labels.action,
            .cancel = tr(locale, "Cancel", "取消"),
        })) |decision| self.result = decision;
    }
};

pub const Mode = enum { absent, restricted, trusted, blanket };

pub const State = struct {
    mode: Mode = .absent,
    save_failed: bool = false,
    requested: bool = false,
    prompt: Prompt = .{},

    pub fn status(self: *State, c: *ui.Context, locale: Locale) void {
        if (self.mode == .absent) return;
        const row = ui.div(c).row().itemsCenter().gap(c.theme.controls.gap).shrink(0);
        defer row.end();
        const label = switch (self.mode) {
            .absent => unreachable,
            .restricted => tr(locale, "Restricted Mode", "受限模式"),
            .trusted => tr(locale, "Trusted Project", "受信任的项目"),
            .blanket => tr(locale, "Trusted by user preference", "由用户设置授予信任"),
        };
        ui.text(c, label, .{ .size = c.theme.font_size * 0.78, .color = c.theme.muted });
        if (self.save_failed)
            ui.text(c, tr(locale, "Trust storage error", "信任存储错误"), .{ .size = c.theme.font_size * 0.78, .color = c.theme.muted });
        if (ui.button(c, if (self.mode == .restricted)
            tr(locale, "Trust Project…", "信任项目…")
        else
            tr(locale, "Revoke Trust…", "撤销信任…"), .{
            .key = "workspace-trust",
            .variant = .ghost,
            .height = 24,
            .disabled = self.prompt.kind != null,
        }).clicked) self.requested = true;
    }
};

fn tr(locale: Locale, en: []const u8, zh: []const u8) []const u8 {
    return if (locale == .zh_cn) zh else en;
}

test "dismissing an app confirmation cancels it" {
    const Harness = struct {
        prompt: Prompt = .{ .kind = .trust, .open = true },
        fn view(self: *@This(), c: *ui.Context) void {
            self.prompt.draw(c, .en);
        }
    };
    var harness: Harness = .{};
    var tester = try ui.Tester.init(std.testing.allocator, .{});
    defer tester.deinit();
    tester.frame(ui.View.init(&harness, Harness.view));
    try tester.expectText("Trust this project?");
    tester.key(.escape, .{});
    try std.testing.expectEqual(Prompt.Decision.cancel, harness.prompt.result.?);
    try std.testing.expect(!harness.prompt.open);
}
