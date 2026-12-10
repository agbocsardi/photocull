import CSQLite
import Foundation

// A thin typed layer over the vendored SQLite (Sources/CSQLite). It exists so
// schema code reads as Swift instead of pointer juggling, not to hide SQL:
// SQL is written as text, statements are prepared and bound with real types,
// and every failure surfaces as a typed SQLiteError.
//
// Threading. SQLite itself is compiled SQLITE_THREADSAFE=1 (serialized), but a
// connection here is opened with SQLITE_OPEN_NOMUTEX: one connection is meant
// for one thread at a time, so we do not pay for a per-statement mutex we would
// only ever hold uncontended. This is deliberate and matches how the store will
// be used — one connection per thread/role, concurrency *between* connections
// through WAL and busy_timeout, never a connection shared across threads.
// Consequently SQLiteDatabase is not Sendable and must not be captured by an
// escaping @Sendable closure. If a shared connection is ever needed, open it
// with SQLITE_OPEN_FULLMUTEX (and still keep multi-statement transitions in one
// `transaction` call, which serialized SQLite does not make atomic).
//
// PRAGMAs are per connection: every connection created for a store must call
// `configure()` (WAL journal mode, synchronous=NORMAL, foreign keys, busy
// timeout) before use.

/// A SQLite result code plus the extended (sub)code, and SQLite's message.
/// Bound values are never part of the message: SQLite does not echo them.
public struct SQLiteError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Primary result code, e.g. `SQLITE_ERROR` (1) or `SQLITE_BUSY` (5).
    public let code: Int32
    /// Extended result code, e.g. `SQLITE_CONSTRAINT_UNIQUE`; equals `code`
    /// when SQLite reported no extended code.
    public let extendedCode: Int32
    /// SQLite's own message, e.g. `no such table: sessions`.
    public let message: String

    public init(code: Int32, extendedCode: Int32? = nil, message: String) {
        self.code = code & 0xFF
        self.extendedCode = extendedCode ?? code
        self.message = message
    }

    public var description: String { "SQLite error \(extendedCode): \(message)" }
}

/// One value of one row: what `bind` accepts and what `value(at:)` returns.
public enum SQLiteValue: Equatable, Sendable {
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
    case null
}

/// `SQLITE_TRANSIENT`: SQLite copies the bound bytes, so the Swift buffer can go.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// An open SQLite connection. Closes itself (and any statements it still has)
/// on deinit; `close()` makes that explicit.
public final class SQLiteDatabase {
    /// The SQLite version actually linked into the binary. Asserted against the
    /// version recorded in Sources/CSQLite/README.md by the SQLite suite, which
    /// is what proves the vendored copy is used and not a system library.
    public static var libraryVersion: String { String(cString: sqlite3_libversion()) }

    fileprivate private(set) var handle: OpaquePointer?

    /// Opens `path`, creating the file if needed. `SQLITE_OPEN_NOMUTEX` pairs
    /// with "one connection per thread at a time" (see the note at the top).
    public convenience init(path: String) throws {
        try self.init(path: path,
                      flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX)
    }

    /// Opens an existing database read-only: no file is created and nothing is
    /// written (no migration, no journal-mode switch).
    public static func openReadOnly(path: String) throws -> SQLiteDatabase {
        try SQLiteDatabase(path: path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX)
    }

    /// Opens (creating if needed) `path`, refusing it when any component of
    /// the path is a symlink (`SQLITE_OPEN_NOFOLLOW`); pass a canonical path.
    public static func openNoFollow(path: String) throws -> SQLiteDatabase {
        try SQLiteDatabase(path: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
            | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW)
    }

