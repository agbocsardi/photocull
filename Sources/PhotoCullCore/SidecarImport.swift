import Foundation

// SidecarImport.swift — the one-time `.photocull.json` auto-import
// (docs/ARCHITECTURE.md §2.4).
//
// Go-app sidecar round-tripping is retired: once a folder has a session in
// `state.db`, that database is the only place decisions live. When a session
// folder is opened for the first time, whatever the legacy sidecar still holds
// is imported once and then never read again. The sidecar itself is only ever
// read: this file never writes or deletes it, so a session imported here can be
// checked against the file it came from.
//
// Session identity
// ----------------
// A folder is identified in `sessions` by its `folder_name` while its session
// has not been finalized: the finalized session's folder is deleted by Finalize,
// so a folder that appears again (a re-imported card, a second shoot) is a new
// session, never a re-opened finalized one. The session `id` is assigned here as
// an opaque lowercase UUID (§2.3 keys sessions by an opaque id, not by the bare
// date) and is never derived from the folder name, so a later folder with the
// same name cannot collide with a finalized one.
//
// `date` (the `archive/<date>/` bucket) is the folder name when it is shaped
// like `YYYY-MM-DD` and `undated` otherwise, matching §2.3; the shape is checked,
// not the calendar.
//
// What is imported
// ----------------
// decisions, crops, tilts and quarter turns, using the existing `Session`
// decoding code. Each field keeps its own sidecar stamp, and a field the
// sidecar never stamped is stored with stamp 0: it lands in the store (so it is
// visible and survives) and loses to any later stamped edit, exactly as the LWW
// rule in `LibraryStore.applyChanges` promises. Stamps are clamped to
// `now + 60 s` like any other writer's, so a skewed legacy clock cannot pin a
// field forever.
//
// `last_index` (the Go app's cursor) and the sidecar's `version` have no
// equivalent in `state.db` and are dropped.
//
// What is not imported
// --------------------
// Photos. `photos` is populated by disk reconciliation from the files that are
// actually in the folder, not by the sidecar; the imported decision rows simply
// attach to those stems when reconciliation runs.
//
// Guarantees
// ----------
// * Exactly once: the tracking row is written in the same transaction as the
//   imported rows, and a second open of a tracked folder returns the existing
//   session without importing or bumping `rev`.
// * Atomic: session row and every decision row are one `BEGIN IMMEDIATE`
//   transaction, so a crash mid-import leaves no session at all and the
//   untouched sidecar is imported on the next open.
// * A missing or corrupt sidecar creates an empty session and leaves the folder
//   alone; a single unusable value (say a crop outside 0...1) is dropped
//   instead of throwing the rest of the folder away. An unreadable sidecar (an
//   I/O error, as opposed to absent or malformed) is reported instead of being
//   treated as empty, so legacy decisions are never discarded silently.
// * The sidecar is read without taking the session folder lock: this folder has
//   no session yet, so no Finalize or session writer can be holding it, and the
//   read happens before the store's write lock is taken.

/// What opening an inbox folder did (see `LibraryStore.openInboxFolder`).
public struct SessionOpenResult: Sendable, Equatable {
    public enum Outcome: String, Sendable {
        /// The folder was already tracked: nothing was read or written.
        case tracked
        /// A session was created and the sidecar's values were imported.
        case imported
        /// A session was created; the sidecar was absent, corrupt or empty.
        case created
    }

    public var session: SessionRecord
    public var outcome: Outcome
    /// Number of stems that contributed at least one non-default value.
    public var importedStems: Int

    public init(session: SessionRecord, outcome: Outcome, importedStems: Int) {
        self.session = session
        self.outcome = outcome
        self.importedStems = importedStems
    }
}

extension LibraryStore {
    /// Directory under the library root that holds open session folders (§2.1).
    public static let inboxDirectoryName = "inbox"

    /// How far ahead of `now` an imported stamp may be, matching the clamp
    /// `applyChanges` applies to every other writer.
    public static let importedStampTolerance: Int64 = 60_000

    /// The inbox a host scans: `<root>/inbox` unless the host passes its own
    /// configured folder (`PCConfig.paths.inbox` may end in any name, and the
    /// owner's `paths.inbox` is the folder PhotoCull itself reads and writes).
    public func inboxURL(_ inbox: URL? = nil) -> URL {
        inbox ?? rootURL.appendingPathComponent(Self.inboxDirectoryName, isDirectory: true)
    }

