import Foundation

// RemoteClientStore.swift — the Mac's private Home Server client state
// (docs/ARCHITECTURE.md §4.2).
//
// One SQLite WAL database inside the client root holds the four tables the
// offline client needs: what was ingested into the spool, what the server has
// acknowledged, the change outbox and the derived preview/original cache index.
// Photo bytes never live in the database: they are plain files under
// `spool/<session-id>/` and `cache/previews|originals/`, and every row keeps the
// relative path plus the `(size, mtime_ns, sha256)` identity of its file, so a
// row whose file was moved, tampered with or deleted is detectable by the code
// that opens it.
//
// Layout (default root: `~/Library/Caches/PhotoCull/remote/<mode>/`):
//
//   client.db          spool_sessions, spool_files, outbox, cache_index
//   spool/<id>/        temporary SD card copies awaiting server verification
//   cache/previews/    open-session 2048 px previews
//   cache/originals/   bounded LRU cache of full-res JPGs
//
// Nothing here reads or writes a library: the root is a throwaway cache folder,
// and `defaultRoot(mode:)` refuses fixture runs (nil) and scopes DEV and REAL
// apart so a development client can never see the installed app's spool.
//
// Threading. Unlike LibraryStore, this store is shared: the ingest, uploader and
// UI paths all reach one client database in the app. It therefore owns one
// connection behind an NSLock (`@unchecked Sendable`), and every public method
// holds the lock for its whole statement or transaction. Things that read a
// file's bytes are deliberately *not* here — they belong to the caller, outside
// the lock — so the lock is only ever held for SQLite work.

// MARK: - Records

/// Which member of a photo pair a spool file is (`'jpg'` | `'raw'`).
public enum RemoteSpoolFileKind: String, Sendable, CaseIterable {
    case jpg, raw
}

/// Where a spool file stands: still on the Mac (`pending`), verified on the
/// server (`uploaded`), or gone from the spool because it is no longer needed
/// (a verified RAW is deleted immediately; a verified JPG moves to the cache).
public enum RemoteSpoolFileState: String, Sendable, CaseIterable {
    case pending, uploaded, evicted
}

/// Which cache a `cache_index` row describes (`'preview'` | `'original'`).
public enum RemoteCacheKind: String, Sendable, CaseIterable {
    case preview, original

    /// The folder under `cache/` this kind's files live in. Public because the
    /// client that fetches and evicts those bytes records their `rel_path`
    /// relative to `cache/`.
    public var directoryName: String {
        switch self {
        case .preview: return "previews"
        case .original: return "originals"
        }
    }
}

/// One row of `spool_sessions`: a shoot copied off an SD card.
public struct RemoteSpoolSession: Sendable, Equatable {
    public var id: String
    /// `YYYY-MM-DD` or `undated`, as the server will store it.
    public var date: String
    /// Unix ms.
    public var createdAt: Int64
    /// True once `POST /api/uploads/sessions` succeeded for this session.
    public var registered: Bool
    /// Why uploads for this session are paused (a missing or tampered spool
    /// file), or nil while it is healthy.
    public var pausedError: String?

    public init(id: String, date: String, createdAt: Int64,
                registered: Bool = false, pausedError: String? = nil) {
        self.id = id
        self.date = date
        self.createdAt = createdAt
        self.registered = registered
        self.pausedError = pausedError
    }
}

/// The ingest-time description of one file to copy into the spool. `init`
/// normalizes nothing; the store uppercases the stem, as the rest of the
/// codebase does, so `(session, stem, kind)` is one key.
public struct RemoteSpoolFileInput: Sendable, Equatable {
    /// UPPERCASED by the store.
    public var stem: String
    public var kind: RemoteSpoolFileKind
    /// The file's name on disk, e.g. `DSCF2771.JPG`.
    public var name: String
    /// The destination relative to `spool/`, e.g. `<session-id>/DSCF2771.JPG`.
    public var relPath: String
    public var size: Int64
    public var mtimeNS: Int64
    /// SHA-256 computed while copying (hex, lowercase).
    public var sha256: String

    public init(stem: String, kind: RemoteSpoolFileKind, name: String, relPath: String,
                size: Int64, mtimeNS: Int64, sha256: String) {
        self.stem = stem
        self.kind = kind
        self.name = name
        self.relPath = relPath
        self.size = size
        self.mtimeNS = mtimeNS
        self.sha256 = sha256
    }
}

/// One row of `spool_files`.
public struct RemoteSpoolFile: Sendable, Equatable {
    public var sessionID: String
    /// UPPERCASED stem.
    public var stem: String
    public var kind: RemoteSpoolFileKind
    public var name: String
    /// Relative to `spool/`.
    public var relPath: String
    public var size: Int64
    public var mtimeNS: Int64
    public var sha256: String
    public var state: RemoteSpoolFileState
    /// True once the Mac-rendered 2048 px preview for this stem was uploaded.
    public var previewUploaded: Bool
}

/// One row of `outbox`: a cull/edit change the server has not acknowledged yet.
public struct RemoteOutboxChange: Sendable, Equatable {
    public var sessionID: String
    /// UPPERCASED stem.
    public var stem: String
    public var field: SessionField
    /// The value as the server's `POST /api/sessions/{id}/changes` expects it.
    public var valueJSON: String
    /// Unix ms; the server's LWW stamp, and what `deleteChanges` matches on.
    public var at: Int64
}

