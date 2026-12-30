//! Windowless D01 acceptance tests through the public database API.
const std = @import("std");
const db = @import("zigui_db");
const Db = db.Db;
const testing = std.testing;

fn databasePath(tmp: *const testing.TmpDir, buffer: []u8) ![:0]const u8 {
    const len = try tmp.dir.realPath(testing.io, buffer);
    const suffix = std.fs.path.sep_str ++ "数据.sqlite";
    const end = len + suffix.len;
    if (end >= buffer.len) return error.NameTooLong;
    @memcpy(buffer[len..end], suffix);
    buffer[end] = 0;
    return buffer[0..end :0];
}

fn scalar(conn: *Db, sql: [:0]const u8) !i64 {
    var stmt = try conn.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step());
    const n = switch (try stmt.column(0)) {
        .integer => |n| n,
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(!try stmt.step());
    return n;
}

test "bundled build options and WAL defaults" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try databasePath(&tmp, &buffer);
    try testing.expectError(error.CannotOpen, Db.openReadOnly(path));
    try testing.expectError(error.WalUnavailable, Db.open(":memory:"));
    var conn = try Db.open(path);
    defer conn.deinit();
    try testing.expectEqual(1, try scalar(&conn, "SELECT sqlite_version() = '3.54.1'"));
    try testing.expectEqual(1, try scalar(
        &conn,
        "SELECT sqlite_compileoption_used('THREADSAFE=2')",
    ));
    try testing.expectEqual(1, try scalar(&conn, "SELECT sqlite_compileoption_used('DQS=0')"));
    try testing.expectEqual(1, try scalar(
        &conn,
        "SELECT sqlite_compileoption_used('OMIT_LOAD_EXTENSION')",
    ));
    try testing.expectEqual(1, try scalar(
        &conn,
        "SELECT sqlite_compileoption_used('DEFAULT_WAL_SYNCHRONOUS=1')",
    ));
    try testing.expectEqual(1, try scalar(
        &conn,
        "SELECT journal_mode = 'wal' FROM pragma_journal_mode",
    ));
    try testing.expectEqual(1, try scalar(&conn, "PRAGMA synchronous"));
    try testing.expectEqual(1, try scalar(&conn, "PRAGMA foreign_keys"));
    try testing.expectError(error.InvalidSql, conn.prepare("SELECT \"not a string\""));
}

test "bound values are copied, preserve storage classes and can be reset" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var conn = try Db.open(try databasePath(&tmp, &buffer));
    defer conn.deinit();

    try testing.expectError(error.InvalidSql, conn.prepare("SELECT 1; SELECT 2"));
    try testing.expectError(error.InvalidSql, conn.prepare("SELECT 1\x00; SELECT 2"));
    var stmt = try conn.prepare("SELECT ?1, ?2, ?3, ?4, ?5; \n");
    defer stmt.deinit();
    try testing.expectError(error.NoRow, stmt.column(0));
    try testing.expectError(error.InvalidArgument, stmt.bind(0, .null_value));
    var text = "' OR 1=1 --\x00尾".*;
    var blob = [_]u8{ 0, 0xff, 3 };
    try stmt.bind(1, .{ .text = &text });
    try stmt.bind(2, .{ .blob = &blob });
    try stmt.bind(3, .{ .integer = std.math.minInt(i64) });
    try stmt.bind(4, .{ .real = 1.5 });
    try stmt.bind(5, .null_value);
    text[0] = 'x';
    blob[1] = 0;
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("' OR 1=1 --\x00尾", (try stmt.column(0)).text);
    try testing.expectEqualSlices(u8, &.{ 0, 0xff, 3 }, (try stmt.column(1)).blob);
    try testing.expectEqual(std.math.minInt(i64), (try stmt.column(2)).integer);
    try testing.expectEqual(1.5, (try stmt.column(3)).real);
    try testing.expect((try stmt.column(4)) == .null_value);
    try testing.expectError(error.InvalidArgument, stmt.column(5));
    try testing.expect(!try stmt.step());
    try testing.expectError(error.StatementDone, stmt.step());
    try stmt.reset();
    try stmt.bind(1, .{ .text = "" });
    try stmt.bind(2, .{ .blob = "" });
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("", (try stmt.column(0)).text);
    try testing.expectEqualSlices(u8, "", (try stmt.column(1)).blob);
    try testing.expect((try stmt.column(2)) == .null_value);
}

