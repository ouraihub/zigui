//! Internal SQLite bindings and result-code translation. Never surface SQL or SQLite messages.
pub const c = @import("sqlite_c");

/// Stable storage errors; extended SQLite result codes map to their primary category.
pub const Error = error{
    OutOfMemory,
    CannotOpen,
    Busy,
    Locked,
    ReadOnly,
    Io,
    Corrupt,
    Full,
    Constraint,
    TooLarge,
    InvalidArgument,
    InvalidSql,
    SqlDenied,
    SqliteFailure,
    WalUnavailable,
    TransactionActive,
    TransactionEnded,
    RollbackFailed,
    InvalidVersion,
    NewerSchema,
    StatementDone,
    NoRow,
};

/// Checks a SQLite API result that reports success as SQLITE_OK.
pub fn check(rc: c_int) Error!void {
    return switch (rc & 0xff) {
        c.SQLITE_OK => {},
        c.SQLITE_NOMEM => error.OutOfMemory,
        c.SQLITE_CANTOPEN => error.CannotOpen,
        c.SQLITE_BUSY => error.Busy,
        c.SQLITE_LOCKED => error.Locked,
        c.SQLITE_READONLY => error.ReadOnly,
        c.SQLITE_IOERR => error.Io,
        c.SQLITE_CORRUPT, c.SQLITE_NOTADB => error.Corrupt,
        c.SQLITE_FULL => error.Full,
        c.SQLITE_CONSTRAINT => error.Constraint,
        c.SQLITE_TOOBIG => error.TooLarge,
        c.SQLITE_RANGE, c.SQLITE_MISMATCH => error.InvalidArgument,
        c.SQLITE_ERROR => error.InvalidSql,
        c.SQLITE_AUTH, c.SQLITE_PERM => error.SqlDenied,
        else => error.SqliteFailure,
    };
}