/// One row of `cache_index`: a cached preview or full-res JPG.
public struct RemoteCacheEntry: Sendable, Equatable {
    public var kind: RemoteCacheKind
    public var sessionID: String
    /// UPPERCASED stem.
    public var stem: String
    /// Relative to `cache/`, e.g. `originals/<session-id>/DSCF2771.JPG`.
    public var relPath: String
    public var size: Int64
    public var mtimeNS: Int64
    public var sha256: String
    /// The HTTP ETag the bytes were fetched with (or the upload's manifest hash).
    public var etag: String
    /// Unix ms; the LRU order `evictLRU` uses.
    public var lastAccessed: Int64
}

// MARK: - Errors

public enum RemoteClientStoreError: Error, Equatable, Sendable {
    /// The database was written by a newer build than this one.
    case schemaTooNew(found: Int32, supported: Int32)
    /// `createSpoolSession` for an id that already exists.
    case duplicateSpoolSession(String)
    case spoolSessionNotFound(String)
    case spoolFileNotFound(sessionID: String, stem: String, kind: RemoteSpoolFileKind)
    /// A value outside its documented range, or a path that must stay inside
    /// the client root (`spool/`, `cache/`), was passed in.
    case invalidValue(String)
}

// MARK: - Store

public final class RemoteClientStore: @unchecked Sendable {
    /// `PRAGMA user_version` this build writes and understands.
    public static let schemaVersion: Int32 = 1

    /// `~/Library/Caches/PhotoCull/remote/<mode>`, or nil where there is no
    /// client database at all (fixture runs: they are disposable and never
    /// talk to a home server).
    public static func defaultRoot(mode: LibraryMode) -> URL? {
        switch mode {
        case .fixture:
            return nil
        case .dev:
            return URL(fileURLWithPath: NSHomeDirectory() + "/Library/Caches/PhotoCull/remote/dev",
                       isDirectory: true)
        case .real:
            return URL(fileURLWithPath: NSHomeDirectory() + "/Library/Caches/PhotoCull/remote/real",
                       isDirectory: true)
        }
    }

    public static func nowMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    public let rootURL: URL
    /// `<root>/client.db`.
    public let databasePath: String
    /// `<root>/spool/` — the files copied off the SD card.
    public var spoolURL: URL { rootURL.appendingPathComponent("spool", isDirectory: true) }
    /// `<root>/cache/` — the parent of every `cache_index.rel_path`.
    public var cacheURL: URL { rootURL.appendingPathComponent("cache", isDirectory: true) }

    /// `cache/previews/` or `cache/originals/`.
    public func cacheDirectory(for kind: RemoteCacheKind) -> URL {
        cacheURL.appendingPathComponent(kind.directoryName, isDirectory: true)
    }

    private let db: SQLiteDatabase
    private let lock = NSLock()
    /// realpath of `rootURL`, the anchor `requireRealDirectory` pins from.
    private let canonicalRoot: String

    public convenience init(root: String, mode: LibraryMode = LibraryMode.current) throws {
        try self.init(root: URL(fileURLWithPath: root, isDirectory: true), mode: mode)
    }

