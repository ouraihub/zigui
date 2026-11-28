//! zigui SQLite storage. Use one connection per thread, with one writer and separate readers.
const stmt = @import("stmt.zig");

/// An owned file-backed WAL connection.
pub const Db = @import("Db.zig");
/// An owned prepared statement, confined to its connection's thread.
pub const Stmt = stmt.Stmt;
/// The five SQLite storage classes, used for binding parameters and reading result cells.
pub const Value = stmt.Value;
/// SQLite and wrapper errors, without raw SQL or result messages.
pub const Error = @import("sqlite.zig").Error;
