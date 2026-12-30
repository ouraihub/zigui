//! Applies coding-partner preferences and publishes engine worker results to the UI.
const base = @import("zigui_base");
const partner_settings = @import("../../agents/engines/partner_settings.zig");
const engines = @import("../../agents/engines/manager.zig");
const engine_events = @import("autocode_agent_events");
const Workbench = @import("../../workbench.zig").Workbench;

/// Applies settings actions for the coding partners.
pub fn update(self: *Workbench, waker: base.Waker) void {
    const page = &self.shell.preferences;
    const action = page.partners.action orelse return;
    page.partners.action = null;
    var next = self.partners;
    switch (action) {
        .model_services => {
            page.show(.services);
            waker.wake();
            return;
        },
        .install_engine => |backend| return startEngineOperation(self, backend, .install, waker),
        .prepare_removal => |backend| return startEngineOperation(self, backend, .prepare, waker),
        .remove_engine => |backend| return startEngineOperation(self, backend, .remove, waker),
        .cancel_removal => {
            dismissRemoval(self);
            return;
        },
        .set_default => |backend| {
            if (backend == .embedded) return;
            next.default_backend = backend;
        },
        .set_source => |choice| {
            if (choice.backend == .embedded) return;
            next.sources[@backingInt(choice.backend)] = choice.provider_id;
        },
    }
    const dir = self.config_dir orelse return;
    partner_settings.save(self.allocator, self.io, dir, next) catch {
        page.partners.save_failed = true;
        waker.wake();
        return;
    };
    self.partners = next;
    page.partners.save_failed = false;
    page.partners.default_backend = next.default_backend;
    page.partners.sources = next.sources;
    waker.wake();
}

/// Publishes completed engine operations before drawing.
pub fn poll(self: *Workbench) void {
    const manager = self.engine_manager orelse return;
    const page = &self.shell.preferences;
    const partners = &page.partners;
    const result = manager.poll() orelse {
        if ((!page.open or page.section != .partners) and partners.confirmation != null)
            dismissRemoval(self);
        return;
    };
    partners.engines = manager.rows;
    partners.operation = null;
    self.agent.engine_operation = false;
    switch (result.result) {
        .notice => |notice| partners.notice = .{ .backend = result.backend, .kind = notice },
        .confirm => |plan| if (page.open and page.section == .partners) {
            partners.confirmation = .{ .backend = result.backend, .plan = plan };
            partners.confirmation_open = true;
        } else manager.discard(),
    }
    if (self.settings_window) |window| if (!window.closed) window.waker().wake();
}

/// Clears the pending removal plan and its confirmation.
pub fn dismissRemoval(self: *Workbench) void {
    const partners = &self.shell.preferences.partners;
    if (partners.confirmation == null) return;
    partners.confirmation = null;
    partners.confirmation_open = false;
    if (self.engine_manager) |manager| manager.discard();
}

fn startEngineOperation(
    self: *Workbench,
    backend: engine_events.Backend,
    op: engine_events.install_state.Operation,
    waker: base.Waker,
) void {
    if (backend == .embedded) return;
    const manager = self.engine_manager orelse return;
    const partners = &self.shell.preferences.partners;
    if (partners.operation != null) return;
    defer waker.wake();
    if (self.agent.worker != null) {
        dismissRemoval(self);
        partners.notice = .{ .backend = backend, .kind = .agent_running };
        return;
    }
    manager.begin(backend, op, self.window.waker()) catch |err| {
        dismissRemoval(self);
        partners.notice = .{ .backend = backend, .kind = engines.noticeFor(err) };
        return;
    };
    partners.confirmation = null;
    partners.confirmation_open = false;
    partners.notice = null;
    partners.operation = .{ .backend = backend, .kind = op };
    self.agent.engine_operation = true;
}
