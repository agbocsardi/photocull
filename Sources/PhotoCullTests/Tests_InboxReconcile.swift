import Foundation
import PhotoCullCore

// Covers InboxReconcile (Sources/PhotoCullCore/InboxReconcile.swift): the
// docs/ARCHITECTURE.md §2.4 disk reconciliation between one session's inbox
// folder and its `photos` rows.
//
// Every store and folder is built in a throwaway directory under the harness
// temp root; nothing here names a real library path.

private let reconcileJPGs: Set<String> = ["JPG", "JPEG"]
private let reconcileRAWs: Set<String> = ["RAF", "RW2"]

private struct ReconcileFixture {
    let root: URL
    let store: LibraryStore
    let folder: URL

    init(_ tag: String) throws {
        root = try makeTempDir("inbox-reconcile-\(tag)")
        store = try LibraryStore(root: root)
        try store.createSession(id: "s1", date: "2026-12-09", folderName: "2026-12-09_s1")
        folder = InboxReconcile.inboxFolder(store: store, folderName: "2026-12-09_s1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func close() {
        store.close()
        try? FileManager.default.removeItem(at: root)
    }

    func file(_ name: String, bytes: Int) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try touch(url, bytes: bytes)
        return url
    }

    func run() throws -> InboxReconcileSummary {
        try InboxReconcile.reconcile(store: store, sessionID: "s1", folder: folder,
                                     jpgExtensions: reconcileJPGs, rawExtensions: reconcileRAWs)
    }

    func photo(_ stem: String) throws -> PhotoRecord? {
        try store.photos(sessionID: "s1").first { $0.stem == stem }
    }
}

/// A connection handed to its own thread (LibraryStore is not Sendable).
private final class ReconcileThreadStore: @unchecked Sendable {
    let store: LibraryStore
    init(_ store: LibraryStore) { self.store = store }
}

