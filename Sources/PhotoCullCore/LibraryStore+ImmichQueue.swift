import Foundation

// LibraryStore+ImmichQueue.swift — the durable Immich queue's write side
// (docs/ARCHITECTURE.md §2.3, §5).
//
// Finalize inserts the rows (`LibraryStore.finalize(immich:)`, in the same
// transaction that marks the session `finalized`). Every move after that goes
// through here, one row at a time:
//
//   pending ──nextDueImmichRow──▶ the row to upload ──markImmichUploaded──▶ done
//                                   │
//                                   ├──scheduleImmichRetry────▶ pending, due at failure + backoff
//                                   └──markImmichFailedPermanently──▶ failed (permanent, last_error)
//
// Exactly one uploader drains a library's queue: `ImmichUploader` holds an
// `flock` on `<root>/.photocull/immich.lock` for its whole lifetime
// (`PhotoCullHost/ImmichUploader.swift`), and a second one fails to start. That
// guarantee is what lets the queue stay this simple — a "claim" is only the read
// of the next due row, and a settle is a plain update by id. There is no lease,
// no ownership token and no `claimed` state, so nothing here has to be renewed
// or handed back: a process that dies mid-upload leaves a pending row that the
// next uploader reads at once.
//
// `attempts` counts failures, not reads. It is charged by the settle that
// records a failure, so a run stopped before it settled anything leaves the
// count — and the backoff — exactly where it was, and a photo that uploads on
// the first try records no attempt at all.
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

    /// True while the queue has no work left: a `done` row is uploaded, a
    /// `failed` row is settled for good (it waits for an explicit retry and
    /// never becomes due by itself), and only a `pending` row is work the
    /// uploader will pick up. This is the API's "immich idle".
    public var isIdle: Bool { pending == 0 }
}

/// What a failed attempt cost a row: its new attempt count and when it is due.
public struct ImmichRetry: Sendable, Equatable {
    /// Failures recorded so far, this one included.
    public var attempts: Int64
    /// When the row becomes due again.
    public var nextRetryAt: Int64

    public init(attempts: Int64, nextRetryAt: Int64) {
        self.attempts = attempts
        self.nextRetryAt = nextRetryAt
    }
}

extension LibraryStore {
    /// First retry delay of a failure (docs/ARCHITECTURE.md §5: 1–30 min).
    public static let immichRetryBaseMilliseconds: Int64 = 60_000
    /// Longest retry delay; the backoff doubles up to here.
    public static let immichRetryCeilingMilliseconds: Int64 = 30 * 60_000
    /// `last_error` is a diagnostic line, not a log file.
    public static let immichLastErrorLimit = 500

    /// Exponential backoff after `attempts` failed attempts: 1, 2, 4, 8, 16,
    /// then the 30-minute ceiling. The first failure already waits a minute.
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

    // MARK: - Reading the next row

    /// The next row to upload: pending and due, oldest retry time first.
    /// Read-only — this uploader is the only one on the root, so the row is its
    /// own until it settles it — and nil when nothing is due.
    public func nextDueImmichRow(now: Int64 = LibraryStore.nowMilliseconds())
        throws -> ImmichQueueRecord? {
        try withDatabase { db in
            let select = try db.prepare("""
                SELECT id FROM immich_queue
                WHERE status = 'pending' AND next_retry_at <= :now
                ORDER BY next_retry_at, id
                LIMIT 1
                """)
            try select.bindInt64(now, named: ":now")
            guard try select.step() == .row, let id = select.int64(at: 0) else { return nil }
            return try immichRow(db, id: id)
        }
    }

    // MARK: - Settling a row
    //
    // Every settle names its row by id and only touches a still-pending one, so
    // it can never overwrite a row this uploader already settled.

    /// `pending` → `done`: Immich holds these bytes (`created` or `duplicate`).
    /// `assetID` is the id Immich assigned, when the upload reported one — the
    /// column is what a future RAW+JPG `/api/stacks` needs.
    @discardableResult
    public func markImmichUploaded(id: Int64, assetID: String? = nil) throws -> Bool {
        try withDatabase { db in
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
        try withDatabase { db in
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

    /// Records a failed attempt: charges `attempts`, keeps the row `pending` and
    /// makes it due again after that attempt count's backoff, with the reason.
    /// Returns the new attempt count and retry time, or nil when the row is no
    /// longer pending.
    ///
    /// `now` is when the failure happened, not when the row was read, so a slow
    /// upload that gives up does not produce a retry that is already due.
    @discardableResult
    public func scheduleImmichRetry(id: Int64, lastError: String?,
                                    now: Int64 = LibraryStore.nowMilliseconds())
        throws -> ImmichRetry? {
        try withDatabase(immediate: true) { db in
            let read = try db.prepare(
                "SELECT attempts FROM immich_queue WHERE id = :id AND status = 'pending'")
            try read.bindInt64(id, named: ":id")
            guard try read.step() == .row else { return nil }
            let attempts = (read.int64(at: 0) ?? 0) + 1
            let at = now + Self.immichRetryDelay(attempts: attempts)
            let update = try db.prepare("""
                UPDATE immich_queue
                SET attempts = :attempts, next_retry_at = :at, last_error = :error
                WHERE id = :id AND status = 'pending'
                """)
            try update.bindInt64(attempts, named: ":attempts")
            try update.bindInt64(at, named: ":at")
            try bindOptional(update, Self.clip(lastError), named: ":error")
            try update.bindInt64(id, named: ":id")
            guard try update.step() == .done else {
                throw LibraryStoreError.invalidValue("immich update returned a row")
            }
            return db.changes == 1 ? ImmichRetry(attempts: attempts, nextRetryAt: at) : nil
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
    /// `next_retry_at`), or nil when nothing is pending. The uploader sleeps
    /// until then rather than polling.
    public func nextImmichRetryAt() throws -> Int64? {
        try withDatabase { db in
            let statement = try db.prepare(
                "SELECT MIN(next_retry_at) FROM immich_queue WHERE status = 'pending'")
            guard try statement.step() == .row, !statement.isNull(at: 0) else { return nil }
            return statement.int64(at: 0)
        }
    }

    /// Every `failed` row, oldest first (`GET /api/immich/status`): what the
    /// queue gave up on and why, so an owner can see it from the UI. Read-only,
    /// and a status body is a diagnostic, not an archive of every failure.
    public func immichFailedRows(limit: Int = 200) throws -> [ImmichQueueRecord] {
        try withDatabase { db in
            let statement = try db.prepare("""
                SELECT id FROM immich_queue WHERE status = 'failed'
                ORDER BY date, stem, id LIMIT :limit
                """)
            try statement.bindInt64(Int64(max(0, limit)), named: ":limit")
            var ids: [Int64] = []
            while try statement.step() == .row {
                if let id = statement.int64(at: 0) { ids.append(id) }
            }
            return ids.compactMap { try? immichRow(db, id: $0) }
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
