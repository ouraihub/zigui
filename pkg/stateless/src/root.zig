//! Typed finite state machines. Definitions are shared; instances borrow their context.
const types = @import("model/types.zig");
pub const StateMachine = @import("runtime/machine.zig").StateMachine;
pub const Options = types.Options;
pub const FireResult = types.FireResult;
pub const FireError = types.FireError;
pub const CallbackError = types.CallbackError;
pub const QueryError = types.QueryError;
pub const ConfigError = types.ConfigError;
pub const MermaidDirection = types.MermaidDirection;
