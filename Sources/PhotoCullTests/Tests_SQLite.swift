import Foundation
import PhotoCullCore

// Covers the thin wrapper over the vendored SQLite (Sources/CSQLite,
// Sources/PhotoCullCore/SQLiteDatabase.swift). Everything runs in a throwaway
// directory under `FileManager.temporaryDirectory` — no real library path, and
// nothing outside /tmp (scripts/check-all.sh points TMPDIR into its run root).
//
// The first check pins the SQLite version the binary actually links against to
// the version vendored in Sources/CSQLite/README.md: if the module ever resolved
// to Apple's system SQLite (or the amalgamation was replaced without updating
// the record), this fails loudly.

/// Version recorded in Sources/CSQLite/README.md.
private let vendoredSQLiteVersion = "3.55.0"

/// A connection handed to its own thread. The wrapper is deliberately not
/// Sendable (one connection per thread, see SQLiteDatabase.swift), so the test
/// states that ownership explicitly instead of relaxing the type.
private final class ThreadConnection: @unchecked Sendable {
    let db: SQLiteDatabase
    init(_ db: SQLiteDatabase) { self.db = db }
}

/// First column of the first row as an integer, read on `db`. Keeps the checks
/// below free of double-optionals in their messages.
private func scalarInt(_ db: SQLiteDatabase, _ sql: String) throws -> Int64 {
    let value: Int64? = try db.queryOne(sql) { $0.int64(at: 0) ?? -1 }
    return value ?? -1
}

