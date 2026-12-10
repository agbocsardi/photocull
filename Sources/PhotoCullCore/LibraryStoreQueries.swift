import Foundation

// LibraryStoreQueries.swift — read-only rollups the HTTP API needs
// (docs/ARCHITECTURE.md §3.1), kept out of LibraryStore.swift so that file
// stays the single owner of the schema and its write paths.
//
// These are plain reads on the store's connection: no transaction of their own,
// no writes, nothing that could bump `rev`.

/// Decision rollup of one session: how many photos it has and how they were
/// culled. `undecided` is derived, so it can never disagree with the total.
public struct SessionCullCounts: Sendable, Equatable {
    public var total: Int
    public var keep: Int
    public var reject: Int
    /// Photos the store holds a saved crop for: the sidebar's crop badge.
    public var cropped: Int

    public init(total: Int, keep: Int, reject: Int, cropped: Int = 0) {
        self.total = total
        self.keep = keep
        self.reject = reject
        self.cropped = cropped
    }

    public var undecided: Int { max(0, total - keep - reject) }
}

/// Per-file upload progress of one session (docs/ARCHITECTURE.md §3.1): how many
/// declared files are `complete` and how many must still arrive.
public struct SessionUploadProgress: Sendable, Equatable {
    /// Declared files whose bytes are verified on the host.
    public var verified: Int
    /// Declared files that must arrive. A rejected photo's RAW is never sent, so
    /// it is not required — the same rule the finalize refusal applies.
    public var required: Int

    public init(verified: Int, required: Int) {
        self.verified = verified
        self.required = required
    }
}

extension LibraryStore {
    /// Every session's rollup in one pass, keyed by session id. A session with
    /// no photos is absent (the caller shows zeros).
    public func cullCounts() throws -> [String: SessionCullCounts] {
        try withDatabase { db in
            // `photos` is truth for which stems a session has; `decisions` may
            // have no row at all for a stem, which counts as undecided.
            let statement = try db.prepare(Self.cullCountsColumns + " GROUP BY p.session_id")
            var counts: [String: SessionCullCounts] = [:]
            while try statement.step() == .row {
                guard let id = statement.text(at: 0) else {
                    throw LibraryStoreError.invalidValue("unreadable photo rollup row")
                }
                counts[id] = SessionCullCounts(total: Int(statement.int64(at: 1) ?? 0),
                                               keep: Int(statement.int64(at: 2) ?? 0),
                                               reject: Int(statement.int64(at: 3) ?? 0),
                                               cropped: Int(statement.int64(at: 4) ?? 0))
            }
            return counts
        }
    }

    /// The same rollup for one session. No `GROUP BY`, so a session with no
    /// photos still answers one row of zeros.
    public func cullCounts(sessionID: String) throws -> SessionCullCounts {
        try withDatabase { db in
            let statement = try db.prepare(Self.cullCountsColumns
                + " WHERE p.session_id = :session")
            try statement.bindText(sessionID, named: ":session")
            guard try statement.step() == .row else {
                throw LibraryStoreError.invalidValue("unreadable photo rollup row")
            }
            return SessionCullCounts(total: Int(statement.int64(at: 1) ?? 0),
                                     keep: Int(statement.int64(at: 2) ?? 0),
                                     reject: Int(statement.int64(at: 3) ?? 0),
                                     cropped: Int(statement.int64(at: 4) ?? 0))
        }
    }

    /// Every session's upload progress in one pass, keyed by session id. A
    /// session with no photos is absent (the caller shows zeros).
    public func uploadProgress() throws -> [String: SessionUploadProgress] {
        try withDatabase { db in
            let statement = try db.prepare(Self.uploadProgressColumns + " GROUP BY p.session_id")
            var progress: [String: SessionUploadProgress] = [:]
            while try statement.step() == .row {
                guard let id = statement.text(at: 0) else {
                    throw LibraryStoreError.invalidValue("unreadable upload progress row")
                }
                progress[id] = SessionUploadProgress(verified: Int(statement.int64(at: 1) ?? 0),
                                                     required: Int(statement.int64(at: 2) ?? 0))
            }
            return progress
        }
    }

    /// The same progress for one session.
    public func uploadProgress(sessionID: String) throws -> SessionUploadProgress {
        try withDatabase { db in
            let statement = try db.prepare(Self.uploadProgressColumns
                + " WHERE p.session_id = :session")
            try statement.bindText(sessionID, named: ":session")
            guard try statement.step() == .row else {
                throw LibraryStoreError.invalidValue("unreadable upload progress row")
            }
            return SessionUploadProgress(verified: Int(statement.int64(at: 1) ?? 0),
                                         required: Int(statement.int64(at: 2) ?? 0))
        }
    }

    /// The `SELECT` both `cullCounts` forms share (columns stay in this order).
    private static let cullCountsColumns = """
        SELECT p.session_id,
               COUNT(*),
               COALESCE(SUM(CASE WHEN d.decision = 'keep' THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN d.decision = 'reject' THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN d.crop_json IS NOT NULL THEN 1 ELSE 0 END), 0)
        FROM photos p
        LEFT JOIN decisions d
               ON d.session_id = p.session_id AND d.stem = p.stem
        """

    /// The `SELECT` both `uploadProgress` forms share. `required` mirrors
    /// `CoreFinalizer.refuseStillArriving`: a declared JPG must always arrive,
    /// a declared RAW only while its photo is not rejected. `verified` counts
    /// the required files that are complete, so it never exceeds `required`.
    private static let uploadProgressColumns = """
        SELECT p.session_id,
               COALESCE(SUM(CASE WHEN p.jpg_name IS NOT NULL AND p.jpg_state = 'complete'
                            THEN 1 ELSE 0 END), 0)
             + COALESCE(SUM(CASE WHEN p.raw_name IS NOT NULL AND p.raw_state = 'complete'
                             AND COALESCE(d.decision, 'undecided') <> 'reject'
                            THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN p.jpg_name IS NOT NULL THEN 1 ELSE 0 END), 0)
             + COALESCE(SUM(CASE WHEN p.raw_name IS NOT NULL
                             AND COALESCE(d.decision, 'undecided') <> 'reject'
                            THEN 1 ELSE 0 END), 0)
        FROM photos p
        LEFT JOIN decisions d
               ON d.session_id = p.session_id AND d.stem = p.stem
        """
}
