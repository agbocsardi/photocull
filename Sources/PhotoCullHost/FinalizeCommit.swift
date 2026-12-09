import Foundation
import PhotoCullCore

// FinalizeCommit.swift — the commit half of a finalize, derived from durable
// state (docs/ARCHITECTURE.md §2.4 steps 4–5, §5).
//
// Finalize moves files; recording that the session is `finalized`, together
// with the `immich_queue` rows of its keepers, is this one transaction. The
// rows are a pure function of what outlives the moves — the store's `photos`
// and `decisions` rows for the session (which the moves never delete) and the
// session's own `archive/<folder>/` — never of a list Finalize held in memory:
//
//   * the normal commit and the completion of an interrupted one build the same
//     rows from the same state, so a host whose commit failed (or whose process
//     died before it) can still finish, instead of leaving a session that owes
//     a queue nobody can rebuild;
//   * a keeper's capture time is the store's recorded `jpg_mtime_ns` /
//     `raw_mtime_ns`. Finalize keeps the source's mtime on every archived file —
//     a rename (`Finalize.archiveClaimed`/`claim`), a cross-volume copy
//     (`Finalize.copyClaimed` → `setModificationTime` with the source's
//     `FinalizeIdentity`) and a promoted edit render
//     (`Finalize.promoteEditedJPEG` → `setModificationTime(modificationTime:)`)
//     all preserve it — so the archive's mtime is the store's, without reading
//     the archive at all. A transient read failure can therefore never drop a
//     keeper from the queue; a file that is missing by the time the uploader
//     reads it becomes a `failed` row the owner can retry, which is visible,
//     while a missing row would be invisible.
//
// Only keepers get rows: a `reject` went to the trash, and a photo the store has
// no decision for is undecided (a finalize refuses those before it moves
// anything, so it cannot reach the commit).

