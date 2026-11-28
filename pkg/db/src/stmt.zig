//! Owned prepared statements and SQLite's five storage classes.
const std = @import("std");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;
const Error = sqlite.Error;
const Db = @import("Db.zig");

/// A bound value or result cell. Result text/blob bytes are borrowed from the current row.
pub const Value = union(enum) {
    null_value,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

/// A non-copyable statement, confined to its connection's thread. Finalize before closing it.
pub const Stmt = struct {
    /// Internal SQLite statement handle.
    handle: *c.sqlite3_stmt,
    /// Internal connection; it must remain at the same address while this statement lives.
    db: *const Db,
    /// Internal execution state: reset is required after completion or failure.
    done: bool = false,

    /// Finalizes the statement and invalidates borrowed row data. Step reports execution errors.
    pub fn deinit(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
        self.* = undefined;
    }

    /// Binds a value to a 1-based parameter before stepping. SQLite copies text and blobs.
    pub fn bind(self: *Stmt, index: c_int, value: Value) Error!void {
        // SQLite's SQLITE_TRANSIENT sentinel asks SQLite to copy the supplied bytes.
        const transient: c.sqlite3_destructor_type = @ptrFromInt(std.math.maxInt(usize));
        const stmt = self.handle;
        try sqlite.check(switch (value) {
            .null_value => c.sqlite3_bind_null(stmt, index),
            .integer => |n| c.sqlite3_bind_int64(stmt, index, n),
            .real => |n| c.sqlite3_bind_double(stmt, index, n),
            .text => |s| c.sqlite3_bind_text64(
                stmt,
                index,
                if (s.len == 0) "" else s.ptr,
                s.len,
                transient,
                c.SQLITE_UTF8,
            ),
            .blob => |s| c.sqlite3_bind_blob64(
                stmt,
                index,
                if (s.len == 0) @as([*]const u8, "") else s.ptr,
                s.len,
                transient,
            ),
        });
    }

    /// Moves to the next row, invalidating the previous row. False means execution completed.
    pub fn step(self: *Stmt) Error!bool {
        try self.db.checkTransaction();
        if (self.done) return error.StatementDone;
        const rc = c.sqlite3_step(self.handle);
        if (rc == c.SQLITE_ROW) return true;
        self.done = true;
        if (rc == c.SQLITE_DONE) return false;
        try sqlite.check(rc);
        return error.SqliteFailure;
    }

    /// Rewinds execution and clears all bindings, even when reporting a previous step error.
    pub fn reset(self: *Stmt) Error!void {
        const rc = c.sqlite3_reset(self.handle);
        try sqlite.check(c.sqlite3_clear_bindings(self.handle));
        self.done = false;
        try sqlite.check(rc);
    }

    /// Reads a zero-based column of the current row without coercing its storage class.
    /// Returned bytes are valid until step, reset, or deinit.
    pub fn column(self: *const Stmt, index: c_int) Error!Value {
        const stmt = self.handle;
        const count = c.sqlite3_data_count(stmt);
        if (count == 0) return error.NoRow;
        if (index < 0 or index >= count) return error.InvalidArgument;
        return switch (c.sqlite3_column_type(stmt, index)) {
            c.SQLITE_NULL => .null_value,
            c.SQLITE_INTEGER => .{ .integer = c.sqlite3_column_int64(stmt, index) },
            c.SQLITE_FLOAT => .{ .real = c.sqlite3_column_double(stmt, index) },
            c.SQLITE_TEXT => blk: {
                const ptr = c.sqlite3_column_text(stmt, index);
                if (ptr == null) return error.OutOfMemory;
                const len: usize = @intCast(c.sqlite3_column_bytes(stmt, index));
                break :blk .{ .text = ptr[0..len] };
            },
            c.SQLITE_BLOB => blk: {
                // The blob size is known before SQLite expands a zeroblob (which may fail).
                const len: usize = @intCast(c.sqlite3_column_bytes(stmt, index));
                if (len == 0) break :blk .{ .blob = "" };
                const ptr = c.sqlite3_column_blob(stmt, index) orelse return error.OutOfMemory;
                const bytes: [*]const u8 = @ptrCast(ptr);
                break :blk .{ .blob = bytes[0..len] };
            },
            else => unreachable, // SQLite returns exactly one of the five storage classes.
        };
    }
};