    public init(path: String, flags: Int32) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let opened = db else {
            // sqlite3_open_v2 hands back a handle even when it fails, so its
            // message (e.g. "unable to open database file") is available.
            let error = SQLiteError(rc: rc, db: db)
            if let db { sqlite3_close_v2(db) }
            throw error
        }
        handle = opened
    }

    deinit { close() }

    /// Closes the connection. Safe to call twice. Statements still alive keep
    /// the underlying database open until they deinit (`sqlite3_close_v2`).
    public func close() {
        guard let db = handle else { return }
        handle = nil
        sqlite3_close_v2(db)
    }

    /// Runs one or more statements and discards any result rows. Used for DDL,
    /// plain `INSERT`/`UPDATE`, and PRAGMAs whose result is not needed.
    public func execute(_ sql: String) throws {
        let db = try openHandle()
        var message: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &message)
        defer { if let message { sqlite3_free(message) } }
        guard rc == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? String(cString: sqlite3_errstr(rc))
            throw SQLiteError(rc: rc, db: db, message: text)
        }
    }

    /// Prepares one statement. Empty SQL, or SQL with a second statement after
    /// the first, is rejected rather than silently truncated.
    public func prepare(_ sql: String) throws -> SQLiteStatement {
        let db = try openHandle()
        return try sql.withCString { text in
            var stmt: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v2(db, text, -1, &stmt, &tail)
            guard rc == SQLITE_OK else {
                if let stmt { sqlite3_finalize(stmt) }
                throw SQLiteError(rc: rc, db: db)
            }
            guard let prepared = stmt else {
                throw SQLiteError(code: SQLITE_MISUSE, message: "no statement in SQL")
            }
            // Anything but whitespace and comments after the first statement.
            var extra: OpaquePointer?
            let tailRC = tail.map { sqlite3_prepare_v2(db, $0, -1, &extra, nil) } ?? SQLITE_OK
            if extra != nil || tailRC != SQLITE_OK {
                if let extra { sqlite3_finalize(extra) }
                sqlite3_finalize(prepared)
                throw SQLiteError(code: SQLITE_MISUSE, message: "prepare takes a single statement")
            }
            return SQLiteStatement(database: self, handle: prepared)
        }
    }

    /// Convenience for a statement that yields at most one row.
    /// Returns nil when the query produced no row.
    public func queryOne<T>(_ sql: String,
                            _ read: (SQLiteStatement) throws -> T) throws -> T? {
        let statement = try prepare(sql)
        guard try statement.step() == .row else { return nil }
        return try read(statement)
    }

    /// Runs `body` inside `BEGIN IMMEDIATE` (the default: take the write lock up
    /// front, so a read-then-write race becomes a busy wait instead of a failed
    /// upgrade) and commits on success. The body's error rolls back and is
    /// rethrown. Throws `SQLiteError` if `BEGIN`, `COMMIT` or `ROLLBACK` itself
    /// fails — hence `throws`, not `rethrows`.
    ///
    /// Transactions do not nest: the body must not call this again.
    public func transaction<T>(immediate: Bool = true, _ body: () throws -> T) throws -> T {
        try execute(immediate ? "BEGIN IMMEDIATE" : "BEGIN")
        let result: T
        do {
            result = try body()
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        do {
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        return result
    }

    /// Applies the per-connection settings docs/ARCHITECTURE.md §2 requires.
    /// Call once on every new connection, before any statement.
    public func configure(busyTimeoutMilliseconds: Int32 = 5000) throws {
        // WAL is a database property (it persists in the file), but the pragma
        // must run per connection to switch a plain-journal database over.
        // The timeout comes first so switching to WAL waits out another
        // connection's lock instead of failing with SQLITE_BUSY.
        try execute("PRAGMA busy_timeout=\(busyTimeoutMilliseconds)")
        let mode = try queryOne("PRAGMA journal_mode=WAL") { $0.text(at: 0) ?? "" }
        guard mode?.lowercased() == "wal" else {
            throw SQLiteError(code: SQLITE_ERROR,
                              message: "could not enable WAL (journal mode: \(mode ?? "unknown"))")
        }
        // WAL + NORMAL: a commit survives a process crash, and only an OS crash
        // can lose the last transactions. The architecture's durability choice.
        try execute("PRAGMA synchronous=NORMAL")
        try execute("PRAGMA foreign_keys=ON")
    }

    /// The database's journal mode, e.g. `"wal"`. Reads the pragma rather than
    /// assuming `configure()` succeeded.
    public func journalMode() throws -> String {
        try queryOne("PRAGMA journal_mode") { $0.text(at: 0) ?? "" } ?? ""
    }

    /// `PRAGMA user_version`: the schema-migration counter (docs §2).
    public func userVersion() throws -> Int32 {
        try queryOne("PRAGMA user_version") { Int32($0.int64(at: 0) ?? 0) } ?? 0
    }

    public func setUserVersion(_ version: Int32) throws {
        precondition(version >= 0, "user_version is a non-negative schema counter")
        try execute("PRAGMA user_version = \(version)")
    }

    /// Number of rows changed by the most recent INSERT/UPDATE/DELETE.
    public var changes: Int32 {
        guard let db = handle else { return 0 }
        return sqlite3_changes(db)
    }

    /// Row id of the most recent successful INSERT.
    public var lastInsertRowID: Int64 {
        guard let db = handle else { return 0 }
        return sqlite3_last_insert_rowid(db)
    }

    private func openHandle() throws -> OpaquePointer {
        guard let db = handle else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "database is closed")
        }
        return db
    }
}

