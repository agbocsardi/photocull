import Foundation

// LibraryStore+ImmichQueue.swift — the durable Immich queue's write side
// (docs/ARCHITECTURE.md §2.3, §5).
//
// Finalize inserts the rows (`LibraryStore.finalize(immich:)`, in the same
// transaction that marks the session `finalized`). Every move after that goes
// through here, one transaction per row:
//
//   pending ──claim──▶ pending, leased   ──markUploaded────▶ done
//                          │
//                          ├──scheduleRetry────▶ pending, next_retry_at = now + backoff
//                          ├──markFailed───────▶ failed (permanent, with last_error)
//                          └──releaseClaim─────▶ pending, due now (cancelled run)
//
// A claim is a guarded `UPDATE` inside `BEGIN IMMEDIATE`: the row is taken only
// while it is still pending and due, and the lease is written in the same
// statement. SQLite lets one writer through at a time, so of two uploaders on
// two connections the second one sees the first one's lease and takes nothing —
// a row is never uploaded twice. The lease is `next_retry_at` itself, so the
// schema needs no extra column or state: a process that dies mid-upload leaves
// a pending row that becomes due again when the lease runs out.
//
// `immich_queue` deliberately has no foreign key to `sessions`: the rows
// outlive the session's inbox folder and must survive its finalize.

/// How many rows of the Immich queue are in each state (`GET /api/health`).
public struct ImmichQueueCounts: Sendable, Equatable {
    public var pending: Int64
    public var done: Int64
    public var failed: Int64

    public init(pending: Int64 = 0, done: Int64 = 0, failed: Int64 = 0) {
        self.pending = pending
        self.done = done
        self.failed = failed
    }

    public var total: Int64 { pending + done + failed }

    /// True while nothing is queued or left over: the API's "immich idle".
    public var isIdle: Bool { total == 0 }
}

extension LibraryStore {
    /// First retry delay of a transient failure (docs/ARCHITECTURE.md §5: 1–30 min).
    public static let immichRetryBaseMilliseconds: Int64 = 60_000
    /// Longest retry delay; the backoff doubles up to here.
    public static let immichRetryCeilingMilliseconds: Int64 = 30 * 60_000
    /// How long a claim keeps another uploader away from a row. Longer than the
    /// ceiling because it also bounds how long a crashed upload hides its row.
    public static let immichClaimLeaseMilliseconds: Int64 = 30 * 60_000
    /// `last_error` is a diagnostic line, not a log file.
    public static let immichLastErrorLimit = 500

    /// Exponential backoff after `attempts` failed attempts: 1, 2, 4, 8, 16,
    /// then the 30-minute ceiling. `attempts` counts the claim the uploader is
    /// settling, so the first failure already waits a whole minute.
    public static func immichRetryDelay(attempts: Int64) -> Int64 {
        guard attempts > 1 else { return immichRetryBaseMilliseconds }
        var delay = immichRetryBaseMilliseconds
        var remaining = attempts - 1
        while remaining > 0 {
            delay *= 2
            if delay >= immichRetryCeilingMilliseconds {
                return immichRetryCeilingMilliseconds
            }
            remaining -= 1
        }
        return delay
    }

    // MARK: - Claim

    /// Takes up to `limit` due rows out of the queue for one uploader, oldest
    /// retry time first, and leases them until `now + lease`. `attempts` is
    /// incremented here, so the retry delay that follows a failure is computed
    /// from the attempt this claim represents.
    ///
    /// Returns the rows as they are after the claim (`attempts` and
    /// `next_retry_at` reflect the lease), so a caller can log what it took.
    @discardableResult
    public func claimImmichRows(now: Int64 = LibraryStore.nowMilliseconds(),
                                limit: Int = 32,
                                lease: Int64 = LibraryStore.immichClaimLeaseMilliseconds)
        throws -> [ImmichQueueRecord] {
        guard limit > 0 else { return [] }
        guard lease > 0 else {
            throw LibraryStoreError.invalidValue("an Immich claim needs a positive lease")
        }
        return try withDatabase(immediate: true) { db in
            let select = try db.prepare("""
                SELECT id FROM immich_queue
                WHERE status = 'pending' AND next_retry_at <= :now
                ORDER BY next_retry_at, id
                LIMIT :limit
                """)
            try select.bindInt64(now, named: ":now")
            try select.bindInt64(Int64(limit), named: ":limit")
            var ids: [Int64] = []
            while try select.step() == .row {
                guard let id = select.int64(at: 0) else {
                    throw LibraryStoreError.invalidValue("unreadable immich_queue id")
                }
                ids.append(id)
            }
            var claimed: [ImmichQueueRecord] = []
            for id in ids {
                // The guard is what makes a claim exactly-once even if a future
                // caller drops the transaction: only a still-due pending row is
                // taken, and the lease closes the window behind it.
                let update = try db.prepare("""
                    UPDATE immich_queue
                    SET attempts = attempts + 1, next_retry_at = :lease
                    WHERE id = :id AND status = 'pending' AND next_retry_at <= :now
                    """)
                try update.bindInt64(now + lease, named: ":lease")
                try update.bindInt64(id, named: ":id")
                try update.bindInt64(now, named: ":now")
                guard try update.step() == .done else {
                    throw LibraryStoreError.invalidValue("immich claim returned a row")
                }
                guard db.changes == 1, let row = try immichRow(db, id: id) else { continue }
                claimed.append(row)
            }
            return claimed
        }
    }

