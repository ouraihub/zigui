//! Provider inventory shared by the Autocode host and the Model Services view.
//! Snapshots contain only metadata and opaque sealed credentials; this module has no UI.
const validation = @import("inventory/validation.zig");
const vault = @import("storage/vault.zig");
const discovery = @import("discovery/discovery.zig");
const model_type = @import("inventory/model_type.zig");
const types = @import("inventory/types.zig");
const persistence = @import("storage/persistence.zig");

pub const validateBaseUrl = validation.baseUrl;
pub const launchBaseUrl = validation.launchBaseUrl;
pub const modelsUrl = validation.modelsUrl;
pub const seal = vault.seal;
pub const unseal = vault.unseal;
pub const zero = vault.zero;
pub const discover = discovery.discover;
pub const freeModels = discovery.freeModels;
/// Existing Schannel GET transport; callers must supply a validated URL.
pub const streamWindowsGet = if (@import("builtin").os.tag == .windows)
    @import("discovery/windows_http.zig").get
else
    @compileError("WinHTTP is Windows-only");
pub const max_key_bytes = vault.max_key_bytes;
pub const max_keys = types.max_keys;
pub const max_line_name_bytes = types.max_line_name_bytes;
pub const max_lines = validation.max_lines;
pub const max_models = validation.max_models;
pub const Purpose = model_type.Purpose;
pub const inferModelPurpose = model_type.infer;
pub const modelGroup = model_type.group;

pub const Protocol = @import("inventory/protocol.zig").Protocol;
pub const Preset = types.Preset;
pub const presets = types.presets;
pub const preset = types.preset;
pub const Key = types.Key;
pub const ModelEdit = types.ModelEdit;
pub const ModelSettings = types.ModelSettings;
pub const Provider = types.Provider;
pub const Draft = types.Draft;
pub const Mutation = types.Mutation;
pub const Snapshot = types.Snapshot;

pub const load = persistence.load;

/// Locks, reads, validates, writes atomically and returns the exact committed snapshot.
/// Prefer `mutateAtRevision` for an edit derived from a previously loaded snapshot.
pub const mutate = persistence.mutate;

/// Also rejects stale edits or asynchronous model sync results, without writing anything.
pub const mutateAtRevision = persistence.mutateAtRevision;

test {
    _ = @import("inventory/inventory_test.zig");
    _ = @import("mutations/routes_test.zig");
    _ = @import("mutations/route_protocol_test.zig");
    _ = @import("mutations/model_settings_test.zig");
    _ = @import("storage/keys_test.zig");
    _ = @import("discovery/discovery_test.zig");
    _ = @import("discovery/wire_test.zig");
    _ = discovery;
    _ = validation;
    _ = vault;
}