    /// Opens (creating if needed) `client.db` and its folders, and brings the
    /// schema up to `schemaVersion`.
    ///
    /// Like `LibraryStore`, the root is judged after realpath before anything
    /// is written (never into the real library or config), and what lies
    /// beneath it must be the root's own entries: `spool`, `cache` and its
    /// subfolders are pinned as real directories and SQLite opens the canonical
    /// `client.db` with `SQLITE_OPEN_NOFOLLOW`. `mode` names whose root this
    /// is: a root resolving into another mode's client root is refused.
    public init(root: URL, mode: LibraryMode = LibraryMode.current) throws {
        // Judged before anything is created (dangling links followed), as
        // `LibraryMode.requireSafeDevRoot` does for the dev root.
        guard !LibraryMode.mayOverlapRealData(root.path) else {
            throw RemoteClientStoreError.invalidValue("client root resolves into real data: \(root.path)")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let canonicalRoot = LibraryMode.canonical(root.path) else {
            throw finalizePOSIX("realpath \(root.path)")
        }
        guard !LibraryMode.mayOverlapRealData(canonicalRoot) else {
            throw RemoteClientStoreError.invalidValue("client root resolves into real data: \(root.path)")
        }
        // Each mode has its own client root: one that resolves into another
        // mode's (a symlinked `remote/dev` -> `remote/real`) is refused. Both
        // sides are resolved and compared case-insensitively (APFS default),
        // which can only refuse more, never let a different spelling through.
        let mine = canonicalRoot.lowercased()
        for other in [LibraryMode.dev, .real] where other != mode {
            guard let otherRoot = Self.defaultRoot(mode: other) else { continue }
            guard let resolved = LibraryMode.resolvedSpelling(otherRoot.path)?.lowercased() else {
                throw RemoteClientStoreError.invalidValue(
                    "the \(other) client root cannot be resolved: \(otherRoot.path)")
            }
            guard mine != resolved, !mine.hasPrefix(resolved + "/"), !resolved.hasPrefix(mine + "/") else {
                throw RemoteClientStoreError.invalidValue(
                    "client root resolves into the \(other) client root: \(root.path)")
            }
        }
        let pinned = try FinalizeDirectory(URL(fileURLWithPath: canonicalRoot, isDirectory: true))
        _ = try pinned.ensureChildDirectory("spool")
        let cache = try pinned.ensureChildDirectory("cache")
        _ = try cache.ensureChildDirectory(RemoteCacheKind.preview.directoryName)
        _ = try cache.ensureChildDirectory(RemoteCacheKind.original.directoryName)
        let path = root.appendingPathComponent("client.db", isDirectory: false).path
        // Known gap (waived 2026-12-10): same as LibraryStore.init — SQLite opens by
        // path, so a folder swapped for a symlink after this check is followed.
        let database = try SQLiteDatabase.openNoFollow(
            path: (canonicalRoot as NSString).appendingPathComponent("client.db"))
        do {
            try database.configure()
            try Self.migrate(database)
        } catch {
            database.close()
            throw error
        }
        self.rootURL = root
        self.canonicalRoot = canonicalRoot
        self.databasePath = path
        self.db = database
    }

    deinit { db.close() }

    /// Pins every folder from the client root down to `url` (a folder under
    /// `spool/` or `cache/`) as a real, non-symlink directory, creating missing
    /// ones when `create`. Callers run it before writing or unlinking inside a
    /// session folder, so a symlinked session folder cannot redirect them.
    /// Known gap (waived 2026-12-10): callers then use the path, so a folder
    /// swapped for a symlink after this check is followed. Only deliberate
    /// tampering on this Mac could do that; static symlinks are refused.
    public func requireRealDirectory(_ url: URL, create: Bool = false) throws {
        let base = rootURL.path, target = url.path
        guard target.hasPrefix(base + "/") else {
            throw RemoteClientStoreError.invalidValue("not inside the client root: \(target)")
        }
        var directory = try FinalizeDirectory(URL(fileURLWithPath: canonicalRoot, isDirectory: true))
        for name in target.dropFirst(base.count + 1).split(separator: "/").map(String.init) {
            if create {
                directory = try directory.ensureChildDirectory(name)
            } else if let next = try directory.openExistingChildDirectory(name) {
                directory = next
            } else {
                throw finalizePOSIX("open \(directory.currentPath)/\(name)", code: ENOENT)
            }
        }
    }

    public func close() { locked { db.close() } }

    /// The schema version on disk (equals `schemaVersion` after a successful open).
    public func userVersion() throws -> Int32 { try locked { try db.userVersion() } }

    // MARK: Migrations

    /// Ordered migrations. v1 creates the docs/ARCHITECTURE.md §4.2 schema.
    private static let migrations: [(version: Int32, sql: String)] = [
        (1, schemaV1),
    ]

    private static func migrate(_ database: SQLiteDatabase) throws {
        let found = try database.userVersion()
        guard found <= schemaVersion else {
            throw RemoteClientStoreError.schemaTooNew(found: found, supported: schemaVersion)
        }
        guard found < schemaVersion else { return }
        // Re-read under the write lock: another process may have migrated
        // between the check above and BEGIN IMMEDIATE.
        try database.transaction {
            let current = try database.userVersion()
            guard current <= schemaVersion else {
                throw RemoteClientStoreError.schemaTooNew(found: current, supported: schemaVersion)
            }
            for migration in migrations where migration.version > current {
                try database.execute(migration.sql)
                try database.setUserVersion(migration.version)
            }
        }
    }

    private static let schemaV1 = """
        -- A shoot copied off an SD card, keyed by the id the server will use.
        CREATE TABLE spool_sessions (
            id          TEXT PRIMARY KEY,
            date        TEXT NOT NULL,
            created_at  INTEGER NOT NULL,
            registered  INTEGER NOT NULL DEFAULT 0,
            paused_error TEXT
        );

        -- The files of that shoot, with the identity recorded while copying so
        -- a missing or tampered spool file is detectable before it is uploaded.
        CREATE TABLE spool_files (
            session_id       TEXT NOT NULL REFERENCES spool_sessions(id) ON DELETE CASCADE,
            stem             TEXT NOT NULL,
            kind             TEXT NOT NULL,
            name             TEXT NOT NULL,
            rel_path         TEXT NOT NULL,
            size             INTEGER NOT NULL,
            mtime_ns         INTEGER NOT NULL,
            sha256           TEXT NOT NULL,
            state            TEXT NOT NULL,
            preview_uploaded INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (session_id, stem, kind)
        );

        -- Cull/edit changes the server has not acknowledged yet.
        CREATE TABLE outbox (
            session_id TEXT NOT NULL,
            stem       TEXT NOT NULL,
            field      TEXT NOT NULL,
            value_json TEXT NOT NULL,
            at         INTEGER NOT NULL,
            PRIMARY KEY (session_id, stem, field)
        );

        -- The derived preview/original cache: what is on disk and how recently
        -- it was used, so the LRU budget can be enforced without a directory
        -- scan and a stale file can be re-fetched on demand.
        CREATE TABLE cache_index (
            kind          TEXT NOT NULL,
            session_id    TEXT NOT NULL,
            stem          TEXT NOT NULL,
            rel_path      TEXT NOT NULL,
            size          INTEGER NOT NULL,
            mtime_ns      INTEGER NOT NULL,
            sha256        TEXT NOT NULL,
            etag          TEXT NOT NULL,
            last_accessed INTEGER NOT NULL,
            PRIMARY KEY (kind, session_id, stem)
        );
        """

    // MARK: Spool

    /// Creates a spool session and its files in one transaction. An id that
    /// already exists is an error rather than a silent reset, so a retried
    /// ingest cannot wipe rows the uploader is reading.
    @discardableResult
    public func createSpoolSession(id: String, date: String,
                                   files: [RemoteSpoolFileInput],
                                   now: Int64 = RemoteClientStore.nowMilliseconds())
    throws -> RemoteSpoolSession {
        guard !id.isEmpty else {
            throw RemoteClientStoreError.invalidValue("spool session id must not be empty")
        }
        guard !date.isEmpty else {
            throw RemoteClientStoreError.invalidValue("spool session date must not be empty")
        }
        let checked = try files.map { try Self.checked($0) }
        let record = RemoteSpoolSession(id: id, date: date, createdAt: now)
        return try locked {
            try db.transaction {
                guard try spoolSessionRow(id) == nil else {
                    throw RemoteClientStoreError.duplicateSpoolSession(id)
                }
                let insert = try db.prepare("""
                    INSERT INTO spool_sessions (id, date, created_at, registered, paused_error)
                    VALUES (:id, :date, :created, 0, NULL)
                    """)
                try insert.bindText(id, named: ":id")
                try insert.bindText(date, named: ":date")
                try insert.bindInt64(now, named: ":created")
                guard try insert.step() == .done else {
                    throw RemoteClientStoreError.invalidValue("spool session insert returned a row")
                }
                for file in checked {
                    try insertSpoolFile(file, sessionID: id)
                }
                return record
            }
        }
    }

    /// Every spool session, newest first.
    public func spoolSessions() throws -> [RemoteSpoolSession] {
        try locked {
            let statement = try db.prepare("""
                SELECT id, date, created_at, registered, paused_error
                FROM spool_sessions ORDER BY created_at DESC, id
                """)
            var records: [RemoteSpoolSession] = []
            while try statement.step() == .row {
                records.append(try Self.spoolSessionRecord(statement))
            }
            return records
        }
    }

    /// The files of one spool session, ordered by stem then kind.
    public func spoolFiles(sessionID: String) throws -> [RemoteSpoolFile] {
        try locked {
            let statement = try db.prepare("""
                SELECT session_id, stem, kind, name, rel_path, size, mtime_ns,
                       sha256, state, preview_uploaded
                FROM spool_files WHERE session_id = :session ORDER BY stem, kind
                """)
            try statement.bindText(sessionID, named: ":session")
            var files: [RemoteSpoolFile] = []
            while try statement.step() == .row {
                files.append(try Self.spoolFileRecord(statement))
            }
            return files
        }
    }

    /// Records that `POST /api/uploads/sessions` succeeded for this session, so
    /// a resumed uploader knows the server already has its manifest.
    @discardableResult
    public func markSessionRegistered(id: String) throws -> RemoteSpoolSession {
        try locked {
            guard try spoolSessionRow(id) != nil else {
                throw RemoteClientStoreError.spoolSessionNotFound(id)
            }
            let statement = try db.prepare(
                "UPDATE spool_sessions SET registered = 1 WHERE id = :id")
            try statement.bindText(id, named: ":id")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("spool session update returned a row")
            }
            guard let record = try spoolSessionRow(id) else {
                throw RemoteClientStoreError.spoolSessionNotFound(id)
            }
            return record
        }
    }

