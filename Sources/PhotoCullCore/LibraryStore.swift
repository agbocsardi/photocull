import Foundation

// LibraryStore.swift — the unified host storage (docs/ARCHITECTURE.md §2).
//
// One SQLite WAL database at `<root>/.photocull/state.db` holds everything that
// is operational metadata: sessions, their photos, the per-field culling/edit
// state and the durable Immich queue. Photo bytes never live here: they stay
// plain files in `inbox/`, `archive/` and `trash/`, so deleting the database
// cannot lose a photo.
//
// This slice implements the schema, its migrations, the session state machine
// (open → finalizing → finalized, plus recovering) and LWW decision writes.
// Disk reconciliation of `inbox/` and the one-time `.photocull.json` import are
// deliberately left to the next slices; nothing here reads the library folder.
//
// Threading follows SQLiteDatabase: a LibraryStore owns one connection for one
// thread at a time and is not Sendable. Concurrency is between stores (each
// with its own connection) through WAL and busy_timeout.

// MARK: - Records

/// Lifecycle state of a session (docs/ARCHITECTURE.md §2.3). Only `open`
/// sessions accept edits and uploads.
public enum LibrarySessionStatus: String, Sendable, CaseIterable {
    /// Live session; the only state that accepts edits, uploads and finalize.
    case open
    /// Finalize has claimed the session: file moves are in flight.
    case finalizing
    /// A crash left the recovery journal set; every write is refused until the
    /// finalize is resumed and completed.
    case recovering
    /// Every file moved and the Immich queue rows are committed.
    case finalized

    /// True when the session accepts edits, uploads and a finalize request.
    public var acceptsWrites: Bool { self == .open }
}

public struct SessionRecord: Sendable, Equatable {
    public var id: String
    /// `YYYY-MM-DD` or `undated`.
    public var date: String
    /// Subfolder under `inbox/` while the session is open.
    public var folderName: String
    public var status: LibrarySessionStatus
    /// Monotonic counter bumped by every photos/decisions/status change.
    public var rev: Int64
    /// Unix ms.
    public var createdAt: Int64
    /// Unix ms.
    public var finalizedAt: Int64?

    public init(id: String, date: String, folderName: String, status: LibrarySessionStatus,
                rev: Int64 = 1, createdAt: Int64, finalizedAt: Int64? = nil) {
        self.id = id
        self.date = date
        self.folderName = folderName
        self.status = status
        self.rev = rev
        self.createdAt = createdAt
        self.finalizedAt = finalizedAt
    }
}

/// Upload/discovery state of one file of a photo pair.
public enum PhotoFileState: String, Sendable, CaseIterable {
    case missing, partial, complete
}

/// One row of `photos`: the files known for a stem, plus their caches.
public struct PhotoRecord: Sendable, Equatable {
    public var sessionID: String
    /// UPPERCASED stem.
    public var stem: String
    public var jpgName: String?
    public var jpgSize: Int64?
    public var jpgSHA256: String?
    public var jpgMTimeNS: Int64?
    public var jpgState: PhotoFileState
    public var jpgReceived: Int64
    public var rawName: String?
    public var rawSize: Int64?
    public var rawSHA256: String?
    public var rawMTimeNS: Int64?
    public var rawState: PhotoFileState
    public var rawReceived: Int64
    /// NULL while unavailable/pending.
    public var previewETag: String?
    /// Cached EXIF summary JSON, or nil.
    public var exifJSON: String?

    public init(sessionID: String, stem: String,
                jpgName: String? = nil, jpgSize: Int64? = nil, jpgSHA256: String? = nil,
                jpgMTimeNS: Int64? = nil, jpgState: PhotoFileState = .missing,
                jpgReceived: Int64 = 0,
                rawName: String? = nil, rawSize: Int64? = nil, rawSHA256: String? = nil,
                rawMTimeNS: Int64? = nil, rawState: PhotoFileState = .missing,
                rawReceived: Int64 = 0,
                previewETag: String? = nil, exifJSON: String? = nil) {
        self.sessionID = sessionID
        self.stem = stem
        self.jpgName = jpgName
        self.jpgSize = jpgSize
        self.jpgSHA256 = jpgSHA256
        self.jpgMTimeNS = jpgMTimeNS
        self.jpgState = jpgState
        self.jpgReceived = jpgReceived
        self.rawName = rawName
        self.rawSize = rawSize
        self.rawSHA256 = rawSHA256
        self.rawMTimeNS = rawMTimeNS
        self.rawState = rawState
        self.rawReceived = rawReceived
        self.previewETag = previewETag
        self.exifJSON = exifJSON
    }
}

/// One row of `decisions`: per-field values with their own last-writer stamps.
public struct DecisionRecord: Sendable, Equatable {
    /// UPPERCASED stem.
    public var stem: String
    public var decision: Decision
    public var decisionAt: Int64
    /// Quarter turns, 0..3.
    public var rotation: Int
    public var rotationAt: Int64
    public var crop: CropRect?
    public var cropAt: Int64
    /// Degrees in -45..45.
    public var tilt: Double
    public var tiltAt: Int64

    public init(stem: String, decision: Decision = .undecided, decisionAt: Int64 = 0,
                rotation: Int = 0, rotationAt: Int64 = 0,
                crop: CropRect? = nil, cropAt: Int64 = 0,
                tilt: Double = 0, tiltAt: Int64 = 0) {
        self.stem = stem
        self.decision = decision
        self.decisionAt = decisionAt
        self.rotation = rotation
        self.rotationAt = rotationAt
        self.crop = crop
        self.cropAt = cropAt
        self.tilt = tilt
        self.tiltAt = tiltAt
    }
}

/// One keeper to upload once the session is finalized. The session id and date
/// come from the session itself, so a row can never disagree with its session.
public struct ImmichQueueEntry: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case jpg, raw
    }

    /// UPPERCASED stem.
    public var stem: String
    public var kind: Kind
    /// Relative to `archive/<date>/`.
    public var archivePath: String
    /// Unix ms, for Immich's `fileCreatedAt`.
    public var captureMTime: Int64
    /// Non-nil for JPG-only edited keepers that need an `image-core` render.
    public var editJSON: String?

    public init(stem: String, kind: Kind, archivePath: String, captureMTime: Int64,
                editJSON: String? = nil) {
        self.stem = stem
        self.kind = kind
        self.archivePath = archivePath
        self.captureMTime = captureMTime
        self.editJSON = editJSON
    }
}

