import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore

// FinalizeQueue.swift — the Immich queue rows of one finalize, staged while the
// session lock is held and committed by the transaction that ends the session
// (docs/ARCHITECTURE.md §2.4 step 4, §5).
//
// Finalize moves files; this file describes exactly the keepers it is about to
// move, from exactly the state it moves them on:
//
//   * `stage` runs from Finalize's `beforeMoves` hook — under the session-folder
//     lock, after every refusal check and before the first byte moves. Its input
//     is the sidecar Finalize acts on and the JPG/RAW pairs it is about to move,
//     so the rows are the files of this run, not a decision the store or a folder
//     on disk might disagree with. Capture time is an `lstat` of each source at
//     that instant; a source that cannot be read throws, which refuses the
//     finalize with nothing moved instead of queueing a guessed time.
//   * `commit` runs from Finalize's `allMoved` hook, in one store transaction
//     with the session's `finalizing` → `finalized`: the rows staged above
//     become `pending`, i.e. visible work for the uploader. Nothing is inserted
//     from the archive, so nothing has to be re-derived if the commit is lost.
//
// Which keeper gets which rows:
//
//   * a keeper **with a RAW** is archived as its rendered edit already
//     (docs/CORE-SPEC.md §7), so its JPG and its RAW are plain rows — the
//     uploader sends both as they are.
//   * a **JPG-only** edited keeper keeps the uncropped original in the archive
//     and carries the edit on its row (`edit_json`): the uploader renders it on
//     demand with `image-core` (§5) under the archived JPG's own name, so Immich
//     receives one JPG per photo.
//   * a `reject` goes to the trash and gets no row; a stem whose JPG is gone (a
//     RAW-only keeper) is archived as its RAW, so that is its row.
//   * an undecided photo the Mac archives as keep is queued like a keeper:
//     the rows follow the archive plan, not the server's all-decided policy.
//
// Ordered the way §9 promises: by stem, a photo's JPG before its RAW, then by
// name. The queue carries no order of its own, so insert order is it.

enum FinalizeQueue {
    /// Stages this finalize's keeper rows as `staged`, replacing whatever an
    /// earlier run of the same session staged for the same files (§2.4 step 4).
    /// Runs from Finalize's `beforeMoves` hook - under the session lock, after
    /// every refusal check and before any move - so it is also the point where
    /// an unreadable source refuses the finalize.
    ///
    /// The archived name of each row comes from `preparation.plannedArchiveNames`,
    /// the names this run planned: a colliding name is suffixed, and a row named
    /// after the inbox file would point at a file the archive does not hold.
    static func stage(store: LibraryStore, sessionID: String,
                      preparation: FinalizePreparation) throws {
        try store.stageImmichRows(
            sessionID: sessionID,
            entries: try entries(session: preparation.session,
                                 pairs: preparation.jpgPairs,
                                 orphanRAWs: preparation.orphanRAWs,
                                 archiveNames: preparation.plannedArchiveNames),
            plannedStems: Set(preparation.stems))
    }

    /// The transaction that ends the session: `finalizing` → `finalized`,
    /// `finalized_at`, and this session's staged rows become `pending`.
    static func commit(store: LibraryStore, sessionID: String) throws -> SessionRecord {
        try store.finalize(sessionID: sessionID)
    }

    /// The rows of the keepers this finalize is about to move, one per archived
    /// file, each one as the file it will be.
    ///
    /// What is queued is what Finalize planned into `archive/<date>/`
    /// (`archiveNames`), not a decision re-read here: the Mac archives an
    /// undecided photo as a keeper, so it must reach Immich like one. A source
    /// with no planned archive name is trashed and gets no row. A `reject` is
    /// never queued even where a host archives it (the Mac keeps a rejected
    /// orphan RAW in the archive): the owner said it is not a keeper.
    static func entries(session: Session,
                        pairs: [(stem: String, jpg: URL, raw: URL?)],
                        orphanRAWs: [(stem: String, raw: URL)],
                        archiveNames: [String: String]) throws -> [ImmichQueueEntry] {
        func archived(_ source: URL) -> String? {
            archiveNames[source.lastPathComponent]
        }
        var entries: [ImmichQueueEntry] = []
        for pair in pairs where session.get(pair.stem) != .reject {
            guard let jpgName = archived(pair.jpg) else { continue }
            entries.append(ImmichQueueEntry(
                stem: pair.stem, kind: .jpg, archivePath: jpgName,
                captureMTime: try captureMTime(pair.jpg),
                // A RAW-bearing keeper is archived as its edit already, so only
                // a JPG-only keeper carries one.
                editJSON: pair.raw == nil ? edit(in: session, stem: pair.stem)?.json : nil))
            if let raw = pair.raw, let rawName = archived(raw) {
                entries.append(ImmichQueueEntry(
                    stem: pair.stem, kind: .raw, archivePath: rawName,
                    captureMTime: try captureMTime(raw)))
            }
        }
        // A stem whose JPG is gone is archived as its RAW alone; it is a keeper
        // file like any other.
        for orphan in orphanRAWs where session.get(orphan.stem) != .reject {
            guard let rawName = archived(orphan.raw) else { continue }
            entries.append(ImmichQueueEntry(
                stem: orphan.stem, kind: .raw, archivePath: rawName,
                captureMTime: try captureMTime(orphan.raw)))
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

    /// Nothing derived survives a finalized date (§2.4): its preview cache
    /// (`.photocull/previews/`) and this session's upload staging
    /// (`.photocull/staging/`) are disposable. The archive is the keepers' only
    /// copy and is never touched. Best effort: a leftover is inert, and a host
    /// never fails a finalize that already moved the photos for it.
    static func dropDerivedData(cfg: PCConfig, date: String,
                                store: LibraryStore, sessionID: String) {
        try? PreviewStore.remove(cfg: cfg, date: date)
        LibraryUploads.removeStaging(sessionID: sessionID, in: store)
    }

    // MARK: - Helpers

    /// The source file's mtime in Unix ms, read under the session lock right
    /// before it moves (Finalize keeps it on the archived file, so the row's
    /// `capture_mtime` is Immich's `fileCreatedAt` either way). A source that
    /// cannot be read throws: the finalize is refused before it moves anything,
    /// rather than queueing a time nobody measured.
    private static func captureMTime(_ url: URL) throws -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey:
                                        "cannot read the capture time of \(url.lastPathComponent): "
                                        + String(cString: strerror(code))])
        }
        #if canImport(Darwin)
        let seconds = Int64(st.st_mtimespec.tv_sec), nanos = Int64(st.st_mtimespec.tv_nsec)
        #else
        let seconds = Int64(st.st_mtim.tv_sec), nanos = Int64(st.st_mtim.tv_nsec)
        #endif
        return max(0, seconds) * 1000 + nanos / 1_000_000
    }

    /// The edit a JPG-only keeper carries, normalised the way Finalize and the
    /// Mac normalise it (tilt clamped to ±45 and cleared below 0.05°, quarter
    /// turns wrapped to 0..3). Nil when the render would be the archived bytes
    /// themselves, so an unedited keeper is uploaded as it is.
    private static func edit(in session: Session, stem: String) -> ImmichEdit? {
        let rawTilt = session.tilt(for: stem)
        let clamped = rawTilt.isFinite ? min(max(rawTilt, -45), 45) : 0
        let edit = ImmichEdit(crop: session.crop(for: stem),
                              tilt: abs(clamped) < 0.05 ? 0 : clamped,
                              quarterTurns: ((session.quarterTurns(for: stem) % 4) + 4) % 4)
        return edit.isIdentity ? nil : edit
    }
}