    /// Pauses (or clears) a session's uploads with the reason the spool could
    /// not be trusted. Passing nil clears it.
    @discardableResult
    public func setSpoolError(sessionID: String, error: String?) throws -> RemoteSpoolSession {
        try locked {
            guard try spoolSessionRow(sessionID) != nil else {
                throw RemoteClientStoreError.spoolSessionNotFound(sessionID)
            }
            let statement = try db.prepare(
                "UPDATE spool_sessions SET paused_error = :error WHERE id = :id")
            if let error {
                try statement.bindText(error, named: ":error")
            } else {
                try statement.bindNull(named: ":error")
            }
            try statement.bindText(sessionID, named: ":id")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("spool session update returned a row")
            }
            guard let record = try spoolSessionRow(sessionID) else {
                throw RemoteClientStoreError.spoolSessionNotFound(sessionID)
            }
            return record
        }
    }

    /// Records that the 2048 px preview for `stem` reached the server. A
    /// preview belongs to the stem, not to one file, so both rows are marked.
    @discardableResult
    public func markPreviewUploaded(sessionID: String, stem: String) throws -> Int {
        try locked {
            let statement = try db.prepare("""
                UPDATE spool_files SET preview_uploaded = 1
                WHERE session_id = :session AND stem = :stem
                """)
            try statement.bindText(sessionID, named: ":session")
            try statement.bindText(stem.uppercased(), named: ":stem")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("spool file update returned a row")
            }
            return Int(db.changes)
        }
    }

    /// Records that the server verified one file's bytes, and returns the row.
    @discardableResult
    public func markFileUploaded(sessionID: String, stem: String,
                                kind: RemoteSpoolFileKind) throws -> RemoteSpoolFile {
        try markFileState(sessionID: sessionID, stem: stem, kind: kind, state: .uploaded)
    }

    /// Records that a file is gone from the spool (a verified RAW deleted, or a
    /// verified JPG moved into the cache). The row stays: its hash is what the
    /// cache and the tamper checks compare against.
    @discardableResult
    public func markFileEvicted(sessionID: String, stem: String,
                               kind: RemoteSpoolFileKind) throws -> RemoteSpoolFile {
        try markFileState(sessionID: sessionID, stem: stem, kind: kind, state: .evicted)
    }

    /// Drops a spool session and its file rows in one transaction (the foreign
    /// key cascades). The caller deletes `spool/<id>/` itself: this store never
    /// unlinks photo bytes. Outbox rows stay, because a change made on the Mac
    /// still has to reach the server after the spool copy is gone.
    @discardableResult
    public func removeSpoolSession(id: String) throws -> Bool {
        try locked {
            let statement = try db.prepare("DELETE FROM spool_sessions WHERE id = :id")
            try statement.bindText(id, named: ":id")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("spool session delete returned a row")
            }
            return db.changes > 0
        }
    }

    // MARK: Outbox

    /// Queues one field change, or replaces the queued one with a newer stamp.
    /// Returns true when the row was written: a change older than what is
    /// already queued is dropped, so the outbox always holds the latest value
    /// per `(session, stem, field)`.
    ///
    /// An equal stamp does win (LWW with "last in wins" on an exact tie), which
    /// is why `deleteChanges` also matches the value it flushed.
    @discardableResult
    public func enqueueChange(sessionID: String, stem: String, field: SessionField,
                              valueJSON: String, at: Int64) throws -> Bool {
        guard !sessionID.isEmpty else {
            throw RemoteClientStoreError.invalidValue("outbox session id must not be empty")
        }
        guard !valueJSON.isEmpty else {
            throw RemoteClientStoreError.invalidValue("outbox value must not be empty")
        }
        return try locked {
            let statement = try db.prepare("""
                INSERT INTO outbox (session_id, stem, field, value_json, at)
                VALUES (:session, :stem, :field, :value, :at)
                ON CONFLICT(session_id, stem, field) DO UPDATE SET
                    value_json = excluded.value_json, at = excluded.at
                WHERE excluded.at >= outbox.at
                """)
            try statement.bindText(sessionID, named: ":session")
            try statement.bindText(stem.uppercased(), named: ":stem")
            try statement.bindText(field.rawValue, named: ":field")
            try statement.bindText(valueJSON, named: ":value")
            try statement.bindInt64(at, named: ":at")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("outbox upsert returned a row")
            }
            return db.changes > 0
        }
    }

    /// Everything still owed to the server, oldest change first — one session's
    /// rows, or all of them (`sessionID` nil).
    public func pendingChanges(sessionID: String? = nil) throws -> [RemoteOutboxChange] {
        try locked {
            let sql = sessionID == nil
                ? """
                  SELECT session_id, stem, field, value_json, at FROM outbox
                  ORDER BY at, session_id, stem, field
                  """
                : """
                  SELECT session_id, stem, field, value_json, at FROM outbox
                  WHERE session_id = :session ORDER BY at, stem, field
                  """
            let statement = try db.prepare(sql)
            if let sessionID { try statement.bindText(sessionID, named: ":session") }
            var changes: [RemoteOutboxChange] = []
            while try statement.step() == .row {
                guard let session = statement.text(at: 0), let stem = statement.text(at: 1),
                      let rawField = statement.text(at: 2),
                      let field = SessionField(rawValue: rawField),
                      let value = statement.text(at: 3) else {
                    throw RemoteClientStoreError.invalidValue("unreadable outbox row")
                }
                changes.append(RemoteOutboxChange(sessionID: session, stem: stem, field: field,
                                                  valueJSON: value, at: statement.int64(at: 4) ?? 0))
            }
            return changes
        }
    }

    /// Deletes exactly the rows that were flushed. A row is deleted only while
    /// its stamp *and* value still match what went to the server, so an edit
    /// made on the Mac while the request was in flight is never lost — it
    /// simply stays queued and is flushed next time.
    ///
    /// Everything happens in one transaction; returns the number of rows
    /// deleted, which is what makes "the outbox is empty" checkable.
    @discardableResult
    public func deleteChanges(_ changes: [RemoteOutboxChange]) throws -> Int {
        guard !changes.isEmpty else { return 0 }
        return try locked {
            try db.transaction {
                let statement = try db.prepare("""
                    DELETE FROM outbox
                    WHERE session_id = :session AND stem = :stem
                      AND field = :field AND at = :at AND value_json = :value
                    """)
                var deleted = 0
                for change in changes {
                    statement.clearBindings()
                    try statement.bindText(change.sessionID, named: ":session")
                    try statement.bindText(change.stem.uppercased(), named: ":stem")
                    try statement.bindText(change.field.rawValue, named: ":field")
                    try statement.bindInt64(change.at, named: ":at")
                    try statement.bindText(change.valueJSON, named: ":value")
                    guard try statement.step() == .done else {
                        throw RemoteClientStoreError.invalidValue("outbox delete returned a row")
                    }
                    deleted += Int(db.changes)
                }
                return deleted
            }
        }
    }

    // MARK: Cache

    /// Inserts or replaces a cache row — the file was written or re-fetched, so
    /// its identity and access time are the new ones.
    public func recordCacheEntry(kind: RemoteCacheKind, sessionID: String, stem: String,
                                 relPath: String, size: Int64, mtimeNS: Int64,
                                 sha256: String, etag: String,
                                 now: Int64 = RemoteClientStore.nowMilliseconds()) throws {
        guard !sessionID.isEmpty else {
            throw RemoteClientStoreError.invalidValue("cache session id must not be empty")
        }
        let relPath = try Self.checkedRelativePath(relPath, label: "cache rel_path")
        let stem = try Self.checkedStem(stem)
        guard size >= 0, mtimeNS >= 0 else {
            throw RemoteClientStoreError.invalidValue("cache size and mtime must not be negative")
        }
        try locked {
            let statement = try db.prepare("""
                INSERT INTO cache_index
                    (kind, session_id, stem, rel_path, size, mtime_ns, sha256, etag, last_accessed)
                VALUES
                    (:kind, :session, :stem, :path, :size, :mtime, :sha, :etag, :now)
                ON CONFLICT(kind, session_id, stem) DO UPDATE SET
                    rel_path = excluded.rel_path, size = excluded.size,
                    mtime_ns = excluded.mtime_ns, sha256 = excluded.sha256,
                    etag = excluded.etag, last_accessed = excluded.last_accessed
                """)
            try statement.bindText(kind.rawValue, named: ":kind")
            try statement.bindText(sessionID, named: ":session")
            try statement.bindText(stem, named: ":stem")
            try statement.bindText(relPath, named: ":path")
            try statement.bindInt64(size, named: ":size")
            try statement.bindInt64(mtimeNS, named: ":mtime")
            try statement.bindText(sha256, named: ":sha")
            try statement.bindText(etag, named: ":etag")
            try statement.bindInt64(now, named: ":now")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("cache insert returned a row")
            }
        }
    }

    /// Marks a cached file as used now. Returns false when there is no such row
    /// (the file was evicted or never fetched), which is the caller's signal to
    /// re-fetch it.
    @discardableResult
    public func touchCacheEntry(kind: RemoteCacheKind, sessionID: String, stem: String,
                                now: Int64 = RemoteClientStore.nowMilliseconds()) throws -> Bool {
        try locked {
            let statement = try db.prepare("""
                UPDATE cache_index SET last_accessed = :now
                WHERE kind = :kind AND session_id = :session AND stem = :stem
                """)
            try statement.bindInt64(now, named: ":now")
            try statement.bindText(kind.rawValue, named: ":kind")
            try statement.bindText(sessionID, named: ":session")
            try statement.bindText(stem.uppercased(), named: ":stem")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("cache touch returned a row")
            }
            return db.changes > 0
        }
    }

    public func cacheEntry(kind: RemoteCacheKind, sessionID: String,
                           stem: String) throws -> RemoteCacheEntry? {
        try locked { try cacheRow(kind: kind, sessionID: sessionID, stem: stem) }
    }

    /// Forgets one cached file and returns its `rel_path` for the caller to
    /// unlink (nil when there was no row).
    @discardableResult
    public func removeCacheEntry(kind: RemoteCacheKind, sessionID: String,
                                 stem: String) throws -> String? {
        try locked {
            try db.transaction {
                guard let entry = try cacheRow(kind: kind, sessionID: sessionID, stem: stem) else {
                    return nil
                }
                try deleteCacheRow(kind: kind, sessionID: sessionID, stem: entry.stem)
                return entry.relPath
            }
        }
    }

    /// Forgets everything cached for a finalized session and returns the
    /// `rel_path`s to unlink, previews and originals alike. Rows go first, so a
    /// file that cannot be unlinked is at worst a stray byte, never a cache hit
    /// for a session the server no longer has.
    public func removeSessionCache(sessionID: String) throws -> [String] {
        try locked {
            try db.transaction {
                let rows = try db.prepare("""
                    SELECT kind, session_id, stem, rel_path, size, mtime_ns, sha256, etag, last_accessed
                    FROM cache_index WHERE session_id = :session ORDER BY kind, stem
                    """)
                try rows.bindText(sessionID, named: ":session")
                var paths: [String] = []
                while try rows.step() == .row {
                    paths.append(try Self.cacheRecord(rows).relPath)
                }
                let delete = try db.prepare("DELETE FROM cache_index WHERE session_id = :session")
                try delete.bindText(sessionID, named: ":session")
                guard try delete.step() == .done else {
                    throw RemoteClientStoreError.invalidValue("cache delete returned a row")
                }
                return paths
            }
        }
    }

    /// Evicts one cache kind down to `maxBytes`: oldest `last_accessed` first,
    /// stopping as soon as the remaining rows fit, and skipping `keeping`. Returns the `rel_path`s the
    /// caller must unlink, in eviction order.
    ///
    /// Rows are removed from the index first and only then handed back, so a
    /// failed unlink can never leave a row pointing at a file that is gone and a
    /// crash leaves at worst an orphaned file the next eviction cannot see.
    public func evictLRU(kind: RemoteCacheKind, maxBytes: Int64,
                         keeping: Set<String> = []) throws -> [String] {
        try locked {
            try db.transaction {
                let statement = try db.prepare("""
                    SELECT session_id, stem, rel_path, size FROM cache_index
                    WHERE kind = :kind ORDER BY last_accessed, session_id, stem
                    """)
                try statement.bindText(kind.rawValue, named: ":kind")
                var rows: [(sessionID: String, stem: String, relPath: String, size: Int64)] = []
                var total: Int64 = 0
                while try statement.step() == .row {
                    guard let session = statement.text(at: 0), let stem = statement.text(at: 1),
                          let path = statement.text(at: 2) else {
                        throw RemoteClientStoreError.invalidValue("unreadable cache row")
                    }
                    let size = statement.int64(at: 3) ?? 0
                    rows.append((session, stem, path, size))
                    total += size
                }
                let budget = max(0, maxBytes)
                var evicted: [String] = []
                // `keeping`: rel_paths a caller is about to hand out; they count
                // against the budget but are never the ones removed.
                for row in rows where total > budget && !keeping.contains(row.relPath) {
                    try deleteCacheRow(kind: kind, sessionID: row.sessionID, stem: row.stem)
                    total -= row.size
                    evicted.append(row.relPath)
                }
                return evicted
            }
        }
    }

    // MARK: Row reads and writes

    private func spoolSessionRow(_ id: String) throws -> RemoteSpoolSession? {
        let statement = try db.prepare("""
            SELECT id, date, created_at, registered, paused_error
            FROM spool_sessions WHERE id = :id
            """)
        try statement.bindText(id, named: ":id")
        guard try statement.step() == .row else { return nil }
        return try Self.spoolSessionRecord(statement)
    }

    private func spoolFileRow(sessionID: String, stem: String,
                              kind: RemoteSpoolFileKind) throws -> RemoteSpoolFile? {
        let statement = try db.prepare("""
            SELECT session_id, stem, kind, name, rel_path, size, mtime_ns,
                   sha256, state, preview_uploaded
            FROM spool_files WHERE session_id = :session AND stem = :stem AND kind = :kind
            """)
        try statement.bindText(sessionID, named: ":session")
        try statement.bindText(stem.uppercased(), named: ":stem")
        try statement.bindText(kind.rawValue, named: ":kind")
        guard try statement.step() == .row else { return nil }
        return try Self.spoolFileRecord(statement)
    }

    private func insertSpoolFile(_ file: RemoteSpoolFileInput, sessionID: String) throws {
        let statement = try db.prepare("""
            INSERT INTO spool_files
                (session_id, stem, kind, name, rel_path, size, mtime_ns, sha256,
                 state, preview_uploaded)
            VALUES
                (:session, :stem, :kind, :name, :path, :size, :mtime, :sha,
                 :state, 0)
            """)
        try statement.bindText(sessionID, named: ":session")
        try statement.bindText(file.stem.uppercased(), named: ":stem")
        try statement.bindText(file.kind.rawValue, named: ":kind")
        try statement.bindText(file.name, named: ":name")
        try statement.bindText(file.relPath, named: ":path")
        try statement.bindInt64(file.size, named: ":size")
        try statement.bindInt64(file.mtimeNS, named: ":mtime")
        try statement.bindText(file.sha256, named: ":sha")
        try statement.bindText(RemoteSpoolFileState.pending.rawValue, named: ":state")
        guard try statement.step() == .done else {
            throw RemoteClientStoreError.invalidValue("spool file insert returned a row")
        }
    }

    /// Records a spool file's new mtime after its bytes were re-verified by
    /// hash (a resumed tamper pause). The size and hash never change here.
    public func updateSpoolFileStamp(sessionID: String, stem: String,
                                     kind: RemoteSpoolFileKind, mtimeNS: Int64) throws {
        try locked {
            let statement = try db.prepare("""
                UPDATE spool_files SET mtime_ns = :mtime
                WHERE session_id = :session AND stem = :stem AND kind = :kind
                """)
            try statement.bindInt64(mtimeNS, named: ":mtime")
            try statement.bindText(sessionID, named: ":session")
            try statement.bindText(stem.uppercased(), named: ":stem")
            try statement.bindText(kind.rawValue, named: ":kind")
            guard try statement.step() == .done else {
                throw RemoteClientStoreError.invalidValue("spool file update returned a row")
            }
        }
    }

    private func markFileState(sessionID: String, stem: String, kind: RemoteSpoolFileKind,
                               state: RemoteSpoolFileState) throws -> RemoteSpoolFile {
        try locked {
            try db.transaction {
                guard try spoolFileRow(sessionID: sessionID, stem: stem, kind: kind) != nil else {
                    throw RemoteClientStoreError.spoolFileNotFound(
                        sessionID: sessionID, stem: stem.uppercased(), kind: kind)
                }
                let statement = try db.prepare("""
                    UPDATE spool_files SET state = :state
                    WHERE session_id = :session AND stem = :stem AND kind = :kind
                    """)
                try statement.bindText(state.rawValue, named: ":state")
                try statement.bindText(sessionID, named: ":session")
                try statement.bindText(stem.uppercased(), named: ":stem")
                try statement.bindText(kind.rawValue, named: ":kind")
                guard try statement.step() == .done else {
                    throw RemoteClientStoreError.invalidValue("spool file update returned a row")
                }
                guard let record = try spoolFileRow(sessionID: sessionID, stem: stem, kind: kind) else {
                    throw RemoteClientStoreError.spoolFileNotFound(
                        sessionID: sessionID, stem: stem.uppercased(), kind: kind)
                }
                return record
            }
        }
    }

    private func cacheRow(kind: RemoteCacheKind, sessionID: String,
                          stem: String) throws -> RemoteCacheEntry? {
        let statement = try db.prepare("""
            SELECT kind, session_id, stem, rel_path, size, mtime_ns, sha256, etag, last_accessed
            FROM cache_index WHERE kind = :kind AND session_id = :session AND stem = :stem
            """)
        try statement.bindText(kind.rawValue, named: ":kind")
        try statement.bindText(sessionID, named: ":session")
        try statement.bindText(stem.uppercased(), named: ":stem")
        guard try statement.step() == .row else { return nil }
        return try Self.cacheRecord(statement)
    }

    private func deleteCacheRow(kind: RemoteCacheKind, sessionID: String, stem: String) throws {
        let statement = try db.prepare("""
            DELETE FROM cache_index
            WHERE kind = :kind AND session_id = :session AND stem = :stem
            """)
        try statement.bindText(kind.rawValue, named: ":kind")
        try statement.bindText(sessionID, named: ":session")
        try statement.bindText(stem, named: ":stem")
        guard try statement.step() == .done else {
            throw RemoteClientStoreError.invalidValue("cache delete returned a row")
        }
    }

    private static func spoolSessionRecord(_ statement: SQLiteStatement) throws -> RemoteSpoolSession {
        guard let id = statement.text(at: 0), let date = statement.text(at: 1) else {
            throw RemoteClientStoreError.invalidValue("unreadable spool_sessions row")
        }
        return RemoteSpoolSession(id: id, date: date,
                                  createdAt: statement.int64(at: 2) ?? 0,
                                  registered: (statement.int64(at: 3) ?? 0) != 0,
                                  pausedError: statement.text(at: 4))
    }

    private static func spoolFileRecord(_ statement: SQLiteStatement) throws -> RemoteSpoolFile {
        guard let session = statement.text(at: 0), let stem = statement.text(at: 1),
              let rawKind = statement.text(at: 2),
              let kind = RemoteSpoolFileKind(rawValue: rawKind),
              let name = statement.text(at: 3), let path = statement.text(at: 4),
              let sha = statement.text(at: 7),
              let rawState = statement.text(at: 8),
              let state = RemoteSpoolFileState(rawValue: rawState) else {
            throw RemoteClientStoreError.invalidValue("unreadable spool_files row")
        }
        return RemoteSpoolFile(sessionID: session, stem: stem, kind: kind, name: name,
                               relPath: path, size: statement.int64(at: 5) ?? 0,
                               mtimeNS: statement.int64(at: 6) ?? 0, sha256: sha,
                               state: state,
                               previewUploaded: (statement.int64(at: 9) ?? 0) != 0)
    }

    private static func cacheRecord(_ statement: SQLiteStatement) throws -> RemoteCacheEntry {
        guard let rawKind = statement.text(at: 0),
              let kind = RemoteCacheKind(rawValue: rawKind),
              let session = statement.text(at: 1), let stem = statement.text(at: 2),
              let path = statement.text(at: 3),
              let sha = statement.text(at: 6), let etag = statement.text(at: 7) else {
            throw RemoteClientStoreError.invalidValue("unreadable cache_index row")
        }
        return RemoteCacheEntry(kind: kind, sessionID: session, stem: stem, relPath: path,
                                size: statement.int64(at: 4) ?? 0,
                                mtimeNS: statement.int64(at: 5) ?? 0,
                                sha256: sha, etag: etag,
                                lastAccessed: statement.int64(at: 8) ?? 0)
    }

    // MARK: Input checks

    /// Normalizes one ingest-time file description: an uppercased stem and a
    /// path that cannot leave the spool folder.
    private static func checked(_ file: RemoteSpoolFileInput) throws -> RemoteSpoolFileInput {
        var checked = file
        checked.stem = try checkedStem(file.stem)
        checked.relPath = try checkedRelativePath(file.relPath, label: "spool rel_path")
        guard !checked.name.isEmpty else {
            throw RemoteClientStoreError.invalidValue("spool file name must not be empty")
        }
        guard checked.size >= 0, checked.mtimeNS >= 0 else {
            throw RemoteClientStoreError.invalidValue("spool size and mtime must not be negative")
        }
        return checked
    }

    private static func checkedStem(_ stem: String) throws -> String {
        guard !stem.isEmpty else {
            throw RemoteClientStoreError.invalidValue("stem must not be empty")
        }
        return stem.uppercased()
    }

    /// A path stored in a row is relative to its folder (`spool/`, `cache/`), so
    /// the code that later joins and unlinks it cannot be steered outside.
    private static func checkedRelativePath(_ path: String, label: String) throws -> String {
        guard !path.isEmpty else {
            throw RemoteClientStoreError.invalidValue("\(label) must not be empty")
        }
        guard !path.hasPrefix("/") else {
            throw RemoteClientStoreError.invalidValue("\(label) must be relative: \(path)")
        }
        guard !path.split(separator: "/").contains("..") else {
            throw RemoteClientStoreError.invalidValue("\(label) must not contain '..': \(path)")
        }
        return path
    }

    // MARK: Lock

    /// Runs `body` with this store's connection locked. No public method calls
    /// another, so the lock is never taken recursively.
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