/// A prepared statement. Holds its database open for as long as it lives, so it
/// cannot outlive the connection it belongs to.
public final class SQLiteStatement {
    /// Keeps the connection alive while the statement exists.
    private let database: SQLiteDatabase
    private var handle: OpaquePointer?

    fileprivate init(database: SQLiteDatabase, handle: OpaquePointer) {
        self.database = database
        self.handle = handle
    }

    deinit {
        if let stmt = handle { sqlite3_finalize(stmt) }
    }

    /// Result of `step()`: a row is available, or the statement is finished.
    public enum Step: Equatable, Sendable { case row, done }

    /// Advances to the next row, or reports that there are none left.
    public func step() throws -> Step {
        let stmt = try openHandle()
        let rc = sqlite3_step(stmt)
        switch rc {
        case SQLITE_ROW: return .row
        case SQLITE_DONE: return .done
        default: throw SQLiteError(rc: rc, db: sqlite3_db_handle(stmt))
        }
    }

    /// Rewinds for another run. Bindings are kept; the previous run's error (if
    /// any) was already thrown by `step()`, so its code is not repeated here.
    public func reset() {
        guard let stmt = handle else { return }
        sqlite3_reset(stmt)
    }

    /// Drops all bound values, so the next run binds from scratch.
    public func clearBindings() {
        guard let stmt = handle else { return }
        sqlite3_clear_bindings(stmt)
        sqlite3_reset(stmt)
    }

    public var bindParameterCount: Int32 {
        handle.map(sqlite3_bind_parameter_count) ?? 0
    }

    /// 1-based index of a `:name` / `@name` / `$name` parameter, or nil.
    public func index(ofParameter name: String) -> Int32? {
        guard let stmt = handle else { return nil }
        let index = sqlite3_bind_parameter_index(stmt, name)
        return index == 0 ? nil : index
    }

    public var columnCount: Int32 {
        handle.map(sqlite3_column_count) ?? 0
    }

    public func columnName(at index: Int32) -> String {
        guard let stmt = handle, let name = sqlite3_column_name(stmt, index) else { return "" }
        return String(cString: name)
    }

    // MARK: Binding (indices are 1-based, as in SQLite)

    public func bind(_ value: SQLiteValue, at index: Int32) throws {
        let stmt = try openHandle()
        let rc: Int32
        switch value {
        case .integer(let number):
            rc = sqlite3_bind_int64(stmt, index, number)
        case .real(let number):
            rc = sqlite3_bind_double(stmt, index, number)
        case .text(let string):
            rc = string.withCString {
                sqlite3_bind_text64(stmt, index, $0, sqlite3_uint64(string.utf8.count),
                                    sqliteTransient, UInt8(SQLITE_UTF8))
            }
        case .blob(let data):
            // An empty Data has no base address; SQLite would read a null
            // pointer as NULL instead of a zero-length blob.
            rc = data.isEmpty ? sqlite3_bind_zeroblob(stmt, index, 0)
                              : data.withUnsafeBytes {
                                    sqlite3_bind_blob64(stmt, index, $0.baseAddress,
                                                        sqlite3_uint64(data.count), sqliteTransient)
                                }
        case .null:
            rc = sqlite3_bind_null(stmt, index)
        }
        guard rc == SQLITE_OK else { throw SQLiteError(rc: rc, db: sqlite3_db_handle(stmt)) }
    }

