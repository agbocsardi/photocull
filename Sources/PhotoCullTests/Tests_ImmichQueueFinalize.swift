import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// Covers Finalize's side of the unified Immich hand-off (docs/ARCHITECTURE.md
// §2.4 step 4, §5): the keeper rows are written to `immich_queue` by the same
// transaction that marks the session `finalized`, they name exactly the files
// Finalize archived, and each row says how the uploader must send it.
//
// The rules under test are the ones the retired file hand-off (`.photocull-immich`
// date records) applied, so switching hosts cannot duplicate an upload:
//   * a keeper with a RAW is archived as its `image-core` edit already, so it
//     gets a plain JPG row (no `edit_json`) plus its RAW row;
//   * a JPG-only edited keeper keeps the uncropped original in the archive and
//     gets `edit_json`, which `ImmichUploader` renders on demand;
//   * `capture_mtime` is the store's `jpg_mtime_ns`/`raw_mtime_ns` for the stem —
//     the source's own time, which Finalize keeps on the archived file, promoted
//     edit render included — the value the file hand-off read as Immich's
//     `fileCreatedAt`;
//   * a reject is trashed, never queued, and a host with no Immich target queues
//     nothing at all;
//   * the rows are a pure function of durable state (the store's `photos` /
//     `decisions` rows and the session's `archive/<folder>/`), so a finalize
//     whose commit never ran is completed later with the same rows, and an
//     archived file that cannot be read at enqueue time is still queued.
//
// Every root is a throwaway directory under the harness temp root, and nothing
// here talks to an Immich server.

/// One async test block on its own thread, like the other host suites.
private func asyncBlock(_ label: String, _ body: @escaping @Sendable () async throws -> Void) {
    let outcome = LockedBox<Result<Void, any Error>?>(nil)
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let result: Result<Void, any Error>
        do {
            try await body()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        outcome.update { $0 = result }
        done.signal()
    }
    done.wait()
    if case let .failure(error)? = outcome.snapshot() {
        check(false, "\(label) threw: \(error)")
    }
}

/// The modification time every test file carries, so a queue row's capture time
/// is an exact, known value.
private let captureDate = Date(timeIntervalSince1970: 1_700_000_000)
private let captureMilliseconds: Int64 = 1_700_000_000_000

