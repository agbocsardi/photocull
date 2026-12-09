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
// §2.4 step 4, §5). The queue of a finalize is staged, under the session-folder
// lock, from exactly the sidecar Finalize acts on and the pairs it is about to
// move, and the transaction that marks the session `finalized` is what makes
// those rows `pending`. So:
//   * a keeper with a RAW is archived as its `image-core` edit already, so it
//     gets a plain JPG row (no `edit_json`) plus its RAW row;
//   * a JPG-only edited keeper keeps the uncropped original in the archive and
//     gets `edit_json`, which `ImmichUploader` renders on demand — including an
//     edit only the sidecar knows, which the store never received;
//   * `capture_mtime` is an `lstat` of the source at staging time, the value the
//     retired file hand-off read as Immich's `fileCreatedAt`;
//   * a reject is trashed, never queued, and a host with no Immich target stages
//     nothing at all;
//   * a refused finalize stages nothing (and retracts anything an earlier
//     attempt staged), a commit that fails leaves the session `recovering` with
//     its rows still `staged`, i.e. invisible to the uploader;
//   * nothing about completion is inferred from the archive: an
//     `archive/<folder>/` that a *different* session left behind never finalizes
//     a session whose inbox folder is gone, while a finalize that keeps its
//     inbox folder (an extra non-photo file in it) still finalizes.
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

private func inboxFolderURL(_ root: URL, _ folder: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(folder)
}