enum FinalizeCommit {
    /// True when a session's files all moved and only the commit is missing: its
    /// inbox folder is gone (Finalize removed it after the last move) while its
    /// `archive/<folder>/` day folder exists. A finalize that stopped earlier
    /// left its recovery record or claims folder in a session folder that is
    /// still there, which is the `recovering` case, not this one.
    static func everyFileMoved(cfg: PCConfig, folderName: String) -> Bool {
        let inbox = InboxReconcile.inboxFolder(
            inbox: URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.inbox)),
            folderName: folderName)
        guard !isDirectory(inbox) else { return false }
        return isDirectory(dayFolder(cfg: cfg, folderName: folderName))
    }

    /// Records a finalize whose files have all moved: `finalizing` (or a
    /// `recovering` session a crash left behind) → `finalized`, inserting the
    /// session's keeper rows in the same transaction (§2.4 step 4).
    static func commit(store: LibraryStore, sessionID: String,
                       immichConfigured: Bool) throws -> SessionRecord {
        let entries = immichConfigured
            ? try keeperEntries(store: store, sessionID: sessionID)
            : []
        return try commit(store: store, sessionID: sessionID, entries: entries)
    }

    /// The same commit with the rows already built — what the finalize route
    /// makes, so the rows it enqueues are the ones its own run produced.
    static func commit(store: LibraryStore, sessionID: String,
                       entries: [ImmichQueueEntry]) throws -> SessionRecord {
        // The status is read here, not carried in: a `recovering` session has to
        // be resumed before it can be finalized, and both the route and the
        // startup settlement arrive with whatever status they found.
        if try store.session(id: sessionID)?.status == .recovering {
            try store.resumeFinalize(sessionID: sessionID)
        }
        return try store.finalize(sessionID: sessionID, immich: entries)
    }

    /// The `immich_queue` rows of a finalized session: one per archived keeper
    /// file, each one as the file it really is.
    ///
    /// - A keeper **with a RAW** is archived as its rendered edit already
    ///   (docs/CORE-SPEC.md §7), so its JPG and its RAW are plain rows — the
    ///   uploader sends both as they are.
    /// - A **JPG-only** edited keeper keeps the uncropped original in the
    ///   archive and carries the edit on its row (`edit_json`): the uploader
    ///   renders it on demand with `image-core` (§5) under the archived JPG's own
    ///   name, so Immich receives one JPG per photo.
    ///
    /// Ordered the way §9 promises: by stem, a photo's JPG before its RAW, then
    /// by name. The queue carries no order of its own, so insert order is it.
    static func keeperEntries(store: LibraryStore, sessionID: String) throws -> [ImmichQueueEntry] {
        var decisions: [String: DecisionRecord] = [:]
        for row in try store.decisions(sessionID: sessionID) { decisions[row.stem] = row }
        var entries: [ImmichQueueEntry] = []
        for photo in try store.photos(sessionID: sessionID) {
            let decision = decisions[photo.stem]
            guard decision?.decision == .keep else { continue }
            // The name and time are both the store's: Finalize archived this
            // file, so nothing is stat'ed here and no keeper can be lost to a
            // read that happens to fail.
            let jpg = photo.jpgState == .complete ? photo.jpgName : nil
            let raw = photo.rawState == .complete ? photo.rawName : nil
            if let jpg {
                entries.append(ImmichQueueEntry(
                    stem: photo.stem, kind: .jpg, archivePath: jpg,
                    captureMTime: milliseconds(photo.jpgMTimeNS),
                    // A RAW-bearing keeper is archived as its edit already.
                    editJSON: raw == nil ? edit(decision)?.json : nil))
            }
            if let raw {
                entries.append(ImmichQueueEntry(
                    stem: photo.stem, kind: .raw, archivePath: raw,
                    captureMTime: milliseconds(photo.rawMTimeNS)))
            }
        }
        entries.sort { left, right in
            if left.stem != right.stem {
                return left.stem.utf8.lexicographicallyPrecedes(right.stem.utf8)
            }
            if left.kind != right.kind { return left.kind == .jpg }
            return left.archivePath.utf8.lexicographicallyPrecedes(right.archivePath.utf8)
        }
        return entries
    }

    /// Nothing derived survives a finalized date: this date's upload staging
    /// (§7: manifest, partials, receipts) and its preview cache are disposable.
    /// The archive is the keepers' only copy and is never touched. Best effort:
    /// a leftover folder is inert, and a host never fails a finalize that
    /// already moved the photos for it.
    static func dropDerivedData(cfg: PCConfig, date: String) {
        try? SyncStore.removeIncoming(cfg: cfg, date: date)
        try? PreviewStore.remove(cfg: cfg, date: date)
    }

    // MARK: - Helpers

    /// `archive/<folder>/`.
    private static func dayFolder(cfg: PCConfig, folderName: String) -> URL {
        URL(fileURLWithPath: PCConfig.expandHome(cfg.paths.archive))
            .appendingPathComponent(folderName, isDirectory: true)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// The source's mtime, which Finalize kept on the archived file, in the Unix
    /// ms a queue row carries. A slot the store has no mtime for yet is 0: the
    /// keeper is still worth queueing, and Immich sorts by its own dates too.
    private static func milliseconds(_ nanoseconds: Int64?) -> Int64 {
        max(0, nanoseconds ?? 0) / 1_000_000
    }

    /// The edit a JPG-only keeper carries, normalised the way Finalize and the
    /// Mac normalise it (tilt clamped to ±45 and cleared below 0.05°, quarter
    /// turns wrapped to 0..3). Nil when the render would be the archived bytes
    /// themselves, so an unedited keeper is uploaded as it is.
    private static func edit(_ row: DecisionRecord?) -> ImmichEdit? {
        guard let row else { return nil }
        let clamped = row.tilt.isFinite ? min(max(row.tilt, -45), 45) : 0
        let edit = ImmichEdit(crop: row.crop, tilt: abs(clamped) < 0.05 ? 0 : clamped,
                              quarterTurns: ((row.rotation % 4) + 4) % 4)
        return edit.isIdentity ? nil : edit
    }
}