    // MARK: - Settling a claimed row

    /// `pending` → `done`: Immich holds these bytes (`created` or `duplicate`).
    /// `assetID` is the id Immich assigned, when the upload reported one — the
    /// column is what a future RAW+JPG `/api/stacks` needs. Returns false when
    /// the row is no longer pending (already settled by another caller).
    @discardableResult
    public func markImmichUploaded(id: Int64, assetID: String? = nil) throws -> Bool {
        try withDatabase(immediate: true) { db in
            let update = try db.prepare("""
                UPDATE immich_queue
                SET status = 'done', immich_asset_id = :asset, last_error = NULL,
                    next_retry_at = 0
                WHERE id = :id AND status = 'pending'
                """)
            try bindOptional(update, assetID, named: ":asset")
            try update.bindInt64(id, named: ":id")
            guard try update.step() == .done else {
                throw LibraryStoreError.invalidValue("immich update returned a row")
            }
            return db.changes == 1
        }
    }

    /// `pending` → `failed`: retrying cannot help (the source can never be read,
    /// or Immich refused it for good). Only this row is affected; the queue
    /// carries on with the rest. `lastError` is stored clipped to
    /// `immichLastErrorLimit` characters and must already be scrubbed of any
    /// API key by the caller.
    @discardableResult
    public func markImmichFailedPermanently(id: Int64, lastError: String?) throws -> Bool {
        try withDatabase(immediate: true) { db in
            let update = try db.prepare("""
                UPDATE immich_queue
                SET status = 'failed', last_error = :error, next_retry_at = 0
                WHERE id = :id AND status = 'pending'
                """)
            try bindOptional(update, Self.clip(lastError), named: ":error")
            try update.bindInt64(id, named: ":id")
            guard try update.step() == .done else {
                throw LibraryStoreError.invalidValue("immich update returned a row")
            }
            return db.changes == 1
        }
    }

    /// Keeps the row `pending` and makes it due again after the exponential
    /// backoff of its current attempt count, recording why. Returns the
    /// `next_retry_at` written, or nil when the row is no longer pending.
    @discardableResult
    public func scheduleImmichRetry(id: Int64, lastError: String?,
                                    now: Int64 = LibraryStore.nowMilliseconds())
        throws -> Int64? {
        try withDatabase(immediate: true) { db in
            guard let row = try immichRow(db, id: id), row.status == .pending else { return nil }
            let at = now + Self.immichRetryDelay(attempts: row.attempts)
            let update = try db.prepare("""
                UPDATE immich_queue
                SET next_retry_at = :at, last_error = :error
                WHERE id = :id AND status = 'pending'
                """)
            try update.bindInt64(at, named: ":at")
            try bindOptional(update, Self.clip(lastError), named: ":error")
            try update.bindInt64(id, named: ":id")
            guard try update.step() == .done else {
                throw LibraryStoreError.invalidValue("immich update returned a row")
            }
            return db.changes == 1 ? at : nil
        }
    }

    /// Gives a claimed row back without settling it: the upload never started
    /// (the run was cancelled), so the row is due again at once and no attempt
    /// is charged against it. The lease is what protects the row meanwhile.
    @discardableResult
    public func releaseImmichClaim(id: Int64,
                                   now: Int64 = LibraryStore.nowMilliseconds()) throws -> Bool {
        try withDatabase(immediate: true) { db in
            let update = try db.prepare("""
                UPDATE immich_queue SET next_retry_at = :now
                WHERE id = :id AND status = 'pending'
                """)
            try update.bindInt64(now, named: ":now")
            try update.bindInt64(id, named: ":id")
            guard try update.step() == .done else {
                throw LibraryStoreError.invalidValue("immich update returned a row")
            }
            return db.changes == 1
        }
    }