test "existing files retain rollback journaling and cannot be silently created" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try databasePath(&tmp, &buffer);
    try testing.expectError(error.InvalidArgument, Db.openExisting(":memory:", .read_write));
    try testing.expectError(error.CannotOpen, Db.openExisting(path, .read_write));
    try testing.expectError(error.FileNotFound, tmp.dir.openFile(testing.io, "数据.sqlite", .{}));
    {
        var db_file = try Db.open(path);
        defer db_file.deinit();
        try db_file.exec(
            \\PRAGMA journal_mode = DELETE;
            \\CREATE TABLE parent (id INTEGER PRIMARY KEY);
            \\CREATE TABLE child (pid INTEGER REFERENCES parent(id) ON DELETE CASCADE);
            \\INSERT INTO parent VALUES (7);
            \\INSERT INTO child VALUES (7), (7);
        );
    }
    try testing.expectError(error.WalUnavailable, Db.openReadOnly(path));
    {
        var writer = try Db.openExisting(path, .read_write);
        defer writer.deinit();
        try writer.exec("DELETE FROM parent WHERE id = 7");
        try testing.expectEqual(1, writer.changes());
        try testing.expectEqual(0, try scalar(&writer, "SELECT count(*) FROM child"));
        try writer.exec("DELETE FROM parent WHERE id = 7");
        try testing.expectEqual(0, writer.changes());
    }
    var reader = try Db.openExisting(path, .read_only);
    defer reader.deinit();
    try testing.expectError(error.ReadOnly, reader.exec("INSERT INTO parent VALUES (8)"));
    var mode = try reader.prepare("PRAGMA journal_mode");
    defer mode.deinit();
    try testing.expect(try mode.step());
    try testing.expectEqualStrings("delete", (try mode.column(0)).text);
}

test "transactions roll back callback and commit failures and preserve callback results" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var conn = try Db.open(try databasePath(&tmp, &buffer));
    defer conn.deinit();
    try conn.exec(
        \\CREATE TABLE parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE child (pid INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED);
    );
    const Body = struct {
        fn abort(tx: *Db) (db.Error || error{Canceled})!void {
            try tx.exec("INSERT INTO parent VALUES (1)");
            return error.Canceled;
        }

        fn invalidForeignKey(tx: *Db) db.Error!void {
            try tx.exec("INSERT INTO child VALUES (123)");
        }

        fn commit(tx: *Db, id: i64) db.Error!i64 {
            var stmt = try tx.prepare("INSERT INTO parent VALUES (?)");
            defer stmt.deinit();
            try stmt.bind(1, .{ .integer = id });
            _ = try stmt.step();
            return id;
        }

        fn endEarly(tx: *Db) db.Error!void {
            try tx.exec("INSERT INTO parent VALUES (5); COMMIT;");
        }

        fn nested(tx: *Db) (db.Error || error{Canceled})!void {
            try tx.exec("INSERT INTO parent VALUES (9)");
            try tx.tx(abort, .{});
        }

        fn autoRollback(tx: *Db) !void {
            var stmt = try tx.prepare("INSERT INTO parent VALUES (6)");
            defer stmt.deinit();
            try tx.exec("INSERT INTO parent VALUES (7)");
            try testing.expectError(
                error.Constraint,
                tx.exec("INSERT OR ROLLBACK INTO parent VALUES (7)"),
            );
            try testing.expectError(error.TransactionEnded, stmt.step());
            try testing.expectError(
                error.TransactionEnded,
                tx.exec("INSERT INTO parent VALUES (8)"),
            );
        }
    };
    try testing.expectError(error.Canceled, conn.tx(Body.abort, .{}));
    try testing.expectError(error.Constraint, conn.tx(Body.invalidForeignKey, .{}));
    try testing.expectError(error.SqlDenied, conn.tx(Body.endEarly, .{}));
    try testing.expectError(error.TransactionActive, conn.tx(Body.nested, .{}));
    try testing.expectError(error.TransactionEnded, conn.tx(Body.autoRollback, .{}));
    try testing.expectEqual(0, try scalar(&conn, "SELECT count(*) FROM parent"));
    try testing.expectEqual(0, try scalar(&conn, "SELECT count(*) FROM child"));
    try testing.expectEqual(42, try conn.tx(Body.commit, .{@as(i64, 42)}));
    try testing.expectEqual(42, try scalar(&conn, "SELECT id FROM parent"));
}

