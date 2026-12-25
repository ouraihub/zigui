//! The card proposes a turn-scoped reply. Only the host can send it to the engine.
const ui = @import("zigui_ui");
const Locale = @import("autocode_i18n").Locale;
const agent = @import("autocode_transcript");

pub fn draw(
    c: *ui.Context,
    locale: Locale,
    turn: u64,
    stopping: bool,
    permission: agent.Permission,
) ?agent.Reply {
    const th = c.theme;
    const m = th.controls;
    const card = ui.div(c).wFull().p(m.gap).gap(m.inset).rounded(th.radius)
        .border(th.border, m.stroke).bg(th.surface);
    defer card.end();
    const status = locale.text(switch (permission.status) {
        .pending => .permission_pending,
        .allowed => .permission_allowed,
        .denied => .permission_denied,
        .expired => .permission_expired,
    });
    ui.text(c, status, .{ .color = th.muted, .weight = .semibold });
    ui.text(c, permission.summary, .{ .wrap = true });
    if (permission.status == .pending) {
        const row = ui.div(c).row().wFull().gap(m.gap).itemsCenter();
        defer row.end();
        const allow = ui.button(c, locale.text(.permission_allow_once), .{
            .key = "allow",
            .disabled = stopping,
        });
        const deny = ui.button(c, locale.text(.permission_deny), .{
            .key = "deny",
            .disabled = stopping,
        });
        if (allow.clicked or deny.clicked) {
            return .{
                .turn = turn,
                .id = permission.id,
                .decision = if (deny.clicked) .deny else .allow_once,
            };
        }
    }
    return null;
}
