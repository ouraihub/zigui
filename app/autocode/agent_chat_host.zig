//! Project saved Agent Chat settings into the current workbench and Windows runtime.
const Workbench = @import("workbench.zig").Workbench;
const E = @import("autocode_settings_contract").editor;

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
    chat.enabled_backends = .{ prefs.flag(.agent_chat_pi, null), prefs.flag(.agent_chat_omp, null), prefs.flag(.agent_chat_dsh, null) };
    chat.deny_requests = .{
        prefs.choice(enum { ask, deny }, .agent_chat_pi_permission, null) == .deny,
        prefs.choice(enum { ask, deny }, .agent_chat_omp_permission, null) == .deny,
        prefs.choice(enum { ask, deny }, .agent_chat_dsh_permission, null) == .deny,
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
    if (!@import("platform/windows/voice_typing.zig").open(window.hwnd)) {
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
