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

    public init(total: Int, keep: Int, reject: Int) {
        self.total = total
        self.keep = keep
        self.reject = reject
    }

    public var undecided: Int { max(0, total - keep - reject) }
}

extension LibraryStore {
    /// Every session's rollup in one pass, keyed by session id. A session with
    /// no photos is absent (the caller shows zeros).
    public func cullCounts() throws -> [String: SessionCullCounts] {
        try withDatabase { db in
            // `photos` is truth for which stems a session has; `decisions` may
            // have no row at all for a stem, which counts as undecided.
            let statement = try db.prepare("""
                SELECT p.session_id,
                       COUNT(*),
                       COALESCE(SUM(CASE WHEN d.decision = 'keep' THEN 1 ELSE 0 END), 0),
                       COALESCE(SUM(CASE WHEN d.decision = 'reject' THEN 1 ELSE 0 END), 0)
                FROM photos p
                LEFT JOIN decisions d
                       ON d.session_id = p.session_id AND d.stem = p.stem
                GROUP BY p.session_id
                """)
            var counts: [String: SessionCullCounts] = [:]
            while try statement.step() == .row {
                guard let id = statement.text(at: 0) else {
                    throw LibraryStoreError.invalidValue("unreadable photo rollup row")
                }
                counts[id] = SessionCullCounts(total: Int(statement.int64(at: 1) ?? 0),
                                               keep: Int(statement.int64(at: 2) ?? 0),
                                               reject: Int(statement.int64(at: 3) ?? 0))
            }
            return counts
        }
    }
}
