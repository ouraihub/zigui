//! Project saved Agent Chat settings into the current workbench and Windows runtime.
const Workbench = @import("../../workbench.zig").Workbench;
const E = @import("autocode_settings_contract").editor;
const managed = @import("../../agents/execution/managed.zig");
const trust = @import("../workspace/workspace_trust.zig");

/// Refresh the conversation snapshot before drawing its controls.
pub fn beforeFrame(app: *Workbench) void {
    if (app.shell.conversation) |chat| {
        chat.agent_availability = if (!app.shell.agent_chat_enabled or app.agent.env == null)
            .unavailable
        else if (app.agent.engine_operation)
            .engine_busy
        else if (trust.agentDirectory(app) != null)
            .ready
        else if (app.workspace_path != null)
            .restricted_workspace
        else
            .missing_directory;
        chat.default_backend = app.partners.default_backend;
        const managed_id = for (app.shell.preferences.partners.providers) |p| {
            if (p.enabled and p.available) break p.id;
        } else null;
        chat.sources = app.partners.sources ++ [1]?u32{managed_id};
        app.agent.receive(chat, &app.config.editor, !app.terminal_fixture);
    }
    syncAwake(app);
}

/// Submit only from an approved directory and advance the key only on acceptance.
pub fn afterFrame(app: *Workbench) void {
    if (app.shell.agent_chat_enabled) if (app.shell.conversation) |chat| {
        if (chat.pendingSubmission() != null and app.workspace_path != null) _ = trust.validateExecutionRoot(app);
        const cwd = trust.agentDirectory(app);
        app.agent.refreshCatalog(chat, if (cwd != null) app.agent_home else null, app.io, app.window.waker());
        const source = if (cwd != null) if (chat.pendingSubmission()) |request| agentSource(app, request) else null else null;
        syncTrace(app);
        if (app.agent.handle(chat, cwd, if (app.workspace_path != null) app.workspace_trust.inode else null, app.io, app.window.waker(), source, app.window.ctx.time_ms)) {
            if (source) |selection| app.model_services.?.service.advanceKey(selection.id);
        }
    };
    syncAwake(app);
}

fn agentSource(app: *Workbench, request: @import("autocode_shell").Conversation.Submission) ?managed.Selection {
    const host = app.model_services orelse return null;
    if (request.model) |model| if (model.provider != null) return null;
    const model_id = if (request.model) |model| model.id else null;
    const source = host.service.source(request.source orelse return null, model_id) orelse return null;
    if (request.effort) |effort| {
        if (source.efforts & (@as(u8, 1) << @backingInt(effort)) == 0) return null;
    }
    return .{
        .dir = app.config_dir orelse return null,
        .id = source.id,
        .name = source.name,
        .url = source.url,
        .model = source.model,
        .key = source.key,
        .protocol = source.protocol,
        .reasoning = source.reasoning,
        .tools = source.tools,
        .efforts = source.efforts,
        .private_files = if (request.backend == .embedded) app.config.general.private_files else &.{},
    };
}

/// Snapshot the current logger before handling UI intents. An active turn keeps its own
/// logger and clock; the host IO and logger sink must outlive worker teardown.
pub fn syncTrace(app: *Workbench) void {
    app.agent.logger = app.log;
    app.agent.trace_clock = @import("zigui_base").log.ioMonotonicClock(&app.io);
}

pub fn project(app: *Workbench) void {
    const prefs = &app.config.editor;
    const shell = &app.shell;
    const chat = shell.conversation orelse return;
    const enabled = prefs.flag(.agent_chat_enabled, null);
    if (!enabled and shell.agent_chat_enabled) {
        app.agent.cancelProject(chat);
        chat.sidebar_menu = false;
        chat.central_menu = false;
        chat.model_popup.open = false;
        chat.history_ui.dismiss();
        shell.center.split = null;
        if (shell.left.active == .conversations) {
            shell.left.active = .project;
            shell.left.panel.open = false;
        }
        if (shell.active_tab == .chat) shell.active_tab = if (shell.workspace_open) .workspace else .overview;
        shell.focus_request = .center;
    }
    if (enabled and !shell.agent_chat_enabled and shell.active_tab == .overview and chat.sessionAt(chat.active).tab_open) shell.active_tab = .chat;
    shell.agent_chat_enabled = enabled;
    chat.submit = if (prefs.choice(enum { enter, modifier_enter }, .agent_chat_send_with, null) == .modifier_enter) .modifier_enter else .enter;
    chat.compact_transcript = prefs.flag(.agent_chat_compact_transcript, null);
    chat.compact_model_picker = prefs.choice(enum { full, compact }, .agent_chat_model_picker, null) == .compact;
    chat.dictation = prefs.flag(.agent_chat_dictation, null);
    chat.default_effort = prefs.choice(@TypeOf(chat.default_effort), .agent_chat_default_effort, null);
    chat.enabled_backends = .{ prefs.flag(.agent_chat_pi, null), prefs.flag(.agent_chat_omp, null), prefs.flag(.agent_chat_dsh, null), true };
    chat.deny_requests = .{
        prefs.choice(enum { ask, deny }, .agent_chat_pi_permission, null) == .deny,
        prefs.choice(enum { ask, deny }, .agent_chat_omp_permission, null) == .deny,
        prefs.choice(enum { ask, deny }, .agent_chat_dsh_permission, null) == .deny,
        false, // Embedded tools always ask for individual approval.
    };
    syncAwake(app);
}

/// Consume the toolbar click only after the focused composer has reported its caret.
pub fn dictate(app: *Workbench) void {
    const chat = app.shell.conversation orelse return;
    const target = chat.dictation_target orelse return;
    chat.dictation_target = null;
    const window = app.window;
    const c = &window.ctx;
    if (!app.shell.agent_chat_enabled or !chat.dictation or !c.window_active or
        c.focus != target or (c.ime_caret orelse return).owner != target) return;
    if (!@import("../../platform/windows/system/voice_typing.zig").open(window.hwnd)) {
        chat.sessionAtMut(chat.active).dictation_failed = true;
        window.waker().wake();
    }
}

pub const Notice = enum { done, input, failed };

pub fn sound(prefs: *const E.Settings, notice: Notice) void {
    const id: E.Id = switch (notice) {
        .done => .agent_chat_sound_when_done,
        .input => .agent_chat_sound_when_needs_input,
        .failed => .agent_chat_sound_on_error,
    };
    if (prefs.flag(id, null)) _ = MessageBeep(switch (notice) {
        .done => 0x40,
        .input => 0x30,
        .failed => 0x10,
    });
}

pub fn syncAwake(app: *Workbench) void {
    const active = app.agent.worker != null and app.config.editor.flag(.agent_chat_prevent_idle_sleep, null);
    if (active == app.agent_sleep_inhibited) return;
    app.agent_sleep_inhibited = SetThreadExecutionState(if (active) 0x80000001 else 0x80000000) != 0 and active;
}

extern "kernel32" fn SetThreadExecutionState(u32) callconv(.winapi) u32;
extern "user32" fn MessageBeep(u32) callconv(.winapi) i32;
