//! Translate host and DAP errors to debugger status without exposing private payloads.
const Status = @import("autocode_debugger_trace").session.Status;

/// Map errors from preparation, native pickers and the session worker.
pub fn failureForSession(err: anyerror) Status {
    return switch (err) {
        error.Restricted, error.RestrictedPath => .restricted,
        error.AdapterDisabled => .disabled,
        error.AdapterNotFound => .adapter_missing,
        error.InvalidInput, error.InvalidExecutable => .invalid,
        error.FileNotFound => .missing,
        error.ExecutableChanged, error.WorkspaceChanged, error.DebugTargetChanged => .changed,
        error.DialogFailed => .picker_failed,
        error.InvalidTargetSelection => .invalid_target_selection,
        error.InvalidToolSelection => .invalid_tool_selection,
        error.InvalidDirectorySelection => .invalid_directory_selection,
        error.AttachUnsupported, error.IncompatibleAdapter => .incompatible,
        error.AttachFailed => .attach_failed,
        error.AttachDetachFailed => .detach_failed,
        error.UnverifiedBreakpoint => .unverified,
        error.ServerUrlInvalid => .server_url_invalid,
        error.ProfileDraft => .profile_draft,
        error.ProfileServerMissing => .profile_server_missing,
        error.ProfileSaveFailed => .profile_save_failed,
        error.ProfileChanged => .profile_changed,
        error.ProfileNameTaken => .profile_name_taken,
        error.TcpTimeout => .tcp_timed_out,
        error.TcpUnavailable, error.TcpWrongProcess => .incompatible,
        else => .failed,
    };
}