func suiteInboxReconcile() throws {
    // MARK: discovery of new files

    do {
        let fixture = try ReconcileFixture("insert")
        defer { fixture.close() }
        let jpg = try fixture.file("DSCF0001.JPG", bytes: 16)
        _ = try fixture.file("DSCF0001.RAF", bytes: 32)
        _ = try fixture.file("DSCF0002.JPG", bytes: 24)
        _ = try fixture.file("DSCF0003.RAF", bytes: 40)     // RAW with no JPG
        try Data("{}".utf8).write(to: fixture.folder.appendingPathComponent(".photocull.json"))

        let summary = try fixture.run()
        checkEqual(summary.inserted, ["DSCF0001", "DSCF0002", "DSCF0003"],
                   "a pair, a JPG-only file and an orphan RAW all become stems")
        check(summary.changed.isEmpty && summary.removed.isEmpty,
              "nothing changed and nothing was removed on the first pass")
        check(summary.unchanged.isEmpty, "every stem was new")
        checkEqual(summary.session.rev, 2, "rev started at 1 and the pass bumped it once")
        check(summary.didWrite, "the pass reports that it wrote")
        check(!summary.folderMissing, "the folder was there")

        checkEqual(try fixture.store.photos(sessionID: "s1").map(\.stem),
                   ["DSCF0001", "DSCF0002", "DSCF0003"],
                   "the photos table has exactly the three disk stems")
        check(try fixture.store.photos(sessionID: "s1").allSatisfy { $0.stem == $0.stem.uppercased() },
              "stems are stored UPPERCASED")

        guard let pair = try fixture.photo("DSCF0001"),
              let jpgOnly = try fixture.photo("DSCF0002"),
              let rawOnly = try fixture.photo("DSCF0003") else {
            check(false, "the three stems are readable")
            return
        }
        checkEqual(pair.jpgName, "DSCF0001.JPG", "jpg_name is the on-disk name")
        checkEqual(pair.jpgSize, 16, "jpg_size is the on-disk size")
        checkEqual(pair.jpgReceived, 16, "a file on disk counts as fully received")
        checkEqual(pair.jpgState, .complete, "a file on disk is complete")
        checkEqual(pair.rawName, "DSCF0001.RAF", "raw_name is the on-disk name")
        checkEqual(pair.rawSize, 32, "raw_size is the on-disk size")
        checkEqual(pair.rawState, .complete, "the paired RAW is complete")
        check(pair.previewETag == nil && pair.exifJSON == nil,
              "no preview/EXIF cache is invented for a fresh row")

        let attributes = try FileManager.default.attributesOfItem(atPath: jpg.path)
        let expectedMTime = Int64((attributes[.modificationDate] as? Date)
            .map { $0.timeIntervalSince1970 } ?? 0)
        if let mtime = pair.jpgMTimeNS {
            checkEqual(mtime / 1_000_000_000, expectedMTime,
                       "jpg_mtime_ns carries the file's mtime in nanoseconds")
        } else {
            check(false, "jpg_mtime_ns is set for a file on disk")
        }

        checkEqual(jpgOnly.jpgName, "DSCF0002.JPG", "the JPG-only stem has its JPG")
        checkEqual(jpgOnly.jpgState, .complete, "the JPG-only stem is complete")
        checkEqual(jpgOnly.rawState, .missing, "the JPG-only stem has no RAW")
        check(jpgOnly.rawName == nil && jpgOnly.rawSize == nil,
              "the missing RAW leaves no name behind")

        checkEqual(rawOnly.rawName, "DSCF0003.RAF", "the orphan RAW stem keeps its RAW")
        checkEqual(rawOnly.rawState, .complete, "the orphan RAW stem is complete")
        checkEqual(rawOnly.jpgState, .missing, "the orphan RAW stem has no JPG")

        checkEqual(try fixture.store.decisions(sessionID: "s1").count, 0,
                   "reconciliation writes no decision")

        // A file dropped in later joins its stem.
        _ = try fixture.file("DSCF0002.RAF", bytes: 48)
        let added = try fixture.run()
        checkEqual(added.changed, ["DSCF0002"], "a RAW appearing next to a known JPG changes the row")
        checkEqual(try fixture.photo("DSCF0002")?.rawState, .complete,
                   "the new RAW is complete")
        checkEqual(try fixture.photo("DSCF0002")?.rawSize, 48, "the new RAW has its size")
        checkEqual(try fixture.photo("DSCF0002")?.jpgName, "DSCF0002.JPG",
                   "the untouched JPG stays as it was")
    }

    // MARK: an unchanged folder writes nothing and keeps every cache

    do {
        let fixture = try ReconcileFixture("unchanged")
        defer { fixture.close() }
        _ = try fixture.file("DSCF0010.JPG", bytes: 16)
        _ = try fixture.file("DSCF0010.RAF", bytes: 32)
        _ = try fixture.run()

        // Seed what the host knows about the bytes: a verified hash, a preview
        // tag and the EXIF summary.
        guard var row = try fixture.photo("DSCF0010") else {
            check(false, "the stem exists after the first pass")
            return
        }
        row.jpgSHA256 = "jpg-sha"
        row.rawSHA256 = "raw-sha"
        row.previewETag = "etag-1"
        row.exifJSON = #"{"camera":"X-T5"}"#
        let seeded = try fixture.store.upsertPhoto(row)
        checkEqual(seeded.rev, 3, "seeding the cache bumped rev once")

        let summary = try fixture.run()
        checkEqual(summary.unchanged, ["DSCF0010"], "an unchanged stem is reported unchanged")
        check(!summary.didWrite, "an unchanged stem writes nothing")
        checkEqual(summary.session.rev, 3, "an unchanged stem does not bump rev")

        guard let kept = try fixture.photo("DSCF0010") else {
            check(false, "the row is still there")
            return
        }
        checkEqual(kept.jpgSHA256, "jpg-sha", "the JPG hash survives when the bytes did not move")
        checkEqual(kept.rawSHA256, "raw-sha", "the RAW hash survives too")
        checkEqual(kept.previewETag, "etag-1", "the preview tag survives")
        checkEqual(kept.exifJSON, #"{"camera":"X-T5"}"#, "the EXIF cache survives")
        checkEqual(kept.jpgState, .complete, "the JPG stays complete")
    }

    // MARK: an in-place change invalidates caches and keeps the decision

    do {
        let fixture = try ReconcileFixture("changed")
        defer { fixture.close() }
        _ = try fixture.file("DSCF0020.JPG", bytes: 16)
        _ = try fixture.file("DSCF0020.RAF", bytes: 32)
        _ = try fixture.run()
        try fixture.store.applyChanges(sessionID: "s1", changes: [
            SessionChange(stem: "DSCF0020", field: .decision, value: .decision(.keep), at: 10),
            SessionChange(stem: "DSCF0020", field: .rotation, value: .rotation(1), at: 10),
        ])

        guard var row = try fixture.photo("DSCF0020") else {
            check(false, "the stem exists before the edit")
            return
        }
        row.jpgSHA256 = "jpg-sha"
        row.rawSHA256 = "raw-sha"
        row.previewETag = "etag-1"
        row.exifJSON = "{}"
        let before = try fixture.store.upsertPhoto(row)

        // The JPG is replaced in place: same stem, new bytes.
        _ = try fixture.file("DSCF0020.JPG", bytes: 40)
        let summary = try fixture.run()
        checkEqual(summary.changed, ["DSCF0020"], "a replaced JPG changes its stem")
        checkEqual(summary.inserted.count + summary.removed.count, 0,
                   "nothing was inserted or removed by the change")
        checkEqual(summary.session.rev, before.rev + 1, "the change bumped rev exactly once")

        guard let after = try fixture.photo("DSCF0020") else {
            check(false, "the changed row is still there")
            return
        }
        checkEqual(after.jpgSize, 40, "the new size is recorded")
        check(after.jpgSHA256 == nil, "the JPG hash is dropped: it described the old bytes")
        checkEqual(after.rawSHA256, "raw-sha", "the untouched RAW keeps its hash")
        check(after.previewETag == nil, "the preview tag is invalidated")
        check(after.exifJSON == nil, "the EXIF cache is invalidated")
        checkEqual(after.jpgState, .complete, "the replaced file is complete again")
        checkEqual(after.jpgReceived, 40, "the replaced file counts as fully received")
        checkEqual(after.rawSize, 32, "the RAW metadata is untouched")

        let decisions = try fixture.store.decisions(sessionID: "s1")
        checkEqual(decisions.count, 1, "the decision row survived the change")
        checkEqual(decisions.first?.stem, "DSCF0020", "the decision belongs to the changed stem")
        checkEqual(decisions.first?.decision, .keep, "the decision value is preserved")
        checkEqual(decisions.first?.rotation, 1, "the rotation is preserved")
    }

    // MARK: an mtime-only change (same size) is still a change

    do {
        let fixture = try ReconcileFixture("mtime")
        defer { fixture.close() }
        let jpg = try fixture.file("DSCF0030.JPG", bytes: 16)
        _ = try fixture.run()
        guard var row = try fixture.photo("DSCF0030") else {
            check(false, "the stem exists before the touch")
            return
        }
        row.jpgSHA256 = "jpg-sha"
        row.previewETag = "etag-1"
        _ = try fixture.store.upsertPhoto(row)

        // Same bytes, later mtime: FileManager copies the file over itself.
        let later = Date(timeIntervalSinceNow: 5)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: jpg.path)

        let summary = try fixture.run()
        checkEqual(summary.changed, ["DSCF0030"], "a bare mtime change counts as changed")
        guard let after = try fixture.photo("DSCF0030") else {
            check(false, "the touched row is still there")
            return
        }
        checkEqual(after.jpgSize, 16, "the size did not change")
        check(after.jpgSHA256 == nil, "the hash is dropped on an mtime change")
        check(after.previewETag == nil, "the preview tag is dropped on an mtime change")
        check(after.jpgMTimeNS != row.jpgMTimeNS, "the new mtime is recorded")
    }

    // MARK: files disappearing

    do {
        let fixture = try ReconcileFixture("removed")
        defer { fixture.close() }
        let jpg = try fixture.file("DSCF0040.JPG", bytes: 16)
        let raw = try fixture.file("DSCF0040.RAF", bytes: 32)
        _ = try fixture.file("DSCF0041.JPG", bytes: 8)
        _ = try fixture.run()
        try fixture.store.applyChanges(sessionID: "s1", changes: [
            SessionChange(stem: "DSCF0040", field: .decision, value: .decision(.reject), at: 5),
        ])
        guard var row = try fixture.photo("DSCF0040") else {
            check(false, "the stem exists before the deletion")
            return
        }
        row.previewETag = "etag-1"
        row.exifJSON = "{}"
        _ = try fixture.store.upsertPhoto(row)

        // JPG removed in Finder while the RAW remains: the stem becomes RAW-only.
        try FileManager.default.removeItem(at: jpg)
        let jpgGone = try fixture.run()
        checkEqual(jpgGone.changed, ["DSCF0040"], "the stem changed when its JPG vanished")
        checkEqual(jpgGone.removed.count, 0, "the RAW keeps the stem alive")
        guard let rawOnly = try fixture.photo("DSCF0040") else {
            check(false, "the RAW-only row is still there")
            return
        }
        check(rawOnly.jpgName == nil && rawOnly.jpgSize == nil && rawOnly.jpgMTimeNS == nil,
              "the removed JPG leaves no name, size or mtime")
        checkEqual(rawOnly.jpgState, .missing, "the JPG state is back to missing")
        checkEqual(rawOnly.jpgReceived, 0, "no bytes of the removed JPG remain counted")
        checkEqual(rawOnly.rawName, "DSCF0040.RAF", "the RAW is still recorded")
        check(rawOnly.previewETag == nil && rawOnly.exifJSON == nil,
              "the preview falls back to the RAW, so its cache is invalidated")
        checkEqual(try fixture.store.decisions(sessionID: "s1").first?.stem, "DSCF0040",
                   "the decision of a stem that lost its JPG is kept")
        checkEqual(try fixture.store.decisions(sessionID: "s1").first?.decision, .reject,
                   "the decision value is unchanged")

        // Both files gone: the row goes, the decisions row stays.
        try FileManager.default.removeItem(at: raw)
        let gone = try fixture.run()
        checkEqual(gone.removed, ["DSCF0040"], "a stem with no files left is removed")
        checkEqual(try fixture.store.photos(sessionID: "s1").map(\.stem), ["DSCF0041"],
                   "only the surviving stem remains")
        checkEqual(try fixture.store.decisions(sessionID: "s1").count, 1,
                   "removing a photo never touches its decision")
        check(gone.session.rev > jpgGone.session.rev,
              "the deletion bumped rev past the previous pass")

        // The same files coming back re-create the row and keep the decision.
        _ = try fixture.file("DSCF0040.JPG", bytes: 16)
        let back = try fixture.run()
        checkEqual(back.inserted, ["DSCF0040"], "a returning stem is inserted again")
        checkEqual(try fixture.store.decisions(sessionID: "s1").first?.decision, .reject,
                   "the decision survived the round trip through disk")
    }

    // MARK: a declared upload that has not landed yet is not deleted

    do {
        let fixture = try ReconcileFixture("declared")
        defer { fixture.close() }
        _ = try fixture.file("DSCF0050.JPG", bytes: 16)
        try fixture.store.upsertPhoto(PhotoRecord(
            sessionID: "s1", stem: "DSCF0051", jpgName: "DSCF0051.JPG", jpgSize: 900,
            jpgState: .missing))
        try fixture.store.upsertPhoto(PhotoRecord(
            sessionID: "s1", stem: "DSCF0052", jpgName: "DSCF0052.JPG", jpgSize: 900,
            jpgState: .partial, jpgReceived: 300))

        let summary = try fixture.run()
        checkEqual(summary.removed.count, 0, "a scan of the folder deletes no declared upload")
        checkEqual(try fixture.store.photos(sessionID: "s1").map(\.stem),
                   ["DSCF0050", "DSCF0051", "DSCF0052"],
                   "declared rows survive a pass over the folder")
        checkEqual(try fixture.photo("DSCF0052")?.jpgState, .partial,
                   "the in-flight upload keeps its partial state")
        checkEqual(try fixture.photo("DSCF0051")?.jpgSize, 900,
                   "the declared size of the waiting row is untouched")
    }

    // MARK: a folder that is not there is reported, not destroyed

    do {
        let fixture = try ReconcileFixture("missing-folder")
        defer { fixture.close() }
        _ = try fixture.file("DSCF0060.JPG", bytes: 16)
        let first = try fixture.run()
        try FileManager.default.removeItem(at: fixture.folder)

        let summary = try fixture.run()
        check(summary.folderMissing, "the missing folder is reported instead of crashing")
        checkEqual(summary.session.rev, first.session.rev, "an absent folder bumps nothing")
        check(!summary.didWrite, "an absent folder writes nothing")
        checkEqual(try fixture.store.photos(sessionID: "s1").map(\.stem), ["DSCF0060"],
                   "the rows of an absent folder are left alone")
    }

    // MARK: a session that is not open is refused before any write

    do {
        let fixture = try ReconcileFixture("not-writable")
        defer { fixture.close() }
        let jpg = try fixture.file("DSCF0070.JPG", bytes: 16)
        _ = try fixture.file("DSCF0071.JPG", bytes: 16)
        let first = try fixture.run()
        try FileManager.default.removeItem(at: jpg)
        let finalizing = try fixture.store.beginFinalize(sessionID: "s1")

        var refused: LibraryStoreError?
        do {
            _ = try fixture.run()
        } catch let error as LibraryStoreError {
            refused = error
        }
        checkEqual(refused, .sessionNotWritable(id: "s1", status: .finalizing),
                   "reconciling a finalizing session is refused")
        checkEqual(try fixture.store.photos(sessionID: "s1").count, 2,
                   "the refused pass deleted nothing")
        checkEqual(try fixture.store.session(id: "s1")?.rev, finalizing.rev,
                   "the refused pass did not bump rev")
        check(first.session.rev < finalizing.rev, "the finalize itself bumped rev")
        checkEqual(first.removed.count + first.changed.count + first.inserted.count, 2,
                   "the first pass inserted both stems")
    }

    // MARK: two connections reconciling the same folder at once

    do {
        let fixture = try ReconcileFixture("concurrent")
        defer { fixture.close() }
        for index in 0..<4 {
            _ = try fixture.file("DSCF01\(index)0.JPG", bytes: 16)
            _ = try fixture.file("DSCF01\(index)0.RAF", bytes: 32)
        }
        fixture.store.close()

        // Two stores = two connections over the same database, both scanning the
        // same folder: whichever order their per-row transactions land in, the
        // rows must end up identical and be written once.
        let first = ReconcileThreadStore(try LibraryStore(root: fixture.root))
        let second = ReconcileThreadStore(try LibraryStore(root: fixture.root))
        defer { first.store.close() }
        defer { second.store.close() }
        let folder = fixture.folder

        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let errors = LockedBox<[String]>([])

        Thread.detachNewThread {
            started.wait()
            do {
                _ = try InboxReconcile.reconcile(store: first.store, sessionID: "s1",
                                                 folder: folder, jpgExtensions: reconcileJPGs,
                                                 rawExtensions: reconcileRAWs)
            } catch {
                errors.update { $0.append("first: \(error)") }
            }
            finished.signal()
        }
        started.signal()
        do {
            _ = try InboxReconcile.reconcile(store: second.store, sessionID: "s1",
                                             folder: folder, jpgExtensions: reconcileJPGs,
                                             rawExtensions: reconcileRAWs)
        } catch {
            errors.update { $0.append("second: \(error)") }
        }
        finished.wait()

        let failures = errors.snapshot()
        check(failures.isEmpty, "both connections reconciled without busy errors: \(failures)")
        checkEqual(try second.store.photos(sessionID: "s1").map(\.stem),
                   ["DSCF0100", "DSCF0110", "DSCF0120", "DSCF0130"],
                   "the concurrent passes agree on the stems")
        checkEqual(try first.store.photos(sessionID: "s1").count, 4,
                   "the other connection sees the same four rows")

        // Each pass is one transaction: the second sees identical rows and
        // writes nothing, so rev is 1 (create) + 1 (the one writing pass).
        checkEqual(try second.store.session(id: "s1")?.rev, 2,
                   "no row was written twice by the two connections")
    }

    // MARK: a completed JPG next to a RAW still uploading keeps the upload

    do {
        let fixture = try ReconcileFixture("mixed-upload")
        defer { fixture.close() }
        _ = try fixture.file("DSCF0060.JPG", bytes: 16)
        try fixture.store.upsertPhoto(PhotoRecord(
            sessionID: "s1", stem: "DSCF0060",
            rawName: "DSCF0060.RAF", rawSize: 500, rawState: .partial, rawReceived: 200))

        let summary = try fixture.run()
        checkEqual(summary.changed, ["DSCF0060"], "the landed JPG updates the row")
        let row = try fixture.photo("DSCF0060")
        checkEqual(row?.jpgState, .complete, "the JPG on disk is recorded")
        checkEqual(row?.rawState, .partial, "the RAW upload in flight keeps its state")
        checkEqual(row?.rawReceived, 200, "the RAW upload keeps its progress")
        checkEqual(row?.rawName, "DSCF0060.RAF", "the RAW upload keeps its manifest name")
    }

    // MARK: a stem whose file can't be inspected is left alone

    do {
        let fixture = try ReconcileFixture("uncertain")
        defer { fixture.close() }
        let target = try fixture.file("DSCF0070.JPG", bytes: 16)
        _ = try fixture.run()
        let before = try fixture.photo("DSCF0070")
        // A dangling symlink that FilePairs picks over the real file
        // (alphabetically last) makes the stem uncertain, not deleted.
        try FileManager.default.createSymbolicLink(
            at: fixture.folder.appendingPathComponent("DSCF0070.jpeg"),
            withDestinationURL: target.appendingPathExtension("missing"))
        let summary = try fixture.run()
        check(summary.removed.isEmpty && summary.changed.isEmpty,
              "an uncertain stem is neither changed nor removed")
        checkEqual(try fixture.photo("DSCF0070"), before, "its row is untouched")
    }

    // MARK: an older file in the inbox does not complete an upload in flight

    do {
        let fixture = try ReconcileFixture("stale-file")
        defer { fixture.close() }
        _ = try fixture.file("DSCF0080.JPG", bytes: 16)
        try fixture.store.upsertPhoto(PhotoRecord(
            sessionID: "s1", stem: "DSCF0080",
            jpgName: "DSCF0080.JPG", jpgSize: 900, jpgState: .partial, jpgReceived: 100))
        _ = try fixture.run()
        let row = try fixture.photo("DSCF0080")
        checkEqual(row?.jpgState, .partial, "the upload's slot stays partial")
        checkEqual(row?.jpgSize, 900, "the upload's declared size is kept")
        checkEqual(row?.jpgReceived, 100, "the upload's progress is kept")
    }

    // MARK: updatePhotos rejects a stem written twice

    do {
        let fixture = try ReconcileFixture("duplicate")
        defer { fixture.close() }
        let row = PhotoRecord(sessionID: "s1", stem: "DSCF0090", jpgName: "DSCF0090.JPG",
                              jpgSize: 1, jpgState: .complete, jpgReceived: 1)
        var threw = false
        do {
            try fixture.store.updatePhotos(sessionID: "s1") { _ in ([row, row], []) }
        } catch { threw = true }
        check(threw, "a duplicate upsert is refused")
        checkEqual(try fixture.photo("DSCF0090"), nil, "nothing was written")
    }

    // MARK: a symlink in the inbox is never a session folder

    do {
        let fm = FileManager.default
        let root = try makeTempDir("reconcile-inbox-symlink")
        defer { try? fm.removeItem(at: root) }
        let outside = try makeTempDir("reconcile-inbox-symlink-target")
        defer { try? fm.removeItem(at: outside) }
        let inbox = root.appendingPathComponent("inbox")
        try fm.createDirectory(at: inbox.appendingPathComponent("2026-01-01"),
                               withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: inbox.appendingPathComponent("2026-01-02"),
                                  withDestinationURL: outside)
        checkEqual(InboxReconcile.inboxFolders(inbox: inbox).map(\.lastPathComponent),
                   ["2026-01-01"], "a symlinked inbox entry is not listed")
        let store = try LibraryStore(root: root)
        defer { store.close() }
        check((try? store.openInboxFolder("2026-01-02")) == nil,
              "a symlinked inbox entry is not opened as a session")
    }

    // MARK: the dev gate does not judge an unresolved `..` suffix by its prefix

    check(!LibraryMode.devContains(LibraryMode.devRoot + "/missing-\(UUID().uuidString)/../../../x"),
          "a missing component followed by .. is not inside the dev root")
}