/// One row of `immich_queue` as stored.
public struct ImmichQueueRecord: Sendable, Equatable {
    public enum Status: String, Sendable {
        case pending, done, failed
        /// Staged by a finalize that is holding its session's folder lock and
        /// has not committed the session yet (docs/ARCHITECTURE.md §2.4 step 4).
        /// The uploader never reads a staged row and no count reports one, so a
        /// row whose files are still moving can never be uploaded; the commit
        /// that ends the finalize is what makes them `pending`.
        case staged
    }

    public var id: Int64
    public var sessionID: String
    public var date: String
    public var stem: String
    public var kind: ImmichQueueEntry.Kind
    public var archivePath: String
    public var captureMTime: Int64
    public var editJSON: String?
    public var status: Status
    /// Enables a future RAW+JPG `/api/stacks`.
    public var immichAssetID: String?
    public var attempts: Int64
    public var nextRetryAt: Int64
    public var lastError: String?
    /// Unix ms when Immich confirmed the upload (`status = 'done'`). Nil while
    /// not done or on a pre-v2 row.
    public var completedAt: Int64? = nil
    /// Unix ms when `ArchiveRetention` unlinked the archived copy after Immich
    /// confirmation. Nil while the archived copy is still kept.
    public var prunedAt: Int64? = nil
}

/// A session with its photos and decisions, i.e. what `GET /api/sessions/{id}`
/// serves.
public struct LibrarySessionDetail: Sendable, Equatable {
    public var session: SessionRecord
    public var photos: [PhotoRecord]
    public var decisions: [DecisionRecord]
}

// MARK: - Errors

public enum LibraryStoreError: Error, Equatable, Sendable {
    case sessionNotFound(String)
    /// `409` territory: the session is finalizing or recovering, so edits and
    /// uploads are refused until it settles.
    case sessionNotWritable(id: String, status: LibrarySessionStatus)
    /// `410` territory: the session is finalized.
    case sessionFinalized(String)
    /// The requested state change is not part of the state machine (e.g.
    /// `open` → `finalized` without finalizing, or finalizing twice).
    case invalidTransition(id: String, from: LibrarySessionStatus, to: LibrarySessionStatus)
    /// The database was written by a newer build than this one.
    case schemaTooNew(found: Int32, supported: Int32)
    /// A value outside its documented range was passed in.
    case invalidValue(String)
    /// A finalize claim named the revision its caller reviewed, and the session
    /// has changed since: nothing was claimed.
    case revisionChanged(id: String, expected: Int64, actual: Int64)
}

/// Lexicographic order over a crop's four fractions; an empty key (no crop)
/// sorts first. `[Double]` is not `Comparable`, so the tie-break needs this.
private struct CropOrderKey: Comparable {
    let values: [Double]

    init(_ values: [Double]) { self.values = values }

    static func < (lhs: CropOrderKey, rhs: CropOrderKey) -> Bool {
        for (left, right) in zip(lhs.values, rhs.values) where left != right {
            return left < right
        }
        return lhs.values.count < rhs.values.count
    }
}

// MARK: - Store

public final class LibraryStore {
    /// `PRAGMA user_version` this build writes and understands. Migrations are
    /// applied in order and each records its own version; a later migration is
    /// one more entry in `migrations`.
    public static let schemaVersion: Int32 = 2

    /// `<root>/.photocull/state.db`.
    public static func databasePath(root: URL) -> URL {
        root.appendingPathComponent(".photocull", isDirectory: true)
            .appendingPathComponent("state.db", isDirectory: false)
    }

    public static func nowMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    public let rootURL: URL
    public let databasePath: String

    private let db: SQLiteDatabase

    public convenience init(root: String) throws {
        try self.init(root: URL(fileURLWithPath: root, isDirectory: true))
    }