    // MARK: - Reading the queue

    /// Pending/done/failed counts, one query (`GET /api/health`, the UI badge).
    public func immichQueueCounts() throws -> ImmichQueueCounts {
        try withDatabase { db in
            let statement = try db.prepare(
                "SELECT status, COUNT(*) FROM immich_queue GROUP BY status")
            var counts = ImmichQueueCounts()
            while try statement.step() == .row {
                guard let status = ImmichQueueRecord.Status(rawValue: statement.text(at: 0) ?? "")
                else { throw LibraryStoreError.invalidValue("unreadable immich_queue status") }
                let count = statement.int64(at: 1) ?? 0
                switch status {
                case .pending: counts.pending = count
                case .done: counts.done = count
                case .failed: counts.failed = count
                }
            }
            return counts
        }
    }

    /// Requeues every failed row (`POST /api/immich/retry`), due at once and
    /// with a fresh attempt count so the backoff starts over. `last_error`
    /// stays as the reason it failed last time until it succeeds. Returns how
    /// many rows were requeued.
    @discardableResult
    public func retryFailedImmichRows(now: Int64 = LibraryStore.nowMilliseconds()) throws -> Int {
        try withDatabase(immediate: true) { db in
            let update = try db.prepare("""
                UPDATE immich_queue
                SET status = 'pending', attempts = 0, next_retry_at = :now
                WHERE status = 'failed'
                """)
            try update.bindInt64(now, named: ":now")
            guard try update.step() == .done else {
                throw LibraryStoreError.invalidValue("immich retry returned a row")
            }
            return Int(db.changes)
        }
    }

    /// When the pending queue next needs attention (the earliest
    /// `next_retry_at`, leases included), or nil when nothing is pending. The
    /// uploader sleeps until then rather than polling.
    public func nextImmichRetryAt() throws -> Int64? {
        try withDatabase { db in
            let statement = try db.prepare(
                "SELECT MIN(next_retry_at) FROM immich_queue WHERE status = 'pending'")
            guard try statement.step() == .row, !statement.isNull(at: 0) else { return nil }
            return statement.int64(at: 0)
        }
    }

    // MARK: - Row helpers

    /// One queue row by id. The column list and the mapping match
    /// `LibraryStore.immichQueueRecord`, which is private to its file.
    private func immichRow(_ db: SQLiteDatabase, id: Int64) throws -> ImmichQueueRecord? {
        let statement = try db.prepare("""
            SELECT id, session_id, date, stem, kind, archive_path, capture_mtime,
                   edit_json, status, immich_asset_id, attempts, next_retry_at,
                   last_error
            FROM immich_queue WHERE id = :id
            """)
        try statement.bindInt64(id, named: ":id")
        guard try statement.step() == .row else { return nil }
        guard let session = statement.text(at: 1), let date = statement.text(at: 2),
              let stem = statement.text(at: 3),
              let kind = ImmichQueueEntry.Kind(rawValue: statement.text(at: 4) ?? ""),
              let path = statement.text(at: 5),
              let status = ImmichQueueRecord.Status(rawValue: statement.text(at: 8) ?? "")
        else { throw LibraryStoreError.invalidValue("unreadable immich_queue row") }
        return ImmichQueueRecord(
            id: id, sessionID: session, date: date, stem: stem, kind: kind,
            archivePath: path, captureMTime: statement.int64(at: 6) ?? 0,
            editJSON: statement.text(at: 7), status: status,
            immichAssetID: statement.text(at: 9), attempts: statement.int64(at: 10) ?? 0,
            nextRetryAt: statement.int64(at: 11) ?? 0, lastError: statement.text(at: 12))
    }

    private func bindOptional(_ statement: SQLiteStatement, _ value: String?,
                              named name: String) throws {
        if let value {
            try statement.bindText(value, named: name)
        } else {
            try statement.bindNull(named: name)
        }
    }

    private static func clip(_ text: String?) -> String? {
        guard let text else { return nil }
        return text.count > immichLastErrorLimit ? String(text.prefix(immichLastErrorLimit)) : text
    }
}