func suiteSQLite() throws {
    func tempDatabasePath() -> (URL, String) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photocull-sqlite-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("state.db").path)
    }

    // The version linked into the binary, i.e. the vendored amalgamation.
    checkEqual(SQLiteDatabase.libraryVersion, vendoredSQLiteVersion,
               "linked SQLite is the vendored version")

    // MARK: open/create + configure()

    do {
        let (dir, path) = tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        check(!FileManager.default.fileExists(atPath: path), "database file absent before open")

        let db = try SQLiteDatabase(path: path)
        try db.configure()
        check(FileManager.default.fileExists(atPath: path), "open creates the database file")
        checkEqual(try db.journalMode(), "wal", "journal_mode is WAL")
        checkEqual(try scalarInt(db, "PRAGMA foreign_keys"), 1,
                   "foreign_keys pragma is on")
        checkEqual(try scalarInt(db, "PRAGMA busy_timeout"), 5000,
                   "busy_timeout is 5000 ms")
        checkEqual(try db.userVersion(), 0, "fresh database has user_version 0")

        // Foreign keys are enforced, not just reported.
        try db.execute("""
            CREATE TABLE parent (id INTEGER PRIMARY KEY);
            CREATE TABLE child (id INTEGER PRIMARY KEY, parent_id INTEGER NOT NULL
                                REFERENCES parent(id));
            """)
        var rejected = false
        do {
            try db.execute("INSERT INTO child (id, parent_id) VALUES (1, 999)")
        } catch let error as SQLiteError {
            rejected = true
            // SQLITE_CONSTRAINT is 19; the extended code names the rule.
            checkEqual(error.code, 19, "orphan insert fails with SQLITE_CONSTRAINT")
            check(error.extendedCode != error.code, "constraint reports an extended code")
        }
        check(rejected, "foreign key violation is enforced")
        db.close()
    }

    // MARK: bind/read round-trip for every type

    do {
        let (dir, path) = tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try SQLiteDatabase(path: path)
        try db.configure()
        try db.execute("""
            CREATE TABLE vals (id INTEGER PRIMARY KEY, i INTEGER, d REAL, s TEXT,
                               b BLOB, maybe TEXT);
            """)

        let int64Value = Int64.min
        let realValue = -1234.5678
        // Combining marks, non-BMP emoji and an embedded NUL: text is bound and
        // read by byte length, so none of these may be truncated.
        let textValue = "héllo 世界 📷 e\u{301}\u{0}tail"
        let blobValue = Data([0x00, 0x01, 0xFE, 0xFF, 0x7F, 0x00])

        try db.transaction {
            let statement = try db.prepare("""
                INSERT INTO vals (i, d, s, b, maybe)
                VALUES (:i, :d, :s, :b, :maybe)
                """)
            checkEqual(statement.index(ofParameter: ":s") ?? -1, 3, "named parameter index")
            try statement.bindInt64(int64Value, named: ":i")
            try statement.bindDouble(realValue, named: ":d")
            // Index and name binding, and both value APIs, are all exercised.
            try statement.bindText(textValue, at: 3)
            try statement.bindBlob(blobValue, named: ":b")
            try statement.bindNull(named: ":maybe")
            checkEqual(try statement.step(), .done, "insert completes")
            checkEqual(db.changes, 1, "one row inserted")
            check(db.lastInsertRowID == 1, "last_insert_rowid is the new row")
        }

        let row = try db.queryOne("SELECT i, d, s, b, maybe FROM vals WHERE id = 1") {
            ($0.value(at: 0), $0.value(at: 1), $0.value(at: 2), $0.value(at: 3), $0.isNull(at: 4))
        }
        checkEqual(row?.0, .integer(int64Value), "Int64 round-trip")
        checkEqual(row?.1, .real(realValue), "Double round-trip")
        checkEqual(row?.2, .text(textValue), "unicode text round-trip")
        checkEqual(row?.3, .blob(blobValue), "blob round-trip")
        checkEqual(row?.4, true, "bound nil reads back as NULL")

        // Typed accessors, and an empty blob that must not collapse to NULL.
        let row2 = try db.queryOne("SELECT i, d, s, maybe FROM vals WHERE id = 1") {
            ($0.int64(at: 0), $0.double(at: 1), $0.text(at: 2), $0.text(at: 3),
             $0.int64(at: 3))
        }
        checkEqual(row2?.0, int64Value, "int64(at:)")
        checkEqual(row2?.1, realValue, "double(at:)")
        checkEqual(row2?.2, textValue, "text(at:)")
        checkEqual(row2?.3, nil, "text(at:) is nil for NULL")
        checkEqual(row2?.4, nil, "int64(at:) is nil for NULL")

        let emptyBlob = try db.prepare("INSERT INTO vals (b) VALUES (?)")
        try emptyBlob.bind(.blob(Data()), at: 1)
        checkEqual(try emptyBlob.step(), .done, "empty blob inserts")
        let readBack = try db.queryOne("SELECT b FROM vals WHERE id = \(db.lastInsertRowID)") {
            ($0.isNull(at: 0), $0.blob(at: 0))
        }
        checkEqual(readBack?.0, false, "empty blob is not NULL")
        checkEqual(readBack?.1, Data(), "empty blob round-trip")

        // Column metadata and a reusable statement.
        let select = try db.prepare("SELECT id FROM vals")
        checkEqual(select.columnCount, 1, "one result column")
        checkEqual(select.columnName(at: 0), "id", "column name")
        checkEqual(try select.step(), .row, "first row")
        select.reset()
        checkEqual(try select.step(), .row, "reset() steps from the first row again")
    }

    // MARK: transactions

    do {
        let (dir, path) = tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try SQLiteDatabase(path: path)
        try db.configure()
        try db.execute("CREATE TABLE counter (v INTEGER NOT NULL)")

        try db.transaction {
            try db.execute("INSERT INTO counter VALUES (1)")
            try db.execute("INSERT INTO counter VALUES (2)")
        }
        checkEqual(try scalarInt(db, "SELECT COUNT(*) FROM counter"), 2,
                   "committed transaction is visible")

        struct Rollback: Error {}
        var threw = false
        do {
            try db.transaction {
                try db.execute("INSERT INTO counter VALUES (3)")
                throw Rollback()
            }
        } catch is Rollback {
            threw = true
        }
        check(threw, "body error propagates out of transaction")
        checkEqual(try scalarInt(db, "SELECT COUNT(*) FROM counter"), 2,
                   "rolled-back insert is gone")

        // A deferred transaction rolls back the same way.
        do {
            try db.transaction(immediate: false) {
                try db.execute("INSERT INTO counter VALUES (4)")
                throw Rollback()
            }
        } catch is Rollback {}
        checkEqual(try scalarInt(db, "SELECT COUNT(*) FROM counter"), 2,
                   "deferred transaction rolls back too")
    }

    // MARK: user_version

    do {
        let (dir, path) = tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let db = try SQLiteDatabase(path: path)
            try db.configure()
            try db.setUserVersion(7)
            checkEqual(try db.userVersion(), 7, "user_version round-trip")
        }
        let reopened = try SQLiteDatabase(path: path)
        checkEqual(try reopened.userVersion(), 7, "user_version persists across connections")
    }

    // MARK: a second connection sees committed data only

    do {
        let (dir, path) = tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try SQLiteDatabase(path: path)
        try first.configure()
        try first.execute("CREATE TABLE notes (body TEXT NOT NULL)")

        let second = try SQLiteDatabase(path: path)
        try second.configure()
        checkEqual(try second.journalMode(), "wal", "second connection is in WAL mode")

        try first.execute("INSERT INTO notes VALUES ('committed')")
        checkEqual(try scalarInt(second, "SELECT COUNT(*) FROM notes"), 1,
                   "second connection sees committed data")

        // Uncommitted work is invisible to the other connection, and becomes
        // visible on COMMIT — WAL readers do not block a writer.
        do {
            try first.transaction {
                try first.execute("INSERT INTO notes VALUES ('pending')")
                checkEqual(try scalarInt(second, "SELECT COUNT(*) FROM notes"), 1,
                           "uncommitted row is invisible to the other connection")
            }
        }
        checkEqual(try scalarInt(second, "SELECT COUNT(*) FROM notes"), 2,
                   "commit becomes visible to the other connection")
    }

    // MARK: busy_timeout makes a second writer wait

    do {
        let (dir, path) = tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = try SQLiteDatabase(path: path)
        try writer.configure()
        try writer.execute("CREATE TABLE writes (source TEXT NOT NULL)")
        let waiter = try SQLiteDatabase(path: path)
        try waiter.configure()

        let holder = ThreadConnection(writer)
        let began = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let holdError = LockedBox<String?>(nil)
        Thread.detachNewThread {
            do {
                try holder.db.transaction {
                    try holder.db.execute("INSERT INTO writes VALUES ('holder')")
                    began.signal()
                    Thread.sleep(forTimeInterval: 0.3)
                }
            } catch {
                holdError.update { $0 = "\(error)" }
                began.signal()
            }
            finished.signal()
        }

        checkEqual(began.wait(timeout: .now() + 5), .success, "first writer started")
        let start = Date()
        var waitedError: String?
        do {
            try waiter.execute("INSERT INTO writes VALUES ('waiter')")
        } catch {
            waitedError = "\(error)"
        }
        let elapsed = Date().timeIntervalSince(start)
        finished.wait()

        if let holdError = holdError.snapshot() {
            check(false, "first writer failed: \(holdError)")
        }
        if let waitedError {
            check(false, "second writer hit an error instead of waiting: \(waitedError)")
        }
        check(elapsed >= 0.15, "second writer waited for the first transaction (waited \(elapsed)s)")
        checkEqual(try scalarInt(waiter, "SELECT COUNT(*) FROM writes"), 2,
                   "both writers landed their rows")
    }

    // MARK: errors

    do {
        let (dir, path) = tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try SQLiteDatabase(path: path)
        try db.configure()

        var badSQL: SQLiteError?
        do {
            try db.execute("SELEC nonsense")
        } catch let error as SQLiteError {
            badSQL = error
        }
        // SQLITE_ERROR is 1.
        checkEqual(badSQL?.code, 1, "bad SQL surfaces SQLITE_ERROR")
        check(!(badSQL?.message ?? "").isEmpty, "error carries SQLite's message")

        var badStatement: SQLiteError?
        do {
            _ = try db.prepare("SELECT * FROM no_such_table")
        } catch let error as SQLiteError {
            badStatement = error
        }
        checkEqual(badStatement?.code, 1, "prepare of a missing table surfaces SQLITE_ERROR")
        check((badStatement?.message ?? "").contains("no_such_table"),
              "prepare error names the table")

        // Bound values never leak into the message: a UNIQUE violation with a
        // secret value must not repeat the value back.
        try db.execute("CREATE TABLE secrets (v TEXT NOT NULL UNIQUE)")
        let secret = "correct-horse-battery-staple"
        try db.execute("INSERT INTO secrets VALUES ('\(secret)')")
        let duplicate = try db.prepare("INSERT INTO secrets VALUES (?)")
        var unique: SQLiteError?
        do {
            try duplicate.bind(.text(secret), at: 1)
            _ = try duplicate.step()
        } catch let error as SQLiteError {
            unique = error
        }
        // SQLITE_CONSTRAINT is 19.
        checkEqual(unique?.code, 19, "duplicate value surfaces SQLITE_CONSTRAINT")
        check(!(unique?.message ?? "").contains(secret), "error message omits bound values")

        // A closed connection reports misuse rather than crashing (API armor).
        db.close()
        var closed: SQLiteError?
        do {
            try db.execute("SELECT 1")
        } catch let error as SQLiteError {
            closed = error
        }
        // SQLITE_MISUSE is 21.
        checkEqual(closed?.code, 21, "using a closed connection surfaces SQLITE_MISUSE")
    }
}