    /// Opens `inbox/<folderName>`: returns the session that already tracks this
    /// folder, or creates one and imports the legacy `.photocull.json` once.
    ///
    /// The folder must exist; its name must be a single path component and must
    /// not start with a dot (dot entries are never session folders). `inbox` is
    /// the folder to look in when the host's configured inbox is not
    /// `<root>/inbox`.
    public func openInboxFolder(_ folderName: String, inbox: URL? = nil,
                                now: Int64 = LibraryStore.nowMilliseconds()) throws -> SessionOpenResult {
        try Self.validateInboxFolderName(folderName)
        let folder = inboxURL(inbox).appendingPathComponent(folderName, isDirectory: true)
        // lstat, not fileExists: a symlink in the inbox is never a session folder.
        var st = stat()
        guard lstat(folder.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw LibraryStoreError.invalidValue("not an inbox folder: \(folderName)")
        }

        if let tracked = try trackedSession(folderName: folderName) {
            return SessionOpenResult(session: tracked, outcome: .tracked, importedStems: 0)
        }

        // Decode before taking the write lock: this reads a file, and a crash
        // here has written nothing. The rows below carry the sidecar's stamps,
        // so nothing else needs the file afterwards. A folder some finalized
        // session already owned is never imported from: Finalize commits before
        // it deletes the folder, so its sidecar may be that session's leftover.
        let rows = try wasFinalized(folderName: folderName) ? []
            : try SidecarImport.rows(folder: folder, ceiling: now + Self.importedStampTolerance)

        return try withDatabase(immediate: true) { db in
            // Re-check under the write lock: another host may have opened the
            // same folder between the read above and here.
            if let tracked = try trackedSession(folderName: folderName, database: db) {
                return SessionOpenResult(session: tracked, outcome: .tracked, importedStems: 0)
            }
            let rows = try wasFinalized(folderName: folderName, database: db) ? [] : rows
            let record = SessionRecord(id: UUID().uuidString.lowercased(),
                                       date: Self.date(forInboxFolder: folderName),
                                       folderName: folderName,
                                       status: .open,
                                       rev: 1,
                                       createdAt: now)
            let insert = try db.prepare("""
                INSERT INTO sessions (id, date, folder_name, status, rev, created_at)
                VALUES (:id, :date, :folder, 'open', 1, :created)
                """)
            try insert.bindText(record.id, named: ":id")
            try insert.bindText(record.date, named: ":date")
            try insert.bindText(record.folderName, named: ":folder")
            try insert.bindInt64(now, named: ":created")
            guard try insert.step() == .done else {
                throw LibraryStoreError.invalidValue("session insert returned a row")
            }

            if !rows.isEmpty {
                // One statement, reset per row: the import is a bulk replay, not
                // a merge, so the values go in exactly as the sidecar holds
                // them instead of being re-ranked against the defaults.
                let statement = try db.prepare("""
                    INSERT INTO decisions
                        (session_id, stem, decision, decision_at, rotation, rotation_at,
                         crop_json, crop_at, tilt, tilt_at)
                    VALUES (:session, :stem, :decision, :decision_at, :rotation,
                            :rotation_at, :crop, :crop_at, :tilt, :tilt_at)
                    """)
                for row in rows {
                    statement.reset()
                    statement.clearBindings()
                    try statement.bindText(record.id, named: ":session")
                    try statement.bindText(row.stem, named: ":stem")
                    try statement.bindText(row.decision.rawValue, named: ":decision")
                    try statement.bindInt64(row.decisionAt, named: ":decision_at")
                    try statement.bindInt64(Int64(row.rotation), named: ":rotation")
                    try statement.bindInt64(row.rotationAt, named: ":rotation_at")
                    try bindImported(row.crop.flatMap(Self.encode(crop:)), named: ":crop",
                                     to: statement)
                    try statement.bindInt64(row.cropAt, named: ":crop_at")
                    try statement.bindDouble(row.tilt, named: ":tilt")
                    try statement.bindInt64(row.tiltAt, named: ":tilt_at")
                    guard try statement.step() == .done else {
                        throw LibraryStoreError.invalidValue("decision insert returned a row")
                    }
                }
            }

            // `rev` stays at the creation value: the import is part of creating
            // the session, not a change on top of it.
            return SessionOpenResult(session: record,
                                     outcome: rows.isEmpty ? .created : .imported,
                                     importedStems: rows.count)
        }
    }

    // MARK: Tracking lookup

    /// The session that owns this folder, if the folder is still tracked. A
    /// finalized session does not count: Finalize deletes its folder, so a
    /// folder that exists again under the same name is a new session.
    private func trackedSession(folderName: String) throws -> SessionRecord? {
        try withDatabase { db in try trackedSession(folderName: folderName, database: db) }
    }

    private func trackedSession(folderName: String,
                                database: SQLiteDatabase) throws -> SessionRecord? {
        let statement = try database.prepare("""
            SELECT id, date, folder_name, status, rev, created_at, finalized_at
            FROM sessions
            WHERE folder_name = :folder AND status <> 'finalized'
            ORDER BY created_at DESC, id DESC
            LIMIT 1
            """)
        try statement.bindText(folderName, named: ":folder")
        guard try statement.step() == .row else { return nil }
        return try sessionRecord(statement)
    }

    private func wasFinalized(folderName: String) throws -> Bool {
        try withDatabase { db in try wasFinalized(folderName: folderName, database: db) }
    }

    private func wasFinalized(folderName: String, database: SQLiteDatabase) throws -> Bool {
        let statement = try database.prepare(
            "SELECT 1 FROM sessions WHERE folder_name = :folder AND status = 'finalized' LIMIT 1")
        try statement.bindText(folderName, named: ":folder")
        return try statement.step() == .row
    }