test "migrations upgrade in order, are atomic on failure, and do not rerun" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try databasePath(&tmp, &buffer);
    const v1 = "CREATE TABLE items (id INTEGER PRIMARY KEY); INSERT INTO items VALUES (42);";
    const v2 = "ALTER TABLE items ADD COLUMN quantity INTEGER NOT NULL DEFAULT 1;";
    const v3 = "UPDATE items SET quantity = quantity + 10;";
    {
        var conn = try Db.open(path);
        defer conn.deinit();
        try conn.migrate(&.{v1});
        try testing.expectEqual(1, try scalar(&conn, "PRAGMA user_version"));
    }
    {
        var conn = try Db.open(path);
        defer conn.deinit();
        try testing.expectError(error.InvalidSql, conn.migrate(&.{
            v1,
            v2,
            "UPDATE items SET quantity = 999; INSERT INTO missing VALUES (1);",
        }));
        try testing.expectEqual(1, try scalar(&conn, "PRAGMA user_version"));
        try testing.expectError(error.InvalidSql, conn.prepare("SELECT quantity FROM items"));
        try testing.expectEqual(42, try scalar(&conn, "SELECT id FROM items"));
        try conn.migrate(&.{ v1, v2, v3 });
    }
    var conn = try Db.open(path);
    defer conn.deinit();
    try conn.migrate(&.{ v1, v2, v3 });
    try testing.expectError(error.NewerSchema, conn.migrate(&.{v1}));
    try testing.expectEqual(3, try scalar(&conn, "PRAGMA user_version"));
    try testing.expectEqual(11, try scalar(&conn, "SELECT quantity FROM items"));
}

const Writer = struct {
    path: [:0]const u8,
    staged: std.Io.Event = .unset,
    finish: std.Io.Event = .unset,
    result: db.Error!void = {},

    fn run(self: *Writer) void {
        defer self.staged.set(testing.io);
        self.result = self.write();
    }

    fn write(self: *Writer) db.Error!void {
        var conn = try Db.open(self.path);
        defer conn.deinit();
        try conn.tx(insert, .{self});
    }

    fn insert(conn: *Db, self: *Writer) db.Error!void {
        try conn.exec("INSERT INTO items VALUES (3)");
        self.staged.set(testing.io);
        self.finish.waitUncancelable(testing.io);
    }
};

test "WAL writer commits while a separate read-only connection holds a snapshot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try databasePath(&tmp, &buffer);
    {
        var conn = try Db.open(path);
        defer conn.deinit();
        try conn.exec(
            \\CREATE TABLE items (id INTEGER PRIMARY KEY);
            \\INSERT INTO items VALUES (1), (2);
        );
    }
    var reader = try Db.openReadOnly(path);
    defer reader.deinit();
    try testing.expectError(error.ReadOnly, reader.exec("INSERT INTO items VALUES (0)"));

    var writer: Writer = .{ .path = path };
    var snapshot = try reader.prepare("SELECT id FROM items ORDER BY id");
    defer snapshot.deinit();
    try testing.expect(try snapshot.step());
    try testing.expectEqual(1, (try snapshot.column(0)).integer);
    {
        const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
        defer thread.join();
        defer writer.finish.set(testing.io);
        try writer.staged.waitTimeout(testing.io, .{
            .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake },
        });
        var fresh = try Db.openReadOnly(path);
        defer fresh.deinit();
        try testing.expectEqual(2, try scalar(&fresh, "SELECT count(*) FROM items"));
    }
    try writer.result;
    try testing.expect(try snapshot.step());
    try testing.expectEqual(2, (try snapshot.column(0)).integer);
    try testing.expect(!try snapshot.step());
    try testing.expectEqual(3, try scalar(&reader, "SELECT count(*) FROM items"));
}