private func tempLibrary(_ tag: String) throws -> (root: URL, cfg: PCConfig) {
    let root = try makeTempDir("immich-finalize-\(tag)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("inbox"),
                                            withIntermediateDirectories: true)
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

private func inboxFile(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func archivedFile(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("archive").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func trashedFile(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("trash").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

/// Writes a file with the fixed capture time every expectation below uses.
private func write(_ url: URL, _ data: Data) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try data.write(to: url)
    try FileManager.default.setAttributes([.modificationDate: captureDate],
                                          ofItemAtPath: url.path)
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// The session's queue rows, in the order Finalize inserted them.
private func queueRows(_ root: URL, _ id: String) throws -> [ImmichQueueRecord] {
    let store = try LibraryStore(root: root)
    defer { store.close() }
    return try store.immichQueue(sessionID: id)
}

private func storeStatus(_ root: URL, _ id: String) throws -> LibrarySessionStatus? {
    let store = try LibraryStore(root: root)
    defer { store.close() }
    return try store.session(id: id)?.status
}

/// Opens the one inbox folder as the API does (import + reconcile) and applies
/// `changes`, returning the session id.
private func openSession(_ cfg: PCConfig,
                         _ changes: [PhotoCullServer.SessionChange]) async throws -> String {
    let backend = LibraryCullBackend(cfg: cfg, hostName: "immich-finalize-test")
    let sessions = try await backend.listSessions()
    guard let id = sessions.first?.id else { throw CullBackendError.notFound("no session") }
    if !changes.isEmpty { _ = try await backend.applyChanges(id: id, changes: changes) }
    return id
}

private func change(_ stem: String,
                     _ value: PhotoCullServer.SessionChange.Value) -> PhotoCullServer.SessionChange {
    PhotoCullServer.SessionChange(stem: stem, value: value, at: LibraryStore.nowMilliseconds())
}

/// A commit that is refused after every file moved (`CoreFinalizer.beforeCommit`).
private struct RefusedCommit: Error {}

/// Leaves the state a process death or a refused transaction leaves behind: the
/// files are all archived, the session is still `recovering`, and no queue row
/// exists. Returns the session id.
private func finalizeWithRefusedCommit(_ root: URL, _ cfg: PCConfig, _ folder: String,
                                       _ name: String) async throws -> String {
    try write(inboxFile(root, folder, name), baselineJPEG)
    try write(inboxFile(root, folder, (name as NSString).deletingPathExtension + ".RAF"),
              Data(repeating: 0x52, count: 128))
    let stem = (name as NSString).deletingPathExtension
    let id = try await openSession(cfg, [change(stem, .decision(.keep))])
    let refused = CoreFinalizer(cfg: cfg, immichConfigured: true,
                                beforeCommit: { throw RefusedCommit() })
    do {
        _ = try await refused.finalize(sessionID: id)
        check(false, "the refused commit fails the finalize")
    } catch let error as CullBackendError {
        if case .failure = error { check(true, "the refused commit is a 500") }
        else { check(false, "the refused commit is a 500 (got \(error))") }
    }
    checkEqual(try storeStatus(root, id), .recovering,
               "the refused commit holds the session recovering")
    check(!exists(inboxFile(root, folder, name)), "every file had moved before it failed")
    checkEqual(try queueRows(root, id).count, 0, "and the refused commit wrote no row")
    return id
}

func suiteFinalizeImmichQueue() throws {
    // MARK: - a keeper with a RAW: a plain JPG row and a plain RAW row

    asyncBlock("raw-backed keeper") {
        let (root, cfg) = try tempLibrary("raw-backed")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-01-02"
        try write(inboxFile(root, folder, "DSCF0001.JPG"), baselineJPEG)
        try write(inboxFile(root, folder, "DSCF0001.RAF"), Data(repeating: 0x52, count: 128))
        let id = try await openSession(cfg, [change("DSCF0001", .decision(.keep))])

        let summary = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
        checkEqual(summary.status, "finalized", "the session is finalized")
        checkEqual(try storeStatus(root, id), .finalized, "the store agrees it is finalized")

        let rows = try queueRows(root, id)
        checkEqual(rows.count, 2, "one queue row per archived keeper file")
        checkEqual(rows.map(\.kind), [.jpg, .raw], "the JPG precedes its RAW, as §5 uploads it")
        checkEqual(rows.map(\.stem), ["DSCF0001", "DSCF0001"], "both rows name the uppercased stem")
        checkEqual(rows.map(\.archivePath), ["DSCF0001.JPG", "DSCF0001.RAF"],
                   "each row names the file Finalize archived")
        checkEqual(rows.map(\.date), [folder, folder], "rows are keyed on the archive day")
        checkEqual(rows.map(\.status), [.pending, .pending], "fresh rows are pending")
        checkEqual(rows.map(\.attempts), [0, 0], "a fresh row has no failed attempt")
        check(rows.allSatisfy { $0.editJSON == nil }, "a RAW-backed keeper needs no render")
        check(rows.allSatisfy { $0.captureMTime == captureMilliseconds },
              "capture time is the archived file's mtime, as the legacy hand-off read it")
        check(exists(archivedFile(root, folder, "DSCF0001.JPG")), "the keeper's JPG is archived")
        check(exists(archivedFile(root, folder, "DSCF0001.RAF")), "the keeper's RAW is archived")
        checkEqual(rows.map(\.sessionID), [id, id], "both rows belong to the session")
    }

    // MARK: - a JPG-only edited keeper carries the edit, not a rendering of it

    asyncBlock("jpg-only edit") {
        let (root, cfg) = try tempLibrary("jpg-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-02-03"
        try write(inboxFile(root, folder, "DSCF0002.JPG"), baselineJPEG)
        let id = try await openSession(cfg, [
            change("DSCF0002", .decision(.keep)),
            change("DSCF0002", .crop(PhotoCullServer.CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.4))),
            change("DSCF0002", .tilt(3.25)),
            change("DSCF0002", .rotation(1)),
        ])

        _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)

        let rows = try queueRows(root, id)
        checkEqual(rows.count, 1, "a JPG-only keeper queues one file")
        checkEqual(rows.first?.kind, .jpg, "it is the JPG slot")
        checkEqual(rows.first?.archivePath, "DSCF0002.JPG", "the archived original is named")
        checkEqual(rows.first?.editJSON != nil, true, "the row carries the edit for the uploader")
        // The archive keeps the uncropped original: `ImmichUploader` renders the
        // edit on demand, so no second edited file exists on the host.
        let archived = try Data(contentsOf: archivedFile(root, folder, "DSCF0002.JPG"))
        checkEqual(archived, baselineJPEG, "the archived JPG is the original, unedited bytes")

        let edit = ImmichEdit.decode(rows.first?.editJSON)
        checkEqual(edit?.quarterTurns, 1, "the queue carries the quarter turn")
        checkClose(edit?.tilt ?? 0, 3.25, 0.0001, "the queue carries the tilt")
        checkClose(edit?.crop?.x ?? -1, 0.1, 0.0001, "the queue carries the crop origin")
        checkClose(edit?.crop?.w ?? -1, 0.5, 0.0001, "the queue carries the crop width")
        checkEqual(edit?.isIdentity, false, "the stored edit is a real edit")
    }

    // MARK: - a RAW-backed edited keeper is archived as its render, so no edit_json

    asyncBlock("raw-backed edit") {
        let (root, cfg) = try tempLibrary("raw-backed-edit")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-03-04"
        try write(inboxFile(root, folder, "DSCF0003.JPG"), baselineJPEG)
        try write(inboxFile(root, folder, "DSCF0003.RAF"), Data(repeating: 0x52, count: 128))
        let id = try await openSession(cfg, [
            change("DSCF0003", .decision(.keep)),
            change("DSCF0003", .crop(PhotoCullServer.CropRect(x: 0.2, y: 0.2, w: 0.5, h: 0.5))),
        ])

        _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)

        let rows = try queueRows(root, id)
        checkEqual(rows.count, 2, "the photo still queues its JPG and its RAW")
        let jpgRow = rows.first { $0.kind == .jpg }
        checkEqual(jpgRow?.archivePath, "DSCF0003.JPG", "the JPG slot keeps the archived name")
        checkEqual(jpgRow?.editJSON, nil,
                   "the archived JPG is already the edit, so the uploader must not render it again")
        let archived = try Data(contentsOf: archivedFile(root, folder, "DSCF0003.JPG"))
        check(archived != baselineJPEG, "Finalize replaced the archived JPG with the rendered edit")
        checkEqual(jpgRow?.captureMTime, captureMilliseconds,
                   "the render keeps the source's capture time")
        checkEqual(rows.first { $0.kind == .raw }?.archivePath, "DSCF0003.RAF",
                   "the RAW is uploaded as it is")
    }

    // MARK: - a reject is never queued

    asyncBlock("reject") {
        let (root, cfg) = try tempLibrary("reject")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-04-05"
        try write(inboxFile(root, folder, "DSCF0004.JPG"), baselineJPEG)
        let id = try await openSession(cfg, [change("DSCF0004", .decision(.reject))])

        _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)

        checkEqual(try queueRows(root, id).count, 0, "a reject is trashed, so nothing is queued")
        check(exists(trashedFile(root, folder, "DSCF0004.JPG")), "the reject reached the trash")
        check(!exists(archivedFile(root, folder, "DSCF0004.JPG")), "nothing of it is archived")
    }

    // MARK: - no Immich target: no rows

    asyncBlock("no immich") {
        let (root, cfg) = try tempLibrary("no-immich")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-05-06"
        try write(inboxFile(root, folder, "DSCF0005.JPG"), baselineJPEG)
        try write(inboxFile(root, folder, "DSCF0005.RAF"), Data(repeating: 0x52, count: 128))
        let id = try await openSession(cfg, [change("DSCF0005", .decision(.keep))])

        _ = try await CoreFinalizer(cfg: cfg, immichConfigured: false).finalize(sessionID: id)

        checkEqual(try storeStatus(root, id), .finalized, "the session still finalizes")
        check(exists(archivedFile(root, folder, "DSCF0005.JPG")), "its keeper is still archived")
        checkEqual(try queueRows(root, id).count, 0,
                   "a host with no Immich target queues nothing at all")
    }

    // MARK: - a v2 upload session is queued on the folder it archived into

    asyncBlock("v2 session folder") {
        let (root, cfg) = try tempLibrary("v2-session")
        defer { try? FileManager.default.removeItem(at: root) }
        // A v2 upload session is named after the client's id, and its `date` is
        // display-only (docs/ARCHITECTURE.md §3.2), so Finalize archives into
        // `archive/<id>/`. The queue rows must name that folder, or the uploader
        // would look for the file on a day it was never archived under.
        let id = "shoot-9"
        let displayDate = "2026-08-09"
        try write(inboxFile(root, id, "DSCF0007.JPG"), baselineJPEG)
        let store = try LibraryStore(root: root)
        try store.createSession(id: id, date: displayDate, folderName: id)
        try store.upsertPhoto(PhotoRecord(sessionID: id, stem: "DSCF0007", jpgName: "DSCF0007.JPG",
                                          jpgSize: Int64(baselineJPEG.count), jpgSHA256: nil,
                                          jpgMTimeNS: Int64(captureDate.timeIntervalSince1970)
                                              * 1_000_000_000,
                                          jpgState: .complete,
                                          jpgReceived: Int64(baselineJPEG.count)))
        try store.applyChanges(sessionID: id, changes: [
            .init(stem: "DSCF0007", field: .decision, value: .decision(.keep),
                  at: LibraryStore.nowMilliseconds()),
        ])
        store.close()

        _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)

        check(exists(archivedFile(root, id, "DSCF0007.JPG")),
              "the keeper is archived under the session folder")
        let rows = try queueRows(root, id)
        checkEqual(rows.count, 1, "the keeper is queued")
        checkEqual(rows.first?.date, id,
                   "the row is keyed on the archive folder, not the display date")
        checkEqual(rows.first?.archivePath, "DSCF0007.JPG", "and names the archived file")
        checkEqual(rows.first?.captureMTime, captureMilliseconds,
                   "the capture time is the store's recorded mtime")
    }

    // MARK: - a refused finalize writes no rows

    asyncBlock("refused finalize") {
        let (root, cfg) = try tempLibrary("refused")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-06-07"
        try write(inboxFile(root, folder, "DSCF0006.JPG"), baselineJPEG)
        // No decision: the store's undecided count refuses the finalize.
        let id = try await openSession(cfg, [])

        var refused = false
        do {
            _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
        } catch let error as CullBackendError {
            refused = true
            if case .conflict = error {} else { check(false, "expected a 409 conflict, got \(error)") }
        }
        check(refused, "an undecided photo refuses the finalize")
        checkEqual(try storeStatus(root, id), .open, "a refusal that moved nothing reopens the session")
        checkEqual(try queueRows(root, id).count, 0, "a refused finalize queues nothing")
        check(exists(inboxFile(root, folder, "DSCF0006.JPG")), "nothing moved")
    }

    // MARK: - a commit refused after the moves is completed at startup

    asyncBlock("refused-commit-settles") {
        let (root, cfg) = try tempLibrary("refused-commit")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-07-08"
        let id = try await finalizeWithRefusedCommit(root, cfg, folder, "DSCF0010.JPG")
        check(exists(archivedFile(root, folder, "DSCF0010.JPG")), "the keeper is in the archive")

        // The rows are a pure function of durable state, so the next startup
        // rebuilds exactly the queue the failed commit would have written.
        let outcome = LibraryCullBackend.recoverInterruptedFinalizes(cfg: cfg, immichConfigured: true)
        checkEqual(outcome.completed, [id], "the finalize whose files all moved is completed")
        check(outcome.recovering.isEmpty && outcome.reopened.isEmpty, "and nothing else is touched")
        checkEqual(try storeStatus(root, id), .finalized, "the session is finalized")

        let rows = try queueRows(root, id)
        checkEqual(rows.map(\.archivePath), ["DSCF0010.JPG", "DSCF0010.RAF"],
                   "the queue names the keeper files the archive holds")
        checkEqual(rows.map(\.kind), [.jpg, .raw], "each one as the file it is")
        checkEqual(rows.map(\.captureMTime), [captureMilliseconds, captureMilliseconds],
                   "capture times come from the store's recorded mtimes")
        checkEqual(rows.map(\.date), [folder, folder], "rows are keyed on the archive folder")

        let again = LibraryCullBackend.recoverInterruptedFinalizes(cfg: cfg, immichConfigured: true)
        check(again.completed.isEmpty && again.recovering.isEmpty && again.reopened.isEmpty,
              "a second startup pass changes nothing")
    }

    // MARK: - a retried finalize completes it too, instead of answering 404

    asyncBlock("refused-commit-route") {
        let (root, cfg) = try tempLibrary("refused-commit-route")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-07-09"
        let id = try await finalizeWithRefusedCommit(root, cfg, folder, "DSCF0011.JPG")

        let summary = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
        checkEqual(summary.status, "finalized", "the retried finalize completes the session")
        checkEqual(summary.total, 1, "with the counts the store still holds")
        checkEqual(summary.keep, 1, "one keeper")
        checkEqual(try storeStatus(root, id), .finalized, "and the store agrees")
        checkEqual(try queueRows(root, id).map(\.archivePath), ["DSCF0011.JPG", "DSCF0011.RAF"],
                   "the retry queues the keeper files")

        // A further call has nothing left to do: the session is gone for good.
        do {
            _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
            check(false, "a completed session does not finalize twice")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "a completed session answers 404") }
            else { check(false, "a completed session answers 404 (got \(error))") }
        }
        checkEqual(try queueRows(root, id).count, 2, "and writes no second pair of rows")
    }

    // MARK: - an archived file gone at enqueue time still gets its row

    asyncBlock("missing-at-enqueue") {
        let (root, cfg) = try tempLibrary("missing-at-enqueue")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-07-10"
        try write(inboxFile(root, folder, "DSCF0012.JPG"), baselineJPEG)
        let id = try await openSession(cfg, [change("DSCF0012", .decision(.keep))])
        // The archive loses the file after the move and before the commit. An
        // enqueue that probed the archive would silently drop the keeper here;
        // a row the uploader settles as `failed` is visible and retryable.
        let finalizer = CoreFinalizer(cfg: cfg, immichConfigured: true, beforeCommit: {
            try FileManager.default.removeItem(at: archivedFile(root, folder, "DSCF0012.JPG"))
        })
        _ = try await finalizer.finalize(sessionID: id)

        checkEqual(try storeStatus(root, id), .finalized, "the finalize still commits")
        check(!exists(archivedFile(root, folder, "DSCF0012.JPG")), "the archived file is gone")
        let rows = try queueRows(root, id)
        checkEqual(rows.map(\.archivePath), ["DSCF0012.JPG"], "the keeper is queued anyway")
        checkEqual(rows.map(\.kind), [.jpg], "as its JPG slot")
        checkEqual(rows.map(\.captureMTime), [captureMilliseconds],
                   "its capture time is the store's mtime, never a read of the archive")
        checkEqual(rows.map(\.editJSON), [nil] as [String?], "an unedited keeper carries no edit")
    }
}