    /// Binds by parameter name (`:stem`, `@stem`, `$stem`).
    public func bind(_ value: SQLiteValue, named name: String) throws {
        try bind(value, at: try parameterIndex(name))
    }

    // Typed conveniences, named like SQLite's own C API so an untyped literal
    // can never bind as the wrong type (sqlite3_bind_int64 vs _double).

    public func bindInt64(_ value: Int64, at index: Int32) throws {
        try bind(.integer(value), at: index)
    }

    public func bindInt64(_ value: Int64, named name: String) throws {
        try bind(.integer(value), named: name)
    }

    public func bindDouble(_ value: Double, at index: Int32) throws {
        try bind(.real(value), at: index)
    }

    public func bindDouble(_ value: Double, named name: String) throws {
        try bind(.real(value), named: name)
    }

    public func bindText(_ value: String, at index: Int32) throws {
        try bind(.text(value), at: index)
    }

    public func bindText(_ value: String, named name: String) throws {
        try bind(.text(value), named: name)
    }

    public func bindBlob(_ value: Data, at index: Int32) throws {
        try bind(.blob(value), at: index)
    }

    public func bindBlob(_ value: Data, named name: String) throws {
        try bind(.blob(value), named: name)
    }

    public func bindNull(at index: Int32) throws {
        try bind(.null, at: index)
    }

    public func bindNull(named name: String) throws {
        try bind(.null, named: name)
    }

    // MARK: Reading a row (indices are 0-based, as in SQLite)

    public func isNull(at index: Int32) -> Bool {
        guard let stmt = handle else { return true }
        return sqlite3_column_type(stmt, index) == SQLITE_NULL
    }

    public func value(at index: Int32) -> SQLiteValue {
        guard let stmt = handle else { return .null }
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(stmt, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, index))
        case SQLITE_TEXT: return .text(text(at: index) ?? "")
        case SQLITE_BLOB: return .blob(blob(at: index) ?? Data())
        default: return .null
        }
    }

    public func int64(at index: Int32) -> Int64? {
        guard let stmt = handle, sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    public func double(at index: Int32) -> Double? {
        guard let stmt = handle, sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    /// The column as UTF-8 text; nil for NULL. Bytes are copied with their
    /// length, so embedded NULs survive.
    public func text(at index: Int32) -> String? {
        guard let stmt = handle, sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let bytes = sqlite3_column_text(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    /// The column as bytes; nil for NULL (an empty blob is not NULL).
    public func blob(at index: Int32) -> Data? {
        guard let stmt = handle, sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        // blob before bytes, the order SQLite documents as safe.
        let bytes = sqlite3_column_blob(stmt, index)
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let bytes else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private func openHandle() throws -> OpaquePointer {
        guard let stmt = handle else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "statement is finalized")
        }
        // A closed connection lingers as a zombie while statements live; using
        // one then would run on it and mask real errors as SQLITE_MISUSE.
        guard database.handle != nil else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "database is closed")
        }
        return stmt
    }

    private func parameterIndex(_ name: String) throws -> Int32 {
        guard let index = index(ofParameter: name) else {
            throw SQLiteError(code: SQLITE_RANGE,
                              message: "no bind parameter named \(name)")
        }
        return index
    }
}

private extension SQLiteError {
    /// Builds an error from a failed call's result code and the connection it
    /// failed on, preferring SQLite's message and extended code.
    init(rc: Int32, db: OpaquePointer?, message: String? = nil) {
        let text = message
            ?? db.map { String(cString: sqlite3_errmsg($0)) }
            ?? String(cString: sqlite3_errstr(rc))
        let extended = db.map { sqlite3_extended_errcode($0) } ?? rc
        self.init(code: rc, extendedCode: extended, message: text)
    }
}