private func inboxFile(_ root: URL, _ folder: String, _ name: String) -> URL {
    inboxFolderURL(root, folder).appendingPathComponent(name)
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

/// A store that refuses the finalize's commit (`CoreFinalizer.beforeCommit`).
private struct RefusedCommit: Error {}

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
        checkEqual(rows.map(\.status), [.pending, .pending],
                   "the commit published the rows the finalize staged")
        checkEqual(rows.map(\.attempts), [0, 0], "a fresh row has no failed attempt")
        check(rows.allSatisfy { $0.editJSON == nil }, "a RAW-backed keeper needs no render")
        check(rows.allSatisfy { $0.captureMTime == captureMilliseconds },
              "capture time is the source's mtime, read before the move")
        check(exists(archivedFile(root, folder, "DSCF0001.JPG")), "the keeper's JPG is archived")
        check(exists(archivedFile(root, folder, "DSCF0001.RAF")), "the keeper's RAW is archived")
        checkEqual(rows.map(\.sessionID), [id, id], "both rows belong to the session")

        // A finalized session is gone: a second call neither reopens it nor
        // queues a second pair of rows.
        do {
            _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
            check(false, "a finalized session does not finalize twice")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "a finalized session answers 404") }
            else { check(false, "a finalized session answers 404 (got \(error))") }
        }
        checkEqual(try queueRows(root, id).count, 2, "and writes no second pair of rows")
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

    // MARK: - an edit only the sidecar knows reaches the queue

    asyncBlock("sidecar-only edit") {
        let (root, cfg) = try tempLibrary("sidecar-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-02-10"
        try write(inboxFile(root, folder, "DSCF0008.JPG"), baselineJPEG)
        let id = try await openSession(cfg, [change("DSCF0008", .decision(.keep))])
        // A legacy Mac crop: written to `.photocull.json` with no stamp, so the
        // store has no crop at all for the stem. The rows must still describe
        // what Finalize is moving — the sidecar it merges and acts on — or the
        // keeper would be uploaded uncropped.
        let folderURL = inboxFolderURL(root, folder)
        let sidecar = try Session.load(folder: folderURL)
        sidecar.setCrop("DSCF0008", CropRect(x: 0.05, y: 0.25, w: 0.5, h: 0.5), at: 0)
        try sidecar.save(folder: folderURL)

        _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)

        let rows = try queueRows(root, id)
        checkEqual(rows.count, 1, "the JPG-only keeper queues one file")
        let edit = ImmichEdit.decode(rows.first?.editJSON)
        checkClose(edit?.crop?.y ?? -1, 0.25, 0.0001,
                   "the sidecar-only crop reaches the uploader")
        checkClose(edit?.crop?.h ?? -1, 0.5, 0.0001, "… whole")
        checkEqual(try Data(contentsOf: archivedFile(root, folder, "DSCF0008.JPG")), baselineJPEG,
                   "the archive still holds the uncropped original")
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

    // MARK: - a RAW-only keeper is queued as its RAW

    asyncBlock("raw-only keeper") {
        let (root, cfg) = try tempLibrary("raw-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-03-05"
        try write(inboxFile(root, folder, "DSCF0014.JPG"), baselineJPEG)
        try write(inboxFile(root, folder, "DSCF0014.RAF"), Data(repeating: 0x52, count: 128))
        let id = try await openSession(cfg, [change("DSCF0014", .decision(.keep))])
        // The owner deleted the JPG in Finder: the stem is archived as its RAW
        // alone, and it is still a keeper file, so it is still queued.
        try FileManager.default.removeItem(at: inboxFile(root, folder, "DSCF0014.JPG"))

        _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)

        check(exists(archivedFile(root, folder, "DSCF0014.RAF")), "the RAW is archived")
        check(!exists(archivedFile(root, folder, "DSCF0014.JPG")), "no JPG was archived for it")
        let rows = try queueRows(root, id)
        checkEqual(rows.map(\.kind), [.raw], "the raw-only keeper queues its RAW")
        checkEqual(rows.map(\.archivePath), ["DSCF0014.RAF"], "named as it was archived")
        checkEqual(rows.map(\.captureMTime), [captureMilliseconds], "with the source's mtime")
        checkEqual(rows.map(\.editJSON), [nil] as [String?], "and no edit to render")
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
                   "a host with no Immich target stages nothing at all")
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
                   "the capture time is the source's mtime")
    }

    // MARK: - a refused finalize stages nothing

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

    // MARK: - a taken archive name refuses before anything is staged

    asyncBlock("collision stages nothing") {
        let (root, cfg) = try tempLibrary("collision")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-06-08"
        try write(inboxFile(root, folder, "DSCF0009.JPG"), baselineJPEG)
        // A keeper name the archive already holds: Finalize refuses under its
        // lock, before any photo moves, so nothing may be staged for it.
        try write(archivedFile(root, folder, "DSCF0009.JPG"), Data(repeating: 0x00, count: 4))
        let id = try await openSession(cfg, [change("DSCF0009", .decision(.keep))])

        do {
            _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
            check(false, "a taken archive name refuses the finalize")
        } catch let error as CullBackendError {
            if case .conflict = error { check(true, "the collision is a 409 conflict") }
            else { check(false, "a collision is a 409 conflict (got \(error))") }
        }
        checkEqual(try storeStatus(root, id), .open, "the collision reopens the session")
        checkEqual(try queueRows(root, id).count, 0, "and stages no row at all")
        checkEqual(try Data(contentsOf: archivedFile(root, folder, "DSCF0009.JPG")),
                   Data(repeating: 0x00, count: 4), "the archive's own file is untouched")
        check(exists(inboxFile(root, folder, "DSCF0009.JPG")), "the keeper is still in the inbox")
    }

    // MARK: - a commit that fails leaves the rows staged, never uploaded

    asyncBlock("failed commit") {
        let (root, cfg) = try tempLibrary("failed-commit")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-07-08"
        try write(inboxFile(root, folder, "DSCF0010.JPG"), baselineJPEG)
        try write(inboxFile(root, folder, "DSCF0010.RAF"), Data(repeating: 0x52, count: 128))
        let id = try await openSession(cfg, [change("DSCF0010", .decision(.keep))])

        let refused = CoreFinalizer(cfg: cfg, immichConfigured: true,
                                    beforeCommit: { throw RefusedCommit() })
        do {
            _ = try await refused.finalize(sessionID: id)
            check(false, "a store that refuses the commit fails the finalize")
        } catch let error as CullBackendError {
            if case .failure = error { check(true, "the refused commit is a 500") }
            else { check(false, "the refused commit is a 500 (got \(error))") }
        }
        checkEqual(try storeStatus(root, id), .recovering,
                   "the refused commit holds the session recovering")
        check(exists(archivedFile(root, folder, "DSCF0010.JPG")),
              "every file had moved before the commit")
        check(ServerFinalize.interrupted(cfg: cfg, date: folder),
              "Finalize's recovery record is left in place for the repair")
        let rows = try queueRows(root, id)
        checkEqual(rows.map(\.status), [.staged, .staged],
                   "the rows the finalize staged stay staged")
        checkEqual(rows.map(\.archivePath), ["DSCF0010.JPG", "DSCF0010.RAF"],
                   "and already name the keeper files")
        let store = try LibraryStore(root: root)
        defer { store.close() }
        checkEqual(try store.nextDueImmichRow(), nil, "the uploader cannot pick a staged row")
        checkEqual(try store.immichQueueCounts(), ImmichQueueCounts(),
                   "and no count reports one")
    }

    // MARK: - a finalize that keeps its inbox folder still finalizes

    asyncBlock("retained folder") {
        let (root, cfg) = try tempLibrary("retained")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-07-09"
        try write(inboxFile(root, folder, "DSCF0011.JPG"), baselineJPEG)
        // Something that is not a photo keeps the session folder alive after the
        // last move: Finalize says so in `retainedFolders` and the session is
        // finalized anyway, with its rows in the queue.
        try write(inboxFile(root, folder, "notes.txt"), Data("keep me".utf8))
        let id = try await openSession(cfg, [change("DSCF0011", .decision(.keep))])

        let summary = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
        checkEqual(summary.status, "finalized", "the session is finalized")
        checkEqual(try storeStatus(root, id), .finalized, "the store agrees")
        check(exists(inboxFile(root, folder, "notes.txt")), "the non-photo file is left alone")
        checkEqual(try queueRows(root, id).map(\.status), [.pending],
                   "its keeper is queued and pending")
    }

    // MARK: - an archive day folder left by another session proves nothing

    asyncBlock("earlier archive does not finalize") {
        let (root, cfg) = try tempLibrary("earlier-archive")
        defer { try? FileManager.default.removeItem(at: root) }
        // A previous shoot archived into this very folder name...
        try write(archivedFile(root, "2026-07-10", "DSCF9000.JPG"), baselineJPEG)
        // ...and this session's inbox folder is gone (deleted in Finder, or a
        // finalize that died before it moved anything).
        try write(inboxFile(root, "2026-07-10", "DSCF0012.JPG"), baselineJPEG)
        let id = try await openSession(cfg, [change("DSCF0012", .decision(.keep))])
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: id)
        store.close()
        try FileManager.default.removeItem(at: inboxFolderURL(root, "2026-07-10"))

        do {
            _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
            check(false, "a session with no inbox folder does not finalize")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "it answers 404") }
            else { check(false, "it answers 404 (got \(error))") }
        }
        checkEqual(try storeStatus(root, id), .finalizing,
                   "the session is not finalized by a folder it never archived")
        checkEqual(try queueRows(root, id).count, 0, "and nothing is queued for it")

        // The startup settlement does not guess either: the folder is gone, so
        // whether files moved cannot be known.
        let outcome = LibraryCullBackend.recoverInterruptedFinalizes(cfg: cfg)
        checkEqual(outcome.recovering, [id], "startup holds it for a repair")
        checkEqual(outcome.reopened, [], "and reopens nothing it cannot see")
        checkEqual(try storeStatus(root, id), .recovering, "it is recovering, not finalized")
    }

    // MARK: - an archived file gone after the moves still keeps its row

    asyncBlock("archived-file-gone") {
        let (root, cfg) = try tempLibrary("archived-gone")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = "2026-07-11"
        try write(inboxFile(root, folder, "DSCF0013.JPG"), baselineJPEG)
        let id = try await openSession(cfg, [change("DSCF0013", .decision(.keep))])
        // The rows are staged before the file moves, so the archive is never read
        // to build them: a file that goes away afterwards is queued anyway, and
        // the uploader settles it as a visible, retryable `failed` row.
        let finalizer = CoreFinalizer(cfg: cfg, immichConfigured: true, beforeCommit: {
            try FileManager.default.removeItem(at: archivedFile(root, folder, "DSCF0013.JPG"))
        })
        _ = try await finalizer.finalize(sessionID: id)

        checkEqual(try storeStatus(root, id), .finalized, "the finalize still commits")
        check(!exists(archivedFile(root, folder, "DSCF0013.JPG")), "the archived file is gone")
        let rows = try queueRows(root, id)
        checkEqual(rows.map(\.archivePath), ["DSCF0013.JPG"], "the keeper is queued anyway")
        checkEqual(rows.map(\.kind), [.jpg], "as its JPG slot")
        checkEqual(rows.map(\.captureMTime), [captureMilliseconds],
                   "its capture time is the source's lstat, never a read of the archive")
        checkEqual(rows.map(\.editJSON), [nil] as [String?], "an unedited keeper carries no edit")
    }
}
