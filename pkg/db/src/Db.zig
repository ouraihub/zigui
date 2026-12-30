//! File-backed SQLite connections, transactions and versioned migrations.
const std = @import("std");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;
const Error = sqlite.Error;
const Stmt = @import("stmt.zig").Stmt;
const Db = @This();

/// Internal handle. Move only before use; never copy an open connection.
handle: *c.sqlite3,
/// Internal transaction state, accessed only by the connection's owning thread.
state: enum { idle, active, failed } = .idle,

/// Opens or creates a UTF-8 path, requires WAL, and enables foreign keys.
/// The connection and all its statements belong exclusively to the calling thread.
pub fn open(path: [:0]const u8) Error!Db {
    return openWith(path, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, true);
}

/// Opens an existing WAL database without write access. Use a separate connection per reader.
pub fn openReadOnly(path: [:0]const u8) Error!Db {
    return openWith(path, c.SQLITE_OPEN_READONLY, true);
}

/// Opens an existing absolute file without creating it or changing journal mode.
/// Use read_only for host identity checks under the host lock. A read_write request
/// rejects SQLite's read-only fallback. The caller owns the thread-confined connection.
/// As with open, finalize all statements before deinit.
pub fn openExisting(
    path: [:0]const u8,
    access: enum { read_only, read_write },
) Error!Db {
    if (!std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path))
        return error.InvalidArgument;
    return openWith(path, switch (access) {
        .read_only => c.SQLITE_OPEN_READONLY,
        .read_write => c.SQLITE_OPEN_READWRITE,
    }, false);
}

fn openWith(path: [:0]const u8, flags: c_int, require_wal: bool) Error!Db {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidArgument;
    var handle: ?*c.sqlite3 = null;
    const rc = c.sqlite3_open_v2(path.ptr, &handle, flags | c.SQLITE_OPEN_NOMUTEX, null);
    errdefer if (handle) |h| {
        _ = c.sqlite3_close_v2(h);
    };
    try sqlite.check(rc);
    var self: Db = .{ .handle = handle orelse return error.SqliteFailure };
    const read_only = flags == c.SQLITE_OPEN_READONLY;
    if (!read_only and c.sqlite3_db_readonly(self.handle, "main") != 0) return error.ReadOnly;
    try sqlite.check(c.sqlite3_busy_timeout(self.handle, 1000));
    try self.execRaw("PRAGMA foreign_keys = ON");
    if (require_wal) try self.requireWal(read_only);
    try self.setTransactionGuard(true);
    return self;
}

fn requireWal(self: *Db, read_only: bool) Error!void {
    const pragma = if (read_only)
        "PRAGMA main.journal_mode"
    else
        "PRAGMA main.journal_mode = WAL";
    var mode = try self.prepare(pragma);
    defer mode.deinit();
    if (!try mode.step()) return error.WalUnavailable;
    switch (try mode.column(0)) {
        .text => |text| if (!std.mem.eql(u8, text, "wal")) return error.WalUnavailable,
        else => return error.WalUnavailable,
    }
    if (try mode.step()) return error.WalUnavailable;
    // The compile-time WAL default takes effect when reading a WAL database header. Set it
    // here too so a connection that just converted a new database uses NORMAL immediately.
    try self.execRaw("PRAGMA main.synchronous = NORMAL");
}

/// Direct row count of the last completed INSERT, UPDATE or DELETE on this connection.
/// Read immediately after success, before other writes. Excludes triggers and FK cascades.
pub fn changes(self: *const Db) i64 {
    return c.sqlite3_changes64(self.handle);
}

/// Closes the connection. Finalize its statements before calling this method.
pub fn deinit(self: *Db) void {
    _ = c.sqlite3_close_v2(self.handle);
    self.* = undefined;
}

/// Prepares one trusted SQL statement. Only whitespace may follow its terminator.
/// Bind data as parameters; do not interpolate it into SQL. The caller owns the statement.
pub fn prepare(self: *Db, sql: [:0]const u8) Error!Stmt {
    try self.checkTransaction();
    try validateSql(sql);
    var handle: ?*c.sqlite3_stmt = null;
    var tail: [*c]const u8 = null;
    try sqlite.check(c.sqlite3_prepare_v2(self.handle, sql.ptr, -1, &handle, &tail));
    const stmt = handle orelse return error.InvalidSql;
    errdefer _ = c.sqlite3_finalize(stmt);
    const rest = sql[@intFromPtr(tail) - @intFromPtr(sql.ptr) ..];
    if (std.mem.trim(u8, rest, " \r\n\t\x0b\x0c").len != 0) return error.InvalidSql;
    return .{ .handle = stmt, .db = self };
}