    /// Opens (creating if needed) `<root>/.photocull/state.db` and brings its
    /// schema up to `schemaVersion`.
    ///
    /// The mode gate judges `root` after realpath, not what lies beneath it, so
    /// `.photocull` and `state.db` must be the root's own entries: the folder is
    /// pinned as a real directory and SQLite opens the canonical path with
    /// `SQLITE_OPEN_NOFOLLOW`, refusing a symlink planted at either.
    public init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let canonicalRoot = LibraryMode.canonical(root.path) else {
            throw finalizePOSIX("realpath \(root.path)")
        }
        _ = try FinalizeDirectory(URL(fileURLWithPath: canonicalRoot, isDirectory: true))
            .ensureChildDirectory(".photocull")
        let path = Self.databasePath(root: root).path
        // Known gap (waived 2026-12-10): NOFOLLOW refuses a symlink that is already
        // in the path, but SQLite opens by path (and later its -wal/-shm), so a
        // folder swapped for a symlink after this check is followed. Only deliberate
        // tampering on this Mac could do that; closing it needs a descriptor-relative VFS.
        let database = try SQLiteDatabase.openNoFollow(
            path: Self.databasePath(root: URL(fileURLWithPath: canonicalRoot, isDirectory: true)).path)
        do {
            try database.configure()
        } catch {
            database.close()
            throw error
        }
        self.rootURL = root
        self.databasePath = path
        self.db = database
        do {
            try Self.migrate(database)
        } catch {
            database.close()
            throw error
        }
    }

    deinit { db.close() }

    public func close() { db.close() }

    /// The schema version on disk (equals `schemaVersion` after a successful open).
    public func userVersion() throws -> Int32 { try db.userVersion() }

    /// Runs `body` on this store's connection, optionally inside one
    /// `BEGIN IMMEDIATE` transaction. The public methods stay the write
    /// boundary; this exists for the one-time sidecar import
    /// (SidecarImport.swift), which must create a session and its decision rows
    /// atomically and only when the folder is not tracked yet.
    func withDatabase<T>(immediate: Bool = false,
                         _ body: (SQLiteDatabase) throws -> T) throws -> T {
        immediate ? try db.transaction { try body(db) } : try body(db)
    }

    // MARK: Migrations

    /// Ordered migrations. v1 creates the docs/ARCHITECTURE.md §2.3 schema; a
    /// later slice appends v2 here and nothing else changes.
    private static let migrations: [(version: Int32, sql: String)] = [
        (1, schemaV1),
        (2, schemaV2),
    ]

    private static func migrate(_ database: SQLiteDatabase) throws {
        let found = try database.userVersion()
        guard found <= schemaVersion else {
            throw LibraryStoreError.schemaTooNew(found: found, supported: schemaVersion)
        }
        guard found < schemaVersion else { return }
        // Re-read under the write lock: another connection may have migrated
        // between the check above and BEGIN IMMEDIATE.
        try database.transaction {
            let locked = try database.userVersion()
            guard locked <= schemaVersion else {
                throw LibraryStoreError.schemaTooNew(found: locked, supported: schemaVersion)
            }
            for migration in migrations where migration.version > locked {
                try database.execute(migration.sql)
                try database.setUserVersion(migration.version)
            }
        }
    }

    private static let schemaV1 = """
        -- Open, finalizing, recovering, or finalized sessions. Keyed by an
        -- opaque id so two shoots on the same day never collide.
        CREATE TABLE sessions (
            id           TEXT PRIMARY KEY,
            date         TEXT NOT NULL,
            folder_name  TEXT NOT NULL,
            status       TEXT NOT NULL,
            rev          INTEGER NOT NULL DEFAULT 1,
            created_at   INTEGER NOT NULL,
            finalized_at INTEGER
        );
        -- One live owner per inbox folder, whoever creates the session.
        CREATE UNIQUE INDEX sessions_live_folder
            ON sessions(folder_name) WHERE status <> 'finalized';

        -- Photos of a session. Disk is truth for which files exist; these rows
        -- carry what the host knows about them (declared manifest, upload state,
        -- caches).
        CREATE TABLE photos (
            session_id    TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            stem          TEXT NOT NULL,
            jpg_name      TEXT,
            jpg_size      INTEGER,
            jpg_sha256    TEXT,
            jpg_mtime_ns  INTEGER,
            jpg_state     TEXT NOT NULL DEFAULT 'missing',
            jpg_received  INTEGER NOT NULL DEFAULT 0,
            raw_name      TEXT,
            raw_size      INTEGER,
            raw_sha256    TEXT,
            raw_mtime_ns  INTEGER,
            raw_state     TEXT NOT NULL DEFAULT 'missing',
            raw_received  INTEGER NOT NULL DEFAULT 0,
            preview_etag  TEXT,
            exif_json     TEXT,
            PRIMARY KEY (session_id, stem)
        );

        -- Per-field LWW culling and edit state.
        CREATE TABLE decisions (
            session_id   TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
            stem         TEXT NOT NULL,
            decision     TEXT NOT NULL DEFAULT 'undecided',
            decision_at  INTEGER NOT NULL DEFAULT 0,
            rotation     INTEGER NOT NULL DEFAULT 0,
            rotation_at  INTEGER NOT NULL DEFAULT 0,
            crop_json    TEXT,
            crop_at      INTEGER NOT NULL DEFAULT 0,
            tilt         REAL NOT NULL DEFAULT 0,
            tilt_at      INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (session_id, stem)
        );

        -- Per-file durable Immich upload queue.
        CREATE TABLE immich_queue (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id      TEXT NOT NULL,
            date            TEXT NOT NULL,
            stem            TEXT NOT NULL,
            kind            TEXT NOT NULL,
            archive_path    TEXT NOT NULL,
            capture_mtime   INTEGER NOT NULL,
            edit_json       TEXT,
            status          TEXT NOT NULL,
            immich_asset_id TEXT,
            attempts        INTEGER NOT NULL DEFAULT 0,
            next_retry_at   INTEGER NOT NULL DEFAULT 0,
            last_error      TEXT,
            UNIQUE (session_id, stem, kind)
        );
        """

    private static let schemaV2 = """
        -- Post-Immich archive pruning tracks when Immich confirmed each row
        -- and when its archived copy was unlinked, so rows stay `done` for
        -- status/audit without being re-probed on every pass.
        ALTER TABLE immich_queue ADD COLUMN completed_at INTEGER;
        ALTER TABLE immich_queue ADD COLUMN pruned_at INTEGER;
        """

    // MARK: Sessions

    /// Creates a session in the `open` state. Creating an id that exists is an
    /// error rather than a silent reset, so a retried request cannot wipe state.
    @discardableResult
    public func createSession(id: String, date: String, folderName: String,
                              now: Int64 = LibraryStore.nowMilliseconds()) throws -> SessionRecord {
        guard !id.isEmpty, !folderName.isEmpty else {
            throw LibraryStoreError.invalidValue("session id and folder name must not be empty")
        }
        let record = SessionRecord(id: id, date: date, folderName: folderName,
                                   status: .open, createdAt: now)
        try db.transaction {
            if try sessionRow(id) != nil {
                throw LibraryStoreError.invalidValue("session \(id) already exists")
            }
            let insert = try db.prepare("""
                INSERT INTO sessions (id, date, folder_name, status, rev, created_at)
                VALUES (:id, :date, :folder, 'open', 1, :created)
                """)
            try insert.bindText(id, named: ":id")
            try insert.bindText(date, named: ":date")
            try insert.bindText(folderName, named: ":folder")
            try insert.bindInt64(now, named: ":created")
            guard try insert.step() == .done else {
                throw LibraryStoreError.invalidValue("session insert returned a row")
            }
        }
        return record
    }

    public func session(id: String) throws -> SessionRecord? {
        try sessionRow(id)
    }

    /// Every session, newest first (what the sessions list needs).
    public func sessions() throws -> [SessionRecord] {
        let statement = try db.prepare("""
            SELECT id, date, folder_name, status, rev, created_at, finalized_at
            FROM sessions ORDER BY created_at DESC, id
            """)
        var records: [SessionRecord] = []
        while try statement.step() == .row {
            records.append(try sessionRecord(statement))
        }
        return records
    }

    /// Forgets a session the owner removed from disk (an empty session folder
    /// that held nothing but its sidecar). Removes the row and, by cascade, its
    /// photos and decisions.
    ///
    /// Only a session the store believes holds no photos can be discarded: a
    /// folder removed out from under recorded photos is not an empty session but
    /// a lost one, and the row is the only record of what it held. A `finalized`
    /// session has no live folder, so it is refused too - its leftover rows are
    /// history, not a session to clean up.
    ///
    /// Returns false when nothing was discarded (unknown id, or refused).
    @discardableResult
    public func discardSession(sessionID: String) throws -> Bool {
        try db.transaction {
            guard let record = try sessionRow(sessionID) else { return false }
            guard record.status != .finalized else { return false }
            let count = try db.prepare("SELECT COUNT(*) FROM photos WHERE session_id = :id")
            try count.bindText(sessionID, named: ":id")
            guard try count.step() == .row, (count.int64(at: 0) ?? 0) == 0 else { return false }
            let delete = try db.prepare("DELETE FROM sessions WHERE id = :id")
            try delete.bindText(sessionID, named: ":id")
            guard try delete.step() == .done else {
                throw LibraryStoreError.invalidValue("session delete returned a row")
            }
            return true
        }
    }

    /// Reads a session and refuses the write unless it is `open`. This is the
    /// guard the upload and edit paths call: a `recovering` or `finalizing`
    /// session can never be modified, and a `finalized` one is gone for good.
    public func requireWritable(sessionID: String) throws -> SessionRecord {
        let record = try lockedWritableSession(sessionID)
        return record
    }

    /// `open` → `finalizing`. From here on edits and uploads are refused, which
    /// is what makes the physical file moves below safe.
    @discardableResult
    /// `expectedRev`: the revision the caller reviewed. Checked in the same
    /// transaction as the claim, so no edit can land between the check and the
    /// claim; a mismatch throws `revisionChanged` and changes nothing.
    public func beginFinalize(sessionID: String, expectedRev: Int64? = nil) throws -> SessionRecord {
        try transition(sessionID: sessionID, from: [.open], to: .finalizing, expectedRev: expectedRev)
    }

    /// `finalizing` → `open`, for a finalize that was refused before it moved
    /// anything (a still-arriving session, an undecided photo, a taken
    /// destination name, or another writer holding the folder). The session is
    /// writable again and a later finalize may retry; nothing was moved, so no
    /// recovery is owed.
    @discardableResult
    public func abandonFinalize(sessionID: String) throws -> SessionRecord {
        try db.transaction {
            let current = try lockedSession(sessionID)
            guard current.status == .finalizing else {
                throw transitionError(current, to: .open)
            }
            // Nothing moved, so nothing may stay queued: a staged row belongs to
            // a finalize this session no longer has (§2.4 step 4).
            try deleteStagedImmichRows(sessionID)
            return try setStatus(current, .open)
        }
    }

    /// `finalizing` → `finalized`, making the rows this finalize staged
    /// `pending` in the same transaction (§2.4 step 4). Either both happen or
    /// neither does, so a session can never be finalized with work in the queue
    /// hidden from the uploader.
    @discardableResult
    public func finalize(sessionID: String,
                         now: Int64 = LibraryStore.nowMilliseconds()) throws -> SessionRecord {
        try db.transaction {
            let current = try lockedSession(sessionID)
            guard current.status == .finalizing else {
                throw transitionError(current, to: .finalized)
            }
            try markStagedImmichRowsPending(sessionID)
            let update = try db.prepare("""
                UPDATE sessions SET status = 'finalized', finalized_at = :now, rev = rev + 1
                WHERE id = :id
                """)
            try update.bindInt64(now, named: ":now")
            try update.bindText(sessionID, named: ":id")
            guard try update.step() == .done else {
                throw LibraryStoreError.invalidValue("session update returned a row")
            }
            return try lockedSession(sessionID)
        }
    }

    /// Marks a session `recovering`: the crash journal was found, so every write
    /// is refused until `resumeFinalize` + `finalize` complete. Idempotent.
    @discardableResult
    public func markRecovering(sessionID: String) throws -> SessionRecord {
        // Staged rows are kept: a recovering session may already have moved the
        // files they describe, and only its eventual commit may publish them.
        try db.transaction {
            let current = try lockedSession(sessionID)
            if current.status == .recovering { return current }
            guard current.status == .open || current.status == .finalizing else {
                throw transitionError(current, to: .recovering)
            }
            return try setStatus(current, .recovering)
        }
    }

    /// `recovering` → `finalizing`, once the interrupted file moves were
    /// repaired. Not idempotent: exactly one request wins the resume, so a
    /// second one can't treat a live finalize as its own.
    @discardableResult
    public func resumeFinalize(sessionID: String) throws -> SessionRecord {
        try db.transaction {
            let current = try lockedSession(sessionID)
            guard current.status == .recovering else {
                throw transitionError(current, to: .finalizing)
            }
            return try setStatus(current, .finalizing)
        }
    }

    // MARK: Photos

    /// Inserts or replaces the metadata row for one stem and bumps `rev` when
    /// something actually changed. Disk reconciliation and the upload routes
    /// both write through here; foreign keys keep the session real.
    @discardableResult
    public func upsertPhoto(_ photo: PhotoRecord) throws -> SessionRecord {
        var photo = photo
        photo.stem = photo.stem.uppercased()
        return try db.transaction {
            let current = try lockedSession(photo.sessionID)
            if !current.status.acceptsWrites {
                throw notWritableError(current)
            }
            guard !photo.stem.isEmpty else {
                throw LibraryStoreError.invalidValue("photo stem must not be empty")
            }
            let existing = try photoRow(photo.sessionID, photo.stem)
            if existing == photo { return current }   // no change, no write, no new rev
            try writePhoto(photo)
            return try bumpRev(current)
        }
    }

    /// Rewrites a session's photo rows in one transaction: `change` gets the
    /// current rows (read under the write lock) and returns the rows to write
    /// and the stems to delete. Identical rows are skipped and `rev` is bumped
    /// once, only when something was written. Disk reconciliation uses this so
    /// a pass is all-or-nothing and never merges against a stale snapshot.
    @discardableResult
    public func updatePhotos(
        sessionID: String,
        _ change: ([String: PhotoRecord]) throws -> (upserts: [PhotoRecord], deletes: [String])
    ) throws -> SessionRecord {
        try db.transaction {
            let current = try lockedWritableSession(sessionID)
            var rows: [String: PhotoRecord] = [:]
            for row in try photos(sessionID: sessionID) { rows[row.stem] = row }
            let (upserts, deletes) = try change(rows)
            let upsertStems = upserts.map { $0.stem.uppercased() }
            let deleteStems = Set(deletes.map { $0.uppercased() })
            guard Set(upsertStems).count == upsertStems.count,
                  deleteStems.isDisjoint(with: upsertStems) else {
                throw LibraryStoreError.invalidValue("a stem is upserted or deleted more than once")
            }
            var wrote = false
            for var photo in upserts {
                photo.stem = photo.stem.uppercased()
                guard photo.sessionID == sessionID, !photo.stem.isEmpty else {
                    throw LibraryStoreError.invalidValue("photo row for another session or empty stem")
                }
                if rows[photo.stem] == photo { continue }
                try writePhoto(photo)
                wrote = true
            }
            for stem in deletes {
                let statement = try db.prepare(
                    "DELETE FROM photos WHERE session_id = :session AND stem = :stem")
                try statement.bindText(sessionID, named: ":session")
                try statement.bindText(stem.uppercased(), named: ":stem")
                guard try statement.step() == .done else {
                    throw LibraryStoreError.invalidValue("photo delete returned a row")
                }
                if db.changes > 0 { wrote = true }
            }
            return wrote ? try bumpRev(current) : current
        }
    }

    private func writePhoto(_ photo: PhotoRecord) throws {
        let statement = try db.prepare("""
            INSERT INTO photos
                (session_id, stem, jpg_name, jpg_size, jpg_sha256, jpg_mtime_ns,
                 jpg_state, jpg_received, raw_name, raw_size, raw_sha256,
                 raw_mtime_ns, raw_state, raw_received, preview_etag, exif_json)
            VALUES
                (:session, :stem, :jpg_name, :jpg_size, :jpg_sha, :jpg_mtime,
                 :jpg_state, :jpg_received, :raw_name, :raw_size, :raw_sha,
                 :raw_mtime, :raw_state, :raw_received, :etag, :exif)
            ON CONFLICT(session_id, stem) DO UPDATE SET
                jpg_name = excluded.jpg_name, jpg_size = excluded.jpg_size,
                jpg_sha256 = excluded.jpg_sha256, jpg_mtime_ns = excluded.jpg_mtime_ns,
                jpg_state = excluded.jpg_state, jpg_received = excluded.jpg_received,
                raw_name = excluded.raw_name, raw_size = excluded.raw_size,
                raw_sha256 = excluded.raw_sha256, raw_mtime_ns = excluded.raw_mtime_ns,
                raw_state = excluded.raw_state, raw_received = excluded.raw_received,
                preview_etag = excluded.preview_etag, exif_json = excluded.exif_json
            """)
        try statement.bindText(photo.sessionID, named: ":session")
        try statement.bindText(photo.stem, named: ":stem")
        try bindOptionalText(statement, photo.jpgName, named: ":jpg_name")
        try bindOptionalInt64(statement, photo.jpgSize, named: ":jpg_size")
        try bindOptionalText(statement, photo.jpgSHA256, named: ":jpg_sha")
        try bindOptionalInt64(statement, photo.jpgMTimeNS, named: ":jpg_mtime")
        try statement.bindText(photo.jpgState.rawValue, named: ":jpg_state")
        try statement.bindInt64(photo.jpgReceived, named: ":jpg_received")
        try bindOptionalText(statement, photo.rawName, named: ":raw_name")
        try bindOptionalInt64(statement, photo.rawSize, named: ":raw_size")
        try bindOptionalText(statement, photo.rawSHA256, named: ":raw_sha")
        try bindOptionalInt64(statement, photo.rawMTimeNS, named: ":raw_mtime")
        try statement.bindText(photo.rawState.rawValue, named: ":raw_state")
        try statement.bindInt64(photo.rawReceived, named: ":raw_received")
        try bindOptionalText(statement, photo.previewETag, named: ":etag")
        try bindOptionalText(statement, photo.exifJSON, named: ":exif")
        guard try statement.step() == .done else {
            throw LibraryStoreError.invalidValue("photo upsert returned a row")
        }
    }

    /// Removes a photo row (its folder was deleted or the file is gone).
    @discardableResult
    public func deletePhoto(sessionID: String, stem: String) throws -> SessionRecord {
        try db.transaction {
            let current = try lockedSession(sessionID)
            if !current.status.acceptsWrites {
                throw notWritableError(current)
            }
            let statement = try db.prepare(
                "DELETE FROM photos WHERE session_id = :session AND stem = :stem")
            try statement.bindText(sessionID, named: ":session")
            try statement.bindText(stem.uppercased(), named: ":stem")
            guard try statement.step() == .done else {
                throw LibraryStoreError.invalidValue("photo delete returned a row")
            }
            if db.changes == 0 { return current }
            return try bumpRev(current)
        }
    }

    public func photos(sessionID: String) throws -> [PhotoRecord] {
        let statement = try db.prepare("""
            SELECT session_id, stem, jpg_name, jpg_size, jpg_sha256, jpg_mtime_ns,
                   jpg_state, jpg_received, raw_name, raw_size, raw_sha256,
                   raw_mtime_ns, raw_state, raw_received, preview_etag, exif_json
            FROM photos WHERE session_id = :session ORDER BY stem
            """)
        try statement.bindText(sessionID, named: ":session")
        var records: [PhotoRecord] = []
        while try statement.step() == .row {
            records.append(try photoRecord(statement))
        }
        return records
    }

    /// Caches the EXIF summary the API derived from bytes it was already serving
    /// (docs/ARCHITECTURE.md §3.1). It never overwrites what is stored, but it
    /// is a change to `photos`, so it bumps `rev` (§2.4) — that is how a
    /// polling client learns the summary appeared. Only an open session takes
    /// it; any other leaves the column NULL.
    /// `source` is the row the EXIF was read for: the update applies only while
    /// the row still names the same files with the same size and mtime, so a
    /// summary of bytes a reconcile has since replaced is never cached.
    /// Returns the session with its new `rev`, or nil when nothing was written.
    @discardableResult
    public func setPhotoExif(sessionID: String, stem: String, json: String,
                             source: PhotoRecord) throws -> SessionRecord? {
        try db.transaction {
            let current = try lockedSession(sessionID)
            guard current.status.acceptsWrites else { return nil }
            let statement = try db.prepare("""
                UPDATE photos SET exif_json = :json
                WHERE session_id = :session AND stem = :stem AND exif_json IS NULL
                  AND jpg_name IS :jpg_name AND jpg_size IS :jpg_size AND jpg_mtime_ns IS :jpg_mtime
                  AND raw_name IS :raw_name AND raw_size IS :raw_size AND raw_mtime_ns IS :raw_mtime
                """)
            try bindOptionalText(statement, source.jpgName, named: ":jpg_name")
            try bindOptionalInt64(statement, source.jpgSize, named: ":jpg_size")
            try bindOptionalInt64(statement, source.jpgMTimeNS, named: ":jpg_mtime")
            try bindOptionalText(statement, source.rawName, named: ":raw_name")
            try bindOptionalInt64(statement, source.rawSize, named: ":raw_size")
            try bindOptionalInt64(statement, source.rawMTimeNS, named: ":raw_mtime")
            try statement.bindText(json, named: ":json")
            try statement.bindText(sessionID, named: ":session")
            try statement.bindText(stem.uppercased(), named: ":stem")
            guard try statement.step() == .done else {
                throw LibraryStoreError.invalidValue("photo exif update returned a row")
            }
            return db.changes > 0 ? try bumpRev(current) : nil
        }
    }

    // MARK: Decisions (per-field LWW)

    /// Merges a batch of edits into a session, one field at a time.
    ///
    /// A field is overwritten only when the incoming stamp is newer than the
    /// stored one; on an equal stamp the larger value wins (`keep` beats
    /// `reject` beats `undecided`, larger rotation/tilt, lexicographically
    /// larger crop). That tie-break is what makes the merge order-independent:
    /// two hosts applying the same batch in either order land on the same state.
    /// Stamps in the future are clamped to `now + 60 s` so a skewed client
    /// clock cannot pin a field forever. `rev` is bumped once, and only when at
    /// least one field actually changed.
    @discardableResult
    public func applyChanges(sessionID: String, changes: [SessionChange],
                             now: Int64 = LibraryStore.nowMilliseconds()) throws -> SessionRecord {
        try db.transaction {
            let current = try lockedSession(sessionID)
            if !current.status.acceptsWrites {
                throw notWritableError(current)
            }
            let ceiling = now + 60_000
            // Existing rows, read once: several changes may target one stem.
            var rows: [String: DecisionRecord] = [:]
            var changed = Set<String>()

            for change in changes {
                let stem = change.stem.uppercased()
                guard !stem.isEmpty else {
                    throw LibraryStoreError.invalidValue("change needs a stem")
                }
                var row: DecisionRecord
                if let stored = rows[stem] {
                    row = stored
                } else {
                    row = try decisionRow(sessionID, stem) ?? DecisionRecord(stem: stem)
                }
                let at = min(change.at, ceiling)

                switch change.value {
                case .decision(let value):
                    guard change.field == .decision else {
                        throw LibraryStoreError.invalidValue("decision value on \(change.field) change")
                    }
                    if Self.wins(at: at, storedAt: row.decisionAt,
                                 incoming: Self.decisionRank(value),
                                 stored: Self.decisionRank(row.decision)) {
                        row.decision = value
                        row.decisionAt = at
                        changed.insert(stem)
                    }
                case .rotation(let value):
                    guard change.field == .rotation else {
                        throw LibraryStoreError.invalidValue("rotation value on \(change.field) change")
                    }
                    guard (0...3).contains(value) else {
                        throw LibraryStoreError.invalidValue("rotation must be 0..3, got \(value)")
                    }
                    if Self.wins(at: at, storedAt: row.rotationAt,
                                 incoming: Int64(value), stored: Int64(row.rotation)) {
                        row.rotation = value
                        row.rotationAt = at
                        changed.insert(stem)
                    }
                case .tilt(let value):
                    guard change.field == .tilt else {
                        throw LibraryStoreError.invalidValue("tilt value on \(change.field) change")
                    }
                    guard value.isFinite, (-45...45).contains(value) else {
                        throw LibraryStoreError.invalidValue("tilt must be -45..45, got \(value)")
                    }
                    if Self.wins(at: at, storedAt: row.tiltAt,
                                 incoming: value, stored: row.tilt) {
                        row.tilt = value
                        row.tiltAt = at
                        changed.insert(stem)
                    }
                case .crop(let value):
                    guard change.field == .crop else {
                        throw LibraryStoreError.invalidValue("crop value on \(change.field) change")
                    }
                    if let value, !Self.isValid(crop: value) {
                        throw LibraryStoreError.invalidValue("crop must be inside 0...1")
                    }
                    if Self.wins(at: at, storedAt: row.cropAt,
                                 incoming: Self.cropOrderKey(value),
                                 stored: Self.cropOrderKey(row.crop)) {
                        row.crop = value
                        row.cropAt = at
                        changed.insert(stem)
                    }
                }
                rows[stem] = row
            }

            guard !changed.isEmpty else { return current }
            for stem in changed {
                guard let row = rows[stem] else { continue }
                let statement = try db.prepare("""
                    INSERT INTO decisions
                        (session_id, stem, decision, decision_at, rotation, rotation_at,
                         crop_json, crop_at, tilt, tilt_at)
                    VALUES (:session, :stem, :decision, :decision_at, :rotation,
                            :rotation_at, :crop, :crop_at, :tilt, :tilt_at)
                    ON CONFLICT(session_id, stem) DO UPDATE SET
                        decision = excluded.decision, decision_at = excluded.decision_at,
                        rotation = excluded.rotation, rotation_at = excluded.rotation_at,
                        crop_json = excluded.crop_json, crop_at = excluded.crop_at,
                        tilt = excluded.tilt, tilt_at = excluded.tilt_at
                    """)
                try statement.bindText(sessionID, named: ":session")
                try statement.bindText(row.stem, named: ":stem")
                try statement.bindText(row.decision.rawValue, named: ":decision")
                try statement.bindInt64(row.decisionAt, named: ":decision_at")
                try statement.bindInt64(Int64(row.rotation), named: ":rotation")
                try statement.bindInt64(row.rotationAt, named: ":rotation_at")
                try bindOptionalText(statement, Self.encode(crop: row.crop), named: ":crop")
                try statement.bindInt64(row.cropAt, named: ":crop_at")
                try statement.bindDouble(row.tilt, named: ":tilt")
                try statement.bindInt64(row.tiltAt, named: ":tilt_at")
                guard try statement.step() == .done else {
                    throw LibraryStoreError.invalidValue("decision upsert returned a row")
                }
            }
            return try bumpRev(current)
        }
    }

    public func decisions(sessionID: String) throws -> [DecisionRecord] {
        let statement = try db.prepare("""
            SELECT stem, decision, decision_at, rotation, rotation_at,
                   crop_json, crop_at, tilt, tilt_at
            FROM decisions WHERE session_id = :session ORDER BY stem
            """)
        try statement.bindText(sessionID, named: ":session")
        var records: [DecisionRecord] = []
        while try statement.step() == .row {
            records.append(try decisionRecord(statement))
        }
        return records
    }

    // MARK: Detail and queue

    /// The whole session as the API serves it, or nil when it does not exist.
    public func detail(sessionID: String) throws -> LibrarySessionDetail? {
        try db.transaction(immediate: false) {
            guard let session = try sessionRow(sessionID) else { return nil }
            return LibrarySessionDetail(session: session,
                                        photos: try photos(sessionID: sessionID),
                                        decisions: try decisions(sessionID: sessionID))
        }
    }

    public func immichQueue(sessionID: String) throws -> [ImmichQueueRecord] {
        let statement = try db.prepare("""
            SELECT id, session_id, date, stem, kind, archive_path, capture_mtime,
                   edit_json, status, immich_asset_id, attempts, next_retry_at,
                   last_error, completed_at, pruned_at
            FROM immich_queue WHERE session_id = :session ORDER BY id
            """)
        try statement.bindText(sessionID, named: ":session")
        var records: [ImmichQueueRecord] = []
        while try statement.step() == .row {
            records.append(try immichQueueRecord(statement))
        }
        return records
    }

    // MARK: Row helpers

    private func lockedSession(_ id: String) throws -> SessionRecord {
        guard let record = try sessionRow(id) else {
            throw LibraryStoreError.sessionNotFound(id)
        }
        return record
    }

    private func lockedWritableSession(_ id: String) throws -> SessionRecord {
        let record = try lockedSession(id)
        guard record.status.acceptsWrites else { throw notWritableError(record) }
        return record
    }

    private func notWritableError(_ record: SessionRecord) -> LibraryStoreError {
        record.status == .finalized
            ? .sessionFinalized(record.id)
            : .sessionNotWritable(id: record.id, status: record.status)
    }

    private func transitionError(_ record: SessionRecord,
                                 to target: LibrarySessionStatus) -> LibraryStoreError {
        .invalidTransition(id: record.id, from: record.status, to: target)
    }

    private func transition(sessionID: String, from allowed: Set<LibrarySessionStatus>,
                            to target: LibrarySessionStatus,
                            expectedRev: Int64? = nil) throws -> SessionRecord {
        try db.transaction {
            let current = try lockedSession(sessionID)
            guard allowed.contains(current.status) else {
                throw transitionError(current, to: target)
            }
            if let expectedRev, current.rev != expectedRev {
                throw LibraryStoreError.revisionChanged(id: current.id, expected: expectedRev,
                                                        actual: current.rev)
            }
            return try setStatus(current, target)
        }
    }

    private func setStatus(_ current: SessionRecord,
                           _ status: LibrarySessionStatus) throws -> SessionRecord {
        let statement = try db.prepare("""
            UPDATE sessions SET status = :status, rev = rev + 1 WHERE id = :id
            """)
        try statement.bindText(status.rawValue, named: ":status")
        try statement.bindText(current.id, named: ":id")
        guard try statement.step() == .done else {
            throw LibraryStoreError.invalidValue("status update returned a row")
        }
        var updated = current
        updated.status = status
        updated.rev = current.rev + 1
        return updated
    }

    private func bumpRev(_ current: SessionRecord) throws -> SessionRecord {
        let statement = try db.prepare("UPDATE sessions SET rev = rev + 1 WHERE id = :id")
        try statement.bindText(current.id, named: ":id")
        guard try statement.step() == .done else {
            throw LibraryStoreError.invalidValue("rev update returned a row")
        }
        var updated = current
        updated.rev = current.rev + 1
        return updated
    }

    private func sessionRow(_ id: String) throws -> SessionRecord? {
        let statement = try db.prepare("""
            SELECT id, date, folder_name, status, rev, created_at, finalized_at
            FROM sessions WHERE id = :id
            """)
        try statement.bindText(id, named: ":id")
        guard try statement.step() == .row else { return nil }
        return try sessionRecord(statement)
    }

    /// The sessions row mapping, shared with the sidecar import's tracking
    /// lookup so the two cannot drift.
    func sessionRecord(_ statement: SQLiteStatement) throws -> SessionRecord {
        guard let id = statement.text(at: 0), let date = statement.text(at: 1),
              let folder = statement.text(at: 2), let rawStatus = statement.text(at: 3),
              let status = LibrarySessionStatus(rawValue: rawStatus) else {
            throw LibraryStoreError.invalidValue("unreadable sessions row")
        }
        return SessionRecord(id: id, date: date, folderName: folder, status: status,
                             rev: statement.int64(at: 4) ?? 0,
                             createdAt: statement.int64(at: 5) ?? 0,
                             finalizedAt: statement.int64(at: 6))
    }

    private func photoRow(_ sessionID: String, _ stem: String) throws -> PhotoRecord? {
        let statement = try db.prepare("""
            SELECT session_id, stem, jpg_name, jpg_size, jpg_sha256, jpg_mtime_ns,
                   jpg_state, jpg_received, raw_name, raw_size, raw_sha256,
                   raw_mtime_ns, raw_state, raw_received, preview_etag, exif_json
            FROM photos WHERE session_id = :session AND stem = :stem
            """)
        try statement.bindText(sessionID, named: ":session")
        try statement.bindText(stem, named: ":stem")
        guard try statement.step() == .row else { return nil }
        return try photoRecord(statement)
    }

    private func photoRecord(_ statement: SQLiteStatement) throws -> PhotoRecord {
        guard let session = statement.text(at: 0), let stem = statement.text(at: 1),
              let jpgState = PhotoFileState(rawValue: statement.text(at: 6) ?? ""),
              let rawState = PhotoFileState(rawValue: statement.text(at: 12) ?? "") else {
            throw LibraryStoreError.invalidValue("unreadable photos row")
        }
        return PhotoRecord(
            sessionID: session, stem: stem,
            jpgName: statement.text(at: 2), jpgSize: statement.int64(at: 3),
            jpgSHA256: statement.text(at: 4), jpgMTimeNS: statement.int64(at: 5),
            jpgState: jpgState, jpgReceived: statement.int64(at: 7) ?? 0,
            rawName: statement.text(at: 8), rawSize: statement.int64(at: 9),
            rawSHA256: statement.text(at: 10), rawMTimeNS: statement.int64(at: 11),
            rawState: rawState, rawReceived: statement.int64(at: 13) ?? 0,
            previewETag: statement.text(at: 14), exifJSON: statement.text(at: 15))
    }

    private func decisionRow(_ sessionID: String, _ stem: String) throws -> DecisionRecord? {
        let statement = try db.prepare("""
            SELECT stem, decision, decision_at, rotation, rotation_at,
                   crop_json, crop_at, tilt, tilt_at
            FROM decisions WHERE session_id = :session AND stem = :stem
            """)
        try statement.bindText(sessionID, named: ":session")
        try statement.bindText(stem, named: ":stem")
        guard try statement.step() == .row else { return nil }
        return try decisionRecord(statement)
    }

    private func decisionRecord(_ statement: SQLiteStatement) throws -> DecisionRecord {
        guard let stem = statement.text(at: 0),
              let decision = Decision(rawValue: statement.text(at: 1) ?? "") else {
            throw LibraryStoreError.invalidValue("unreadable decisions row")
        }
        return DecisionRecord(
            stem: stem, decision: decision, decisionAt: statement.int64(at: 2) ?? 0,
            rotation: Int(statement.int64(at: 3) ?? 0),
            rotationAt: statement.int64(at: 4) ?? 0,
            crop: Self.decode(crop: statement.text(at: 5)),
            cropAt: statement.int64(at: 6) ?? 0,
            tilt: statement.double(at: 7) ?? 0,
            tiltAt: statement.int64(at: 8) ?? 0)
    }

    private func immichQueueRecord(_ statement: SQLiteStatement) throws -> ImmichQueueRecord {
        guard let session = statement.text(at: 1), let date = statement.text(at: 2),
              let stem = statement.text(at: 3),
              let kind = ImmichQueueEntry.Kind(rawValue: statement.text(at: 4) ?? ""),
              let path = statement.text(at: 5),
              let status = ImmichQueueRecord.Status(rawValue: statement.text(at: 8) ?? "") else {
            throw LibraryStoreError.invalidValue("unreadable immich_queue row")
        }
        return ImmichQueueRecord(
            id: statement.int64(at: 0) ?? 0, sessionID: session, date: date, stem: stem,
            kind: kind, archivePath: path, captureMTime: statement.int64(at: 6) ?? 0,
            editJSON: statement.text(at: 7), status: status,
            immichAssetID: statement.text(at: 9), attempts: statement.int64(at: 10) ?? 0,
            nextRetryAt: statement.int64(at: 11) ?? 0, lastError: statement.text(at: 12),
            completedAt: statement.int64(at: 13), prunedAt: statement.int64(at: 14))
    }

    private func bindOptionalText(_ statement: SQLiteStatement, _ value: String?,
                                  named name: String) throws {
        if let value {
            try statement.bindText(value, named: name)
        } else {
            try statement.bindNull(named: name)
        }
    }

    private func bindOptionalInt64(_ statement: SQLiteStatement, _ value: Int64?,
                                   named name: String) throws {
        if let value {
            try statement.bindInt64(value, named: name)
        } else {
            try statement.bindNull(named: name)
        }
    }

    // MARK: LWW ordering

    /// The merge rule for one field: strictly newer wins, an equal stamp is
    /// broken by the larger value.
    private static func wins<T: Comparable>(at: Int64, storedAt: Int64,
                                            incoming: T, stored: T) -> Bool {
        if at != storedAt { return at > storedAt }
        return incoming > stored
    }

    private static func decisionRank(_ decision: Decision) -> Int64 {
        switch decision {
        case .undecided: return 0
        case .reject: return 1
        case .keep: return 2
        }
    }

    /// Total order over `CropRect?` where nil sorts first.
    private static func cropOrderKey(_ crop: CropRect?) -> CropOrderKey {
        guard let crop else { return CropOrderKey([]) }
        return CropOrderKey([crop.x, crop.y, crop.w, crop.h])
    }

    /// Shared with the sidecar import: an imported crop must be one the store
    /// itself would accept.
    static func isValid(crop: CropRect) -> Bool {
        let values = [crop.x, crop.y, crop.w, crop.h]
        guard values.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              crop.w > 0, crop.h > 0 else { return false }
        return crop.x + crop.w <= 1.000_001 && crop.y + crop.h <= 1.000_001
    }

    static func encode(crop: CropRect?) -> String? {
        guard let crop else { return nil }
        // Sorted keys and shortest round-trip doubles: the spelling is stable
        // and the value reads back exactly, so the LWW compare against the
        // stored crop sees the same number that won.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(crop)).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func decode(crop text: String?) -> CropRect? {
        guard let text, let data = text.data(using: .utf8),
              let crop = try? JSONDecoder().decode(CropRect.self, from: data),
              isValid(crop: crop) else { return nil }
        return crop
    }
}
