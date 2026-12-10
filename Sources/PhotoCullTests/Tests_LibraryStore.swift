import Foundation
import PhotoCullCore

// Covers LibraryStore (Sources/PhotoCullCore/LibraryStore.swift): the
// docs/ARCHITECTURE.md §2.3 schema and its migrations, the session state
// machine, the recovering guard, the per-field LWW merge and WAL concurrency.
//
// Every store is built in a throwaway directory under the harness temp root.
// Nothing here names a real library path, and nothing outside /tmp is written
// (scripts/check-all.sh points PC_TEST_ROOT into its run root).

/// Builds a store over a fresh temp root and returns both, so a check can close
/// the store and reopen the same root.
private func tempStoreRoot(_ tag: String) throws -> URL {
    try makeTempDir("library-store-\(tag)")
}

/// A connection handed to its own thread (LibraryStore is not Sendable, same
/// rule as SQLiteDatabase: one connection per thread at a time).
private final class ThreadedStore: @unchecked Sendable {
    let store: LibraryStore
    init(_ store: LibraryStore) { self.store = store }
}

/// The table names in the store's database.
private func storeTables(_ store: LibraryStore) throws -> Set<String> {
    let db = try SQLiteDatabase(path: store.databasePath)
    defer { db.close() }
    let statement = try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'")
    var names: Set<String> = []
    while try statement.step() == .row {
        if let name = statement.text(at: 0) { names.insert(name) }
    }
    return names
}