/// Runs trusted, parameter-free SQL, which may contain multiple statements.
/// Outside `tx`, earlier statements may persist if a later statement fails.
pub fn exec(self: *Db, sql: [:0]const u8) Error!void {
    try self.checkTransaction();
    try validateSql(sql);
    try self.execRaw(sql);
}

/// Runs `body(self, args...)` with BEGIN IMMEDIATE; commits on success, rolls back on any error.
/// Neither nesting nor SQL transaction control is allowed. Do not close the connection or leave
/// an unfinished write statement in the callback. If rollback fails, further SQL is blocked;
/// deinit the connection before retrying. The callback's error set is preserved.
pub fn tx(
    self: *Db,
    comptime body: anytype,
    args: anytype,
) TxResult(@TypeOf(@call(.auto, body, .{self} ++ args))) {
    if (self.state == .active) return error.TransactionActive;
    try self.checkTransaction();
    try self.control("BEGIN IMMEDIATE");
    self.state = .active;
    defer if (self.state == .active) {
        self.state = .idle;
    };
    const result = @call(.auto, body, .{self} ++ args) catch |err| {
        try self.rollback();
        return err;
    };
    try self.checkTransaction();
    self.control("COMMIT") catch |err| {
        try self.rollback();
        return err;
    };
    return result;
}

fn TxResult(comptime T: type) type {
    const info = @typeInfo(T).error_union;
    return (Error || info.error_set)!info.payload;
}

/// Upgrades `main.user_version` from zero through the ordered list of trusted scripts.
/// All pending scripts and version changes commit together; newer schemas are rejected.
/// Scripts must not manage transactions or set `user_version` themselves.
pub fn migrate(self: *Db, migrations: []const [:0]const u8) Error!void {
    if (migrations.len > std.math.maxInt(i32)) return error.InvalidVersion;
    try self.tx(applyMigrations, .{migrations});
}

fn applyMigrations(self: *Db, migrations: []const [:0]const u8) Error!void {
    const version = blk: {
        var stmt = try self.prepare("PRAGMA main.user_version");
        defer stmt.deinit();
        if (!try stmt.step()) return error.InvalidVersion;
        break :blk switch (try stmt.column(0)) {
            .integer => |n| std.math.cast(usize, n) orelse return error.InvalidVersion,
            else => return error.InvalidVersion,
        };
    };
    if (version > migrations.len) return error.NewerSchema;
    for (migrations[version..], version + 1..) |sql, new_version| {
        try self.exec(sql);
        var buffer: [48]u8 = undefined;
        const set_version = std.mem.printSentinel(
            &buffer,
            "PRAGMA main.user_version = {d}",
            .{new_version},
            0,
        ) catch unreachable; // Fixed prefix plus at most 10 decimal digits and a sentinel.
        try self.exec(set_version);
    }
}

/// Internal statement guard: SQLite can itself roll back, e.g. on INSERT OR ROLLBACK.
pub fn checkTransaction(self: *const Db) Error!void {
    switch (self.state) {
        .failed => return error.RollbackFailed,
        .active => if (c.sqlite3_get_autocommit(self.handle) != 0) return error.TransactionEnded,
        .idle => {},
    }
}

fn rollback(self: *Db) Error!void {
    if (c.sqlite3_get_autocommit(self.handle) != 0) return;
    self.control("ROLLBACK") catch {
        self.state = .failed;
        return error.RollbackFailed;
    };
}

fn validateSql(sql: [:0]const u8) Error!void {
    if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
}

fn execRaw(self: *Db, sql: [:0]const u8) Error!void {
    try sqlite.check(c.sqlite3_exec(self.handle, sql.ptr, null, null, null));
}

fn control(self: *Db, sql: [:0]const u8) Error!void {
    try self.setTransactionGuard(false);
    const result = self.execRaw(sql);
    try self.setTransactionGuard(true);
    return result;
}

fn setTransactionGuard(self: *Db, enabled: bool) Error!void {
    try sqlite.check(c.sqlite3_set_authorizer(
        self.handle,
        if (enabled) denyTransactionControl else null,
        null,
    ));
}

fn denyTransactionControl(
    _: ?*anyopaque,
    action: c_int,
    _: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
    _: [*c]const u8,
) callconv(.c) c_int {
    return switch (action) {
        c.SQLITE_TRANSACTION, c.SQLITE_SAVEPOINT => c.SQLITE_DENY,
        else => c.SQLITE_OK,
    };
}
