//! Fixed diagnostics for worker failures. Never surface model or process output.
const base = @import("zigui_base");
pub const Phase = enum { resolve, prepare, launch, rpc };
const FailureReason = enum { selection, credential, missing_engine, access_denied, invalid_executable, invalid_directory, launch_failed, disconnected, rejected, engine_error, protocol, out_of_memory, other };
pub const Failure = struct {
    code: base.Code,
    phase: Phase,
    reason: FailureReason,

    pub fn fromError(phase: Phase, err: anyerror) Failure {
        const reason: FailureReason = switch (err) {
            error.SelectionFailed => .selection,
            error.CredentialUnsealFailed, error.CredentialVaultUnavailable, error.InvalidSealedProviderKey, error.InvalidProviderKey => .credential,
            error.FileNotFound, error.RuntimeMissing => if (phase == .resolve or phase == .launch) .missing_engine else .other,
            error.AccessDenied => .access_denied,
            error.InvalidExecutable => .invalid_executable,
            error.InvalidRoot, error.InvalidWorkingDirectory => .invalid_directory,
            error.CreateProcessFailed, error.JobSetupFailed, error.PipeSetupFailed, error.AttributeSetupFailed => .launch_failed,
            error.UnexpectedEof, error.ReadFailed, error.WriteFailed => if (phase == .rpc) .disconnected else .other,
            error.PromptRejected => .rejected,
            error.Protocol => .protocol,
            error.OutOfMemory => .out_of_memory,
            else => .other,
        };
        return .{
            .code = switch (reason) {
                .selection, .invalid_directory => .invalid_input,
                .credential, .access_denied => .unauthorized,
                .missing_engine, .invalid_executable, .launch_failed, .disconnected, .rejected, .protocol => .unavailable,
                .out_of_memory => .out_of_memory,
                else => .internal,
            },
            .phase = phase,
            .reason = reason,
        };
    }
};