func suiteLibraryStore() throws {
    // MARK: migration from an empty root

    do {
        let root = try tempStoreRoot("migrate")
        defer { try? FileManager.default.removeItem(at: root) }
        let expectedPath = root.appendingPathComponent(".photocull/state.db").path

        check(!FileManager.default.fileExists(atPath: expectedPath),
              "state.db absent before the first open")
        let store = try LibraryStore(root: root)
        checkEqual(store.databasePath, expectedPath, "database lives at <root>/.photocull/state.db")
        check(FileManager.default.fileExists(atPath: expectedPath), "open creates state.db")
        checkEqual(try store.userVersion(), LibraryStore.schemaVersion, "schema migrated to v1")

        let tables = try storeTables(store)
        for table in ["sessions", "photos", "decisions", "immich_queue"] {
            check(tables.contains(table), "schema has the \(table) table")
        }

        // WAL + foreign keys are what the rest of the design relies on.
        let db = try SQLiteDatabase(path: store.databasePath)
        defer { db.close() }
        checkEqual(try db.journalMode(), "wal", "state.db is in WAL mode")
        checkEqual(try db.queryOne("PRAGMA foreign_keys") { $0.int64(at: 0) } ?? 0, 1,
                   "foreign keys are enforced")

        // The store refuses a photo for a session that does not exist, and the
        // foreign key is what would catch any path that forgot to check.
        var unknownSession = false
        do {
            try store.upsertPhoto(PhotoRecord(sessionID: "no-such-session", stem: "DSCF0001"))
        } catch LibraryStoreError.sessionNotFound("no-such-session") {
            unknownSession = true
        }
        check(unknownSession, "a photo for a missing session is refused")

        var orphanRejected = false
        do {
            try db.execute("INSERT INTO photos (session_id, stem) VALUES ('gone', 'X')")
        } catch let error as SQLiteError {
            // SQLITE_CONSTRAINT is 19.
            orphanRejected = error.code == 19
        }
        check(orphanRejected, "the photos foreign key rejects an orphan row")
        checkEqual(try store.photos(sessionID: "no-such-session").count, 0,
                   "the refused photo wrote nothing")
        store.close()
    }

    // MARK: reopen is idempotent

    do {
        let root = try tempStoreRoot("reopen")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let store = try LibraryStore(root: root)
            try store.createSession(id: "s1", date: "2026-12-09", folderName: "2026-12-09_a",
                                    now: 1_000)
            try store.applyChanges(sessionID: "s1", changes: [
                SessionChange(stem: "dscf0001", field: .decision, value: .decision(.keep), at: 10),
            ])
        }

        let reopened = try LibraryStore(root: root)
        defer { reopened.close() }
        checkEqual(try reopened.userVersion(), LibraryStore.schemaVersion,
                   "reopen does not re-run the migration")
        checkEqual(try reopened.session(id: "s1")?.status, .open, "session survived the reopen")
        checkEqual(try reopened.sessions().count, 1, "no duplicate session rows")
        checkEqual(try reopened.decisions(sessionID: "s1").first?.decision, .keep,
                   "decision survived the reopen")

        // Reopening a second time in the same process is equally harmless.
        let third = try LibraryStore(root: root)
        checkEqual(try third.userVersion(), LibraryStore.schemaVersion,
                   "third open stays at current schema version")
        third.close()
    }

    // MARK: session ids are opaque, not dates

    do {
        let root = try tempStoreRoot("ids")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "shoot-a", date: "2026-12-09", folderName: "2026-12-09_a")
        try store.createSession(id: "shoot-b", date: "2026-12-09", folderName: "2026-12-09_b")
        checkEqual(try store.sessions().count, 2, "two sessions on one date coexist")
        checkEqual(try store.session(id: "shoot-a")?.date, "2026-12-09", "same date, own row")

        var duplicateRejected = false
        do {
            try store.createSession(id: "shoot-a", date: "2026-12-09", folderName: "other")
        } catch LibraryStoreError.invalidValue {
            duplicateRejected = true
        }
        check(duplicateRejected, "creating an existing session id is refused")
        checkEqual(try store.session(id: "shoot-a")?.folderName, "2026-12-09_a",
                   "the refused create did not overwrite the session")

        checkEqual(try store.session(id: "nope"), nil, "unknown session reads as nil")
    }

    // MARK: open → finalizing → finalized, with the queue in the same transaction

    do {
        let root = try tempStoreRoot("transitions")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        let created = try store.createSession(id: "s", date: "2026-12-09",
                                              folderName: "2026-12-09_a", now: 500)
        checkEqual(created.status, .open, "new session is open")
        checkEqual(created.rev, 1, "new session starts at rev 1")
        checkEqual(try store.requireWritable(sessionID: "s").status, .open,
                   "an open session accepts writes")

        let finalizing = try store.beginFinalize(sessionID: "s")
        checkEqual(finalizing.status, .finalizing, "beginFinalize moves to finalizing")
        checkEqual(finalizing.rev, 2, "the status change bumps rev")

        // While finalizing, every write is refused.
        var editRefused: LibraryStoreError?
        do {
            try store.applyChanges(sessionID: "s", changes: [
                SessionChange(stem: "a", field: .decision, value: .decision(.keep), at: 1),
            ])
        } catch let error as LibraryStoreError { editRefused = error }
        checkEqual(editRefused, .sessionNotWritable(id: "s", status: .finalizing),
                   "edits are refused while finalizing")

        var uploadRefused: LibraryStoreError?
        do {
            try store.upsertPhoto(PhotoRecord(sessionID: "s", stem: "A"))
        } catch let error as LibraryStoreError { uploadRefused = error }
        checkEqual(uploadRefused, .sessionNotWritable(id: "s", status: .finalizing),
                   "uploads are refused while finalizing")

        // open → finalized directly (skipping finalizing) is illegal.
        do {
            let other = try LibraryStore(root: root)
            defer { other.close() }
            try other.createSession(id: "skipped", date: "2026-12-09", folderName: "x")
            var illegal = false
            do {
                try other.finalize(sessionID: "skipped")
            } catch LibraryStoreError.invalidTransition(id: "skipped", from: .open, to: .finalized) {
                illegal = true
            }
            check(illegal, "finalize without finalizing is refused")
            checkEqual(try other.session(id: "skipped")?.status, .open,
                       "the refused finalize left the session open")
        }

        let entries = [
            ImmichQueueEntry(stem: "A", kind: .jpg, archivePath: "A.jpg", captureMTime: 900),
            ImmichQueueEntry(stem: "B", kind: .raw, archivePath: "B.RAF", captureMTime: 901),
        ]
        try store.stageImmichRows(sessionID: "s", entries: entries)
        let staged = try store.immichQueue(sessionID: "s")
        checkEqual(staged.map(\.status), [.staged, .staged],
                   "a finalize stages its rows before it commits them")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(),
                   "staged rows are not queue state and are never counted")
        checkEqual(try store.nextDueImmichRow(), nil, "the uploader cannot pick a staged row")

        // A retried finalize stages the same keeper again: the row is replaced in
        // place, not duplicated, so the queue never holds two rows for one file.
        try store.stageImmichRows(sessionID: "s", entries: [
            ImmichQueueEntry(stem: "a", kind: .jpg, archivePath: "A.jpg", captureMTime: 950),
        ])
        let restaged = try store.immichQueue(sessionID: "s")
        checkEqual(restaged.count, 2, "re-staging a keeper adds no duplicate row")
        checkEqual(restaged.first?.id, staged.first?.id, "the row keeps its id")
        checkEqual(restaged.first?.captureMTime, 950, "and takes the newer staging")
        checkEqual(restaged.first?.stem, "A", "the stem is stored uppercased")

        let finalized = try store.finalize(sessionID: "s", now: 2_000)
        checkEqual(finalized.status, .finalized, "finalize moves to finalized")
        checkEqual(finalized.finalizedAt, 2_000, "finalize records finalized_at")
        checkEqual(finalized.rev, 3, "finalize bumps rev once")

        let queue = try store.immichQueue(sessionID: "s")
        checkEqual(queue.count, 2, "the committed queue holds both staged keepers")
        checkEqual(queue.first?.status, .pending, "committed rows are pending")
        checkEqual(queue.first?.id, staged.first?.id,
                   "the commit publishes the staged row itself, not a copy")
        // The row names the archive folder the uploader resolves its file
        // against — the session's folder, not its display date: a v2 upload
        // session's folder is named after its id.
        checkEqual(queue.first?.date, "2026-12-09_a",
                   "queue rows carry the session folder the archive lives in")
        checkEqual(queue.first?.attempts, 0, "queue rows start with zero attempts")
        checkEqual(queue.map(\.stem), ["A", "B"], "queue rows are listed in insert order")

        // A finalized session is gone for edits and uploads (410 territory).
        var finalizedEdit: LibraryStoreError?
        do {
            try store.applyChanges(sessionID: "s", changes: [
                SessionChange(stem: "A", field: .decision, value: .decision(.keep), at: 5),
            ])
        } catch let error as LibraryStoreError { finalizedEdit = error }
        checkEqual(finalizedEdit, .sessionFinalized("s"), "edits are refused once finalized")

        // finalizing twice, and finalizing a finalized session, are illegal.
        var twiceRejected = false
        do { _ = try store.beginFinalize(sessionID: "s") } catch LibraryStoreError.invalidTransition(
            id: "s", from: .finalized, to: .finalizing) { twiceRejected = true }
        check(twiceRejected, "finalizing a finalized session is refused")

        // A duplicate queue row would break the UNIQUE(session, stem, kind) rule,
        // so a repeated finalize must not silently duplicate it.
        checkEqual(try store.immichQueue(sessionID: "s").count, 2,
                   "queue rows were not duplicated")

        var unknownSession = false
        do { _ = try store.beginFinalize(sessionID: "missing") } catch
            LibraryStoreError.sessionNotFound("missing") { unknownSession = true }
        check(unknownSession, "transitions on an unknown session report sessionNotFound")
    }

    // MARK: a refused finalize returns the session to open

    do {
        let root = try tempStoreRoot("abandon")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "a", date: "2026-12-09", folderName: "2026-12-09_a")
        try store.upsertPhoto(PhotoRecord(sessionID: "a", stem: "A", jpgName: "A.jpg",
                                          jpgState: .complete))

        let claimed = try store.beginFinalize(sessionID: "a")
        checkEqual(claimed.status, .finalizing, "the finalize claims the session")
        let reopened = try store.abandonFinalize(sessionID: "a")
        checkEqual(reopened.status, .open, "a refused finalize returns the session to open")
        checkEqual(reopened.rev, claimed.rev + 1, "reopening bumps rev")

        // The session is writable again: nothing moved, so nothing is owed.
        let edited = try store.applyChanges(sessionID: "a", changes: [
            SessionChange(stem: "A", field: .decision, value: .decision(.keep), at: 10),
        ])
        checkEqual(edited.rev, reopened.rev + 1, "edits are accepted after a refused finalize")

        // Only a `finalizing` session can be abandoned, and a finalized one is
        // gone for good.
        var openRejected = false
        do { _ = try store.abandonFinalize(sessionID: "a") } catch LibraryStoreError.invalidTransition(
            id: "a", from: .open, to: .open) { openRejected = true }
        check(openRejected, "abandoning an open session is refused")

        checkEqual(try store.beginFinalize(sessionID: "a").status, .finalizing,
                   "a retried finalize is accepted after the refusal")
        // A retried finalize stages its rows again; abandoning it must retract
        // them, or the queue would hold work for a session that is open again.
        try store.stageImmichRows(sessionID: "a", entries: [
            ImmichQueueEntry(stem: "A", kind: .jpg, archivePath: "A.jpg", captureMTime: 10),
        ])
        checkEqual(try store.immichQueue(sessionID: "a").count, 1, "the retry staged its row")
        checkEqual(try store.abandonFinalize(sessionID: "a").status, .open,
                   "the retried finalize can be abandoned too")
        checkEqual(try store.immichQueue(sessionID: "a").count, 0,
                   "abandoning a finalize retracts the rows it staged")
        checkEqual(try store.beginFinalize(sessionID: "a").status, .finalizing,
                   "a third finalize is accepted")
        try store.finalize(sessionID: "a")
        var finalizedRejected = false
        do { _ = try store.abandonFinalize(sessionID: "a") } catch LibraryStoreError.invalidTransition(
            id: "a", from: .finalized, to: .open) { finalizedRejected = true }
        check(finalizedRejected, "a finalized session cannot be reopened")
    }

    // MARK: recovering blocks every write until the finalize resumes

    do {
        let root = try tempStoreRoot("recovering")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "r", date: "2026-12-09", folderName: "2026-12-09_r")
        try store.upsertPhoto(PhotoRecord(sessionID: "r", stem: "A", jpgName: "A.jpg",
                                          jpgState: .complete))

        // A crash journal found before finalizing starts: open → recovering.
        let recovering = try store.markRecovering(sessionID: "r")
        checkEqual(recovering.status, .recovering, "markRecovering moves to recovering")

        var guardError: LibraryStoreError?
        do { _ = try store.requireWritable(sessionID: "r") } catch let error as LibraryStoreError {
            guardError = error
        }
        checkEqual(guardError, .sessionNotWritable(id: "r", status: .recovering),
                   "the writability guard refuses a recovering session")

        var changeRefused: LibraryStoreError?
        do {
            try store.applyChanges(sessionID: "r", changes: [
                SessionChange(stem: "A", field: .tilt, value: .tilt(1.5), at: 10),
            ])
        } catch let error as LibraryStoreError { changeRefused = error }
        checkEqual(changeRefused, .sessionNotWritable(id: "r", status: .recovering),
                   "decisions cannot be written to a recovering session")

        var photoRefused = false
        do {
            try store.upsertPhoto(PhotoRecord(sessionID: "r", stem: "A", jpgState: .partial))
        } catch LibraryStoreError.sessionNotWritable(id: "r", status: .recovering) {
            photoRefused = true
        }
        check(photoRefused, "photo rows cannot be written to a recovering session")

        var deleteRefused = false
        do { try store.deletePhoto(sessionID: "r", stem: "A") } catch
            LibraryStoreError.sessionNotWritable(id: "r", status: .recovering) {
            deleteRefused = true
        }
        check(deleteRefused, "photo rows cannot be deleted from a recovering session")

        checkEqual(try store.photos(sessionID: "r").first?.jpgState, .complete,
                   "the refused photo write changed nothing")

        // markRecovering is idempotent (startup may see the journal twice).
        checkEqual(try store.markRecovering(sessionID: "r").rev, recovering.rev,
                   "marking an already recovering session does not bump rev")

        // Recovery finishes the finalize it interrupted.
        checkEqual(try store.resumeFinalize(sessionID: "r").status, .finalizing,
                   "resumeFinalize moves recovering → finalizing")
        try store.stageImmichRows(sessionID: "r", entries: [
            ImmichQueueEntry(stem: "A", kind: .jpg, archivePath: "A.jpg", captureMTime: 1),
        ])
        _ = try store.finalize(sessionID: "r")
        checkEqual(try store.session(id: "r")?.status, .finalized,
                   "the resumed finalize completes")
        checkEqual(try store.immichQueue(sessionID: "r").map(\.status), [.pending],
                   "and publishes its staged row")

        // A finished session cannot go back to recovering.
        var refused = false
        do { _ = try store.markRecovering(sessionID: "r") } catch
            LibraryStoreError.invalidTransition(id: "r", from: .finalized, to: .recovering) {
            refused = true
        }
        check(refused, "a finalized session cannot become recovering")
    }

    // MARK: a repaired session's re-finalize: rows, races, refusals

    do {
        let root = try tempStoreRoot("refinalize")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "q", date: "2026-12-09", folderName: "2026-12-09_q")
        _ = try store.beginFinalize(sessionID: "q")
        // Run 1 staged A (archived before the crash) and B.
        try store.stageImmichRows(sessionID: "q", entries: [
            ImmichQueueEntry(stem: "A", kind: .jpg, archivePath: "A.jpg", captureMTime: 1),
            ImmichQueueEntry(stem: "B", kind: .jpg, archivePath: "B.jpg", captureMTime: 1),
        ], plannedStems: ["A", "B"])
        _ = try store.markRecovering(sessionID: "q")
        checkEqual(try store.immichQueue(sessionID: "q").count, 2,
                   "marking recovering keeps the staged rows")

        // Only one request wins the resume.
        _ = try store.resumeFinalize(sessionID: "q")
        var secondRefused = false
        do { _ = try store.resumeFinalize(sessionID: "q") } catch
            LibraryStoreError.invalidTransition(id: "q", from: .finalizing, to: .finalizing) {
            secondRefused = true
        }
        check(secondRefused, "a second resume of a live finalize is refused")

        // Run 2 moves only B, now a reject: B's old row goes, A's stays.
        try store.stageImmichRows(sessionID: "q", entries: [], plannedStems: ["B"])
        checkEqual(try store.immichQueue(sessionID: "q").map(\.stem), ["A"],
                   "a re-decided reject loses its staged row; an archived keeper keeps it")
        _ = try store.finalize(sessionID: "q")
        checkEqual(try store.immichQueue(sessionID: "q").map(\.status), [.pending],
                   "only the still-valid row is published")
    }

    // MARK: recovering after finalizing started

    do {
        let root = try tempStoreRoot("recovering-finalizing")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "f", date: "2026-12-09", folderName: "2026-12-09_f")
        _ = try store.beginFinalize(sessionID: "f")
        checkEqual(try store.markRecovering(sessionID: "f").status, .recovering,
                   "a crash mid-finalize leaves the session recovering")
        checkEqual(try store.resumeFinalize(sessionID: "f").status, .finalizing,
                   "the interrupted finalize resumes")
        var resumeFromOpenRefused = false
        let other = try LibraryStore(root: root)
        defer { other.close() }
        try other.createSession(id: "g", date: "2026-12-09", folderName: "2026-12-09_g")
        do { _ = try other.resumeFinalize(sessionID: "g") } catch
            LibraryStoreError.invalidTransition(id: "g", from: .open, to: .finalizing) {
            resumeFromOpenRefused = true
        }
        check(resumeFromOpenRefused, "resumeFinalize only applies to a recovering session")
    }

    // MARK: photos bump rev only on a real change

    do {
        let root = try tempStoreRoot("photos")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "p", date: "2026-12-09", folderName: "2026-12-09_p")

        let photo = PhotoRecord(sessionID: "p", stem: "DSCF0001", jpgName: "DSCF0001.JPG",
                                jpgSize: 1_024, jpgSHA256: String(repeating: "a", count: 64),
                                jpgMTimeNS: 7, jpgState: .complete, jpgReceived: 1_024,
                                rawName: "DSCF0001.RAF", rawState: .partial, rawReceived: 42,
                                previewETag: "\"v1\"", exifJSON: #"{"iso":640}"#)
        let inserted = try store.upsertPhoto(photo)
        checkEqual(inserted.rev, 2, "a new photo bumps rev")
        checkEqual(try store.photos(sessionID: "p"), [photo], "photo round-trips every column")

        checkEqual(try store.upsertPhoto(photo).rev, 2, "an identical upsert does not bump rev")

        var changed = photo
        changed.jpgState = .missing
        changed.jpgName = nil
        checkEqual(try store.upsertPhoto(changed).rev, 3, "a changed photo bumps rev")
        check(try store.photos(sessionID: "p").first?.jpgName == nil,
              "clearing a column stores NULL")

        checkEqual(try store.deletePhoto(sessionID: "p", stem: "DSCF0001").rev, 4,
                   "deleting a photo bumps rev")
        checkEqual(try store.photos(sessionID: "p").count, 0, "the photo row is gone")
        checkEqual(try store.deletePhoto(sessionID: "p", stem: "DSCF0001").rev, 4,
                   "deleting a missing photo is a no-op")
    }

    // MARK: LWW merge

    do {
        let root = try tempStoreRoot("lww")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "l", date: "2026-12-09", folderName: "2026-12-09_l")

        // First write wins the field at rev 2.
        let first = try store.applyChanges(sessionID: "l", changes: [
            SessionChange(stem: "dscf0001", field: .decision, value: .decision(.reject), at: 100),
            SessionChange(stem: "dscf0001", field: .rotation, value: .rotation(1), at: 100),
            SessionChange(stem: "dscf0001", field: .crop,
                          value: .crop(CropRect(x: 0.1, y: 0.1, w: 0.5, h: 0.5)), at: 100),
            SessionChange(stem: "dscf0001", field: .tilt, value: .tilt(2.25), at: 100),
        ])
        checkEqual(first.rev, 2, "the batch bumps rev once")

        let stored = try store.decisions(sessionID: "l")
        checkEqual(stored.count, 1, "one decisions row for the stem")
        checkEqual(stored.first?.stem, "DSCF0001", "stems are uppercased")
        checkEqual(stored.first?.decision, .reject, "decision stored")
        checkEqual(stored.first?.rotation, 1, "rotation stored")
        checkClose(stored.first?.tilt ?? 0, 2.25, 1e-9, "tilt stored")
        checkEqual(stored.first?.crop, CropRect(x: 0.1, y: 0.1, w: 0.5, h: 0.5), "crop stored")
        checkEqual(stored.first?.decisionAt, 100, "the stamp is stored per field")

        // Older stamps never overwrite.
        let stale = try store.applyChanges(sessionID: "l", changes: [
            SessionChange(stem: "DSCF0001", field: .decision, value: .decision(.keep), at: 50),
            SessionChange(stem: "DSCF0001", field: .rotation, value: .rotation(3), at: 50),
            SessionChange(stem: "DSCF0001", field: .tilt, value: .tilt(-5), at: 50),
            SessionChange(stem: "DSCF0001", field: .crop, value: .crop(nil), at: 50),
        ])
        checkEqual(stale.rev, 2, "an all-losing batch does not bump rev")
        var unchanged = try store.decisions(sessionID: "l")[0]
        checkEqual(unchanged.decision, .reject, "stale decision ignored")
        checkEqual(unchanged.rotation, 1, "stale rotation ignored")
        checkClose(unchanged.tilt, 2.25, 1e-9, "stale tilt ignored")
        check(unchanged.crop != nil, "stale crop clear ignored")

        // A newer stamp per field wins independently.
        let newer = try store.applyChanges(sessionID: "l", changes: [
            SessionChange(stem: "DSCF0001", field: .decision, value: .decision(.keep), at: 200),
            SessionChange(stem: "DSCF0001", field: .crop, value: .crop(nil), at: 200),
        ])
        checkEqual(newer.rev, 3, "a winning batch bumps rev")
        unchanged = try store.decisions(sessionID: "l")[0]
        checkEqual(unchanged.decision, .keep, "newer decision applied")
        check(unchanged.crop == nil, "a newer nil crop clears the crop")
        checkEqual(unchanged.rotation, 1, "untouched fields keep their value")
        checkEqual(unchanged.rotationAt, 100, "untouched fields keep their stamp")

        // Equal stamps break deterministically, so the merge is order-free.
        let ties = try store.applyChanges(sessionID: "l", changes: [
            SessionChange(stem: "TIE", field: .decision, value: .decision(.undecided), at: 300),
        ])
        checkEqual(ties.rev, 4, "a tie-breaking write that wins bumps rev")
        _ = try store.applyChanges(sessionID: "l", changes: [
            SessionChange(stem: "TIE", field: .decision, value: .decision(.keep), at: 300),
        ])
        checkEqual(try store.decisions(sessionID: "l").first(where: { $0.stem == "TIE" })?.decision,
                   .keep, "an equal stamp with a larger value wins")

        checkEqual(try store.decisions(sessionID: "l").first(where: { $0.stem == "TIE" })?.decisionAt,
                   300, "the tie keeps the shared stamp")
    }

    // MARK: the merge is order-independent (two writers, opposite order)

    do {
        let rootA = try tempStoreRoot("order-a")
        let rootB = try tempStoreRoot("order-b")
        defer { try? FileManager.default.removeItem(at: rootA) }
        defer { try? FileManager.default.removeItem(at: rootB) }
        let storeA = try LibraryStore(root: rootA)
        let storeB = try LibraryStore(root: rootB)
        defer { storeA.close() }
        defer { storeB.close() }
        for store in [storeA, storeB] {
            try store.createSession(id: "o", date: "2026-12-09", folderName: "2026-12-09_o")
        }

        let batch = [
            SessionChange(stem: "S", field: .decision, value: .decision(.keep), at: 400),
            SessionChange(stem: "S", field: .decision, value: .decision(.reject), at: 400),
            SessionChange(stem: "S", field: .rotation, value: .rotation(2), at: 500),
            SessionChange(stem: "S", field: .rotation, value: .rotation(0), at: 500),
            SessionChange(stem: "S", field: .tilt, value: .tilt(1.5), at: 600),
            SessionChange(stem: "S", field: .crop, value: .crop(CropRect(x: 0, y: 0, w: 1, h: 1)),
                          at: 600),
            SessionChange(stem: "S", field: .crop, value: .crop(nil), at: 600),
        ]
        _ = try storeA.applyChanges(sessionID: "o", changes: batch)
        _ = try storeB.applyChanges(sessionID: "o", changes: batch.reversed())
        checkEqual(try storeA.decisions(sessionID: "o"), try storeB.decisions(sessionID: "o"),
                   "both arrival orders converge on the same state")
    }

    // MARK: future stamps are clamped, invalid values refused

    do {
        let root = try tempStoreRoot("clamp")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "c", date: "2026-12-09", folderName: "2026-12-09_c")

        let now: Int64 = 1_000_000
        _ = try store.applyChanges(sessionID: "c", changes: [
            SessionChange(stem: "A", field: .decision, value: .decision(.keep),
                          at: now + 3_600_000),
        ], now: now)
        checkEqual(try store.decisions(sessionID: "c").first?.decisionAt, now + 60_000,
                   "a future stamp is clamped to now + 60 s")

        func rejects(_ change: SessionChange) -> Bool {
            do {
                try store.applyChanges(sessionID: "c", changes: [change])
                return false
            } catch LibraryStoreError.invalidValue {
                return true
            } catch {
                return false
            }
        }
        check(rejects(SessionChange(stem: "A", field: .rotation, value: .rotation(4), at: 1)), "rotation outside 0..3 is refused")
        check(rejects(SessionChange(stem: "A", field: .rotation, value: .rotation(-1), at: 1)), "negative rotation is refused")
        check(rejects(SessionChange(stem: "A", field: .tilt, value: .tilt(46), at: 1)), "tilt outside -45..45 is refused")
        check(rejects(SessionChange(stem: "A", field: .crop,
                                   value: .crop(CropRect(x: 0.8, y: 0, w: 0.5, h: 1)), at: 1)),
              "a crop that leaves the frame is refused")
        check(rejects(SessionChange(stem: "A", field: .tilt, value: .decision(.keep), at: 1)),
              "a value that disagrees with its field is refused")
        checkEqual(try store.decisions(sessionID: "c").count, 1,
                   "the refused batches wrote nothing")
    }

    // MARK: detail()

    do {
        let root = try tempStoreRoot("detail")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }
        try store.createSession(id: "d", date: "2026-12-09", folderName: "2026-12-09_d")
        try store.upsertPhoto(PhotoRecord(sessionID: "d", stem: "B", jpgName: "B.jpg"))
        try store.upsertPhoto(PhotoRecord(sessionID: "d", stem: "A", rawName: "A.RAF"))
        _ = try store.applyChanges(sessionID: "d", changes: [
            SessionChange(stem: "B", field: .decision, value: .decision(.keep), at: 1),
        ])

        let detail = try store.detail(sessionID: "d")
        checkEqual(detail?.session.id, "d", "detail carries the session")
        checkEqual(detail?.photos.map(\.stem), ["A", "B"], "detail lists photos by stem")
        checkEqual(detail?.decisions.map(\.stem), ["B"], "detail lists decisions by stem")
        checkEqual(detail?.session.rev, 4, "detail reports the current rev")
        checkEqual(try store.detail(sessionID: "missing"), nil, "detail of nothing is nil")
    }

    // MARK: two connections in WAL writing concurrently

    do {
        let root = try tempStoreRoot("wal")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try LibraryStore(root: root)
        try setup.createSession(id: "w", date: "2026-12-09", folderName: "2026-12-09_w")
        setup.close()

        // Two stores = two connections over the same file.
        let first = ThreadedStore(try LibraryStore(root: root))
        let second = ThreadedStore(try LibraryStore(root: root))
        defer { first.store.close() }
        defer { second.store.close() }

        let rounds = 25
        let holding = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let errors = LockedBox<[String]>([])

        Thread.detachNewThread {
            for round in 0..<rounds {
                do {
                    try first.store.upsertPhoto(
                        PhotoRecord(sessionID: "w", stem: "A\(round)", jpgName: "A\(round).jpg",
                                    jpgState: .complete))
                    if round == 0 { holding.signal() }
                } catch {
                    errors.update { $0.append("first: \(error)") }
                }
            }
            finished.signal()
        }
        checkEqual(holding.wait(timeout: .now() + 10), .success,
                   "the threaded writer started")

        // The main thread's store writes while the other thread keeps writing;
        // WAL + busy_timeout are what let both land.
        for round in 0..<rounds {
            do {
                try second.store.applyChanges(sessionID: "w", changes: [
                    SessionChange(stem: "B\(round)", field: .decision,
                                  value: .decision(.keep), at: Int64(round + 1)),
                ])
            } catch {
                errors.update { $0.append("second: \(error)") }
            }
        }
        finished.wait()
        let failures = errors.snapshot()
        check(failures.isEmpty, "both connections wrote without busy errors: \(failures)")

        checkEqual(try second.store.photos(sessionID: "w").count, rounds,
                   "every photo row from the other connection landed")
        checkEqual(try second.store.decisions(sessionID: "w").count, rounds,
                   "every decision row from this connection landed")
        // rev starts at 1, plus rounds photo inserts and rounds decision batches.
        checkEqual(try second.store.session(id: "w")?.rev, Int64(1 + 2 * rounds),
                   "rev counted every write from both connections")
    }

    // MARK: guards on a store whose database is already gone/closed

    do {
        let root = try tempStoreRoot("closed")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        store.close()
        var closedError: SQLiteError?
        do { _ = try store.sessions() } catch let error as SQLiteError { closedError = error }
        // SQLITE_MISUSE is 21.
        checkEqual(closedError?.code, 21, "using a closed store reports SQLITE_MISUSE")
    }

    // A database from a newer build is refused instead of being migrated down.
    do {
        let root = try tempStoreRoot("future-schema")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = LibraryStore.databasePath(root: root).path
        try FileManager.default.createDirectory(
            at: LibraryStore.databasePath(root: root).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        do {
            let db = try SQLiteDatabase(path: path)
            try db.configure()
            try db.setUserVersion(LibraryStore.schemaVersion + 1)
        }
        var tooNew = false
        do {
            _ = try LibraryStore(root: root)
        } catch LibraryStoreError.schemaTooNew(let found, let supported) {
            tooNew = found == LibraryStore.schemaVersion + 1
                && supported == LibraryStore.schemaVersion
        }
        check(tooNew, "a database from a newer schema is refused")
    }

    // A symlinked `.photocull` or `state.db` is refused: the mode gate judges
    // the root, so the store must not follow a link planted beneath it.
    do {
        let fm = FileManager.default
        let outside = try tempStoreRoot("symlink-target")
        defer { try? fm.removeItem(at: outside) }
        let linkedDir = try tempStoreRoot("symlinked-state-dir")
        defer { try? fm.removeItem(at: linkedDir) }
        try fm.createSymbolicLink(at: linkedDir.appendingPathComponent(".photocull"),
                                  withDestinationURL: outside)
        check((try? LibraryStore(root: linkedDir)) == nil, "a symlinked .photocull is refused")
        check(!fm.fileExists(atPath: outside.appendingPathComponent("state.db").path),
              "nothing was created through the .photocull symlink")

        let linkedDB = try tempStoreRoot("symlinked-state-db")
        defer { try? fm.removeItem(at: linkedDB) }
        try fm.createDirectory(at: linkedDB.appendingPathComponent(".photocull"),
                               withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: LibraryStore.databasePath(root: linkedDB),
                                  withDestinationURL: outside.appendingPathComponent("live.db"))
        check((try? LibraryStore(root: linkedDB)) == nil, "a symlinked state.db is refused")
        check(!fm.fileExists(atPath: outside.appendingPathComponent("live.db").path),
              "nothing was created through the state.db symlink")
    }
}