    // MARK: Names

    static func validateInboxFolderName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              name.utf8.first != UInt8(ascii: ".") else {
            throw LibraryStoreError.invalidValue("not an inbox folder name: \(name)")
        }
    }

    /// `sessions.date` for a folder (§2.3): the folder name when it is a plain
    /// `YYYY-MM-DD` date, else `undated`.
    static func date(forInboxFolder name: String) -> String {
        let bytes = Array(name.utf8)
        guard bytes.count == 10 else { return "undated" }
        for (index, byte) in bytes.enumerated() {
            if index == 4 || index == 7 {
                guard byte == UInt8(ascii: "-") else { return "undated" }
            } else {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else {
                    return "undated"
                }
            }
        }
        return name
    }
}

/// One `decisions` row the sidecar contributes.
private struct ImportedDecisionRow {
    var stem: String
    var decision: Decision
    var decisionAt: Int64
    var rotation: Int
    var rotationAt: Int64
    var crop: CropRect?
    var cropAt: Int64
    var tilt: Double
    var tiltAt: Int64
}

/// Reads a folder's legacy sidecar and turns it into store rows. Stateless:
/// the caller owns the transaction and the folder.
private enum SidecarImport {
    /// Upper bound on a legacy sidecar: far above any real one, but a planted
    /// huge file cannot exhaust memory.
    static let maxBytes = 64 << 20

    /// The folder's `.photocull.json`, read relative to the pinned folder with
    /// no-follow opens (`Data(contentsOf:)` follows a symlink out of the
    /// library). Missing or corrupt decodes as empty; anything but a regular
    /// file (a symlink, a folder) is an error, so the folder is not imported.
    static func read(folder: URL) throws -> Session {
        let directory = try FinalizeDirectory(folder)
        var st = stat()
        guard fstatat(directory.fd, Session.fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return Session.fresh() }
            throw finalizePOSIX("stat \(folder.path)/\(Session.fileName)")
        }
        let data = try directory.readRegular(Session.fileName, maxBytes: maxBytes)
        return try Session.decode(data: data, strict: false)
    }

    /// The decision rows `folder` contributes, sorted by stem. A missing or
    /// corrupt sidecar yields none (decoded as empty, like `Session.load`).
    static func rows(folder: URL, ceiling: Int64) throws -> [ImportedDecisionRow] {
        let sidecar = try read(folder: folder)
        var stems = Set(sidecar.decisions.keys)
        stems.formUnion(sidecar.crops.keys)
        stems.formUnion(sidecar.tilts.keys)
        stems.formUnion(sidecar.rotations.keys)
        stems.formUnion(sidecar.stamps.keys)

        var rows: [ImportedDecisionRow] = []
        for stem in stems.sorted() {
            let key = stem.uppercased()
            guard !key.isEmpty else { continue }   // a row needs a stem
            let decision = sidecar.get(key)
            // `Session.setQuarter` keeps turns in 0..3; replay that rule so a
            // legacy 4 or -1 reads as "no turn" instead of an invalid row.
            let rotation = ((sidecar.quarterTurns(for: key) % 4) + 4) % 4
            let tilt = sidecar.tilt(for: key)
            // A rect the store would refuse (`applyChanges` rejects anything
            // outside 0...1) is dropped rather than failing the whole folder.
            let crop = sidecar.crop(for: key).flatMap { LibraryStore.isValid(crop: $0) ? $0 : nil }
            // A stem with only default values still matters when any field
            // carries a stamp: that is a stamped clear, and dropping it would
            // let an older edit win again.
            let stamped = SessionField.allCases.contains { sidecar.stamp(key, $0) > 0 }
            guard stamped || decision != .undecided || rotation != 0 || tilt != 0 || crop != nil else {
                continue
            }
            rows.append(ImportedDecisionRow(
                stem: key,
                decision: decision,
                decisionAt: stamp(sidecar, key, .decision, ceiling: ceiling),
                rotation: rotation,
                rotationAt: stamp(sidecar, key, .rotation, ceiling: ceiling),
                crop: crop,
                cropAt: stamp(sidecar, key, .crop, ceiling: ceiling),
                tilt: tilt,
                tiltAt: stamp(sidecar, key, .tilt, ceiling: ceiling)))
        }
        return rows
    }

    /// The sidecar's stamp for one field, clamped like every other writer's.
    /// Unstamped fields keep stamp 0, so they lose to any later real edit.
    private static func stamp(_ sidecar: Session, _ stem: String, _ field: SessionField,
                              ceiling: Int64) -> Int64 {
        min(sidecar.stamp(stem, field), ceiling)
    }
}

/// Binds an optional text column the way `LibraryStore` does.
private func bindImported(_ value: String?, named name: String,
                          to statement: SQLiteStatement) throws {
    if let value {
        try statement.bindText(value, named: name)
    } else {
        try statement.bindNull(named: name)
    }
}
