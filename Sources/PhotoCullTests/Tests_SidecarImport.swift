import Foundation
import PhotoCullCore

// Covers the one-time `.photocull.json` import (SidecarImport.swift,
// docs/ARCHITECTURE.md §2.4): a folder that is not in `state.db` yet gets a
// session and the sidecar's decisions/crops/tilts/rotations once, pre-stamp
// values included; a tracked folder is never re-imported; the sidecar itself is
// only read; a missing or corrupt sidecar still creates an empty session; and
// the whole import is one transaction.
//
// Every root is a throwaway directory under the harness temp root. Nothing here
// names a real library path, and nothing outside /tmp is written.

private func sidecarRoot(_ tag: String) throws -> URL {
    let root = try makeTempDir("sidecar-import-\(tag)")
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("inbox"), withIntermediateDirectories: true)
    return root
}

private func inboxFolder(_ root: URL, _ name: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(name)
}

@discardableResult
private func writeSidecar(_ folder: URL, _ json: String) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(".photocull.json")
    try Data(json.utf8).write(to: url)
    return url
}

private func decisionRow(_ store: LibraryStore, _ sessionID: String,
                         _ stem: String) throws -> DecisionRecord? {
    try store.decisions(sessionID: sessionID).first { $0.stem == stem }
}

/// A store handed to its own thread (LibraryStore is not Sendable).
private final class ImportStore: @unchecked Sendable {
    let store: LibraryStore
    init(_ store: LibraryStore) { self.store = store }
}

func suiteSidecarImport() throws {
    let t0 = LibraryStore.nowMilliseconds()

    // MARK: a folder with no sidecar still gets a session

    do {
        let root = try sidecarRoot("no-sidecar")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-01-02")
        try touch(folder.appendingPathComponent("DSCF0001.JPG"))
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-01-02", now: t0)
        checkEqual(opened.outcome, .created, "an untracked folder creates a session")
        checkEqual(opened.importedStems, 0, "nothing is imported without a sidecar")
        checkEqual(opened.session.status, .open, "the new session is open")
        checkEqual(opened.session.date, "2026-01-02", "a date-named folder keeps its name as the date")
        checkEqual(opened.session.folderName, "2026-01-02", "the folder name is recorded")
        checkEqual(opened.session.rev, 1, "a fresh session starts at rev 1")
        checkEqual(opened.session.createdAt, t0, "the session records its creation time")
        check(opened.session.id != "2026-01-02", "the id is opaque, not the folder name")
        checkEqual(try store.sessions().count, 1, "exactly one session exists")
        checkEqual(try store.decisions(sessionID: opened.session.id).count, 0, "no decision rows")
        checkEqual(try store.photos(sessionID: opened.session.id).count, 0,
                   "the import does not scan files for photos")
        check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("DSCF0001.JPG").path),
              "the folder keeps its files")
    }

    // MARK: a corrupt sidecar creates an empty session, keeps the file and the folder

    do {
        let root = try sidecarRoot("corrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-02-03")
        try touch(folder.appendingPathComponent("DSCF0002.JPG"))
        let sidecar = try writeSidecar(folder, "{ this is not json")
        let before = try Data(contentsOf: sidecar)
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-02-03", now: t0)
        checkEqual(opened.outcome, .created, "a corrupt sidecar is not an import")
        checkEqual(try store.decisions(sessionID: opened.session.id).count, 0,
                   "a corrupt sidecar imports nothing")
        checkEqual(try Data(contentsOf: sidecar), before, "the corrupt sidecar is left byte-for-byte")
        check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("DSCF0002.JPG").path),
              "the folder survives a corrupt sidecar")
    }

    // MARK: pre-stamp values land, then lose to a real stamped edit

    do {
        let root = try sidecarRoot("pre-stamp")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-03-04")
        try touch(folder.appendingPathComponent("DSCF0003.JPG"))
        // No "stamps" key at all: every value is a pre-stamp (Go-app) edit.
        let sidecar = try writeSidecar(folder, """
            {"version":1,"last_index":7,
             "decisions":{"DSCF0003":"keep","DSCF0004":"reject"},
             "crops":{"DSCF0003":{"x":0.1,"y":0.2,"w":0.5,"h":0.6}},
             "tilts":{"DSCF0003":-3.5,"DSCF0004":1.25},
             "rotations":{"DSCF0004":3}}
            """)
        let before = try Data(contentsOf: sidecar)
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-03-04", now: t0)
        checkEqual(opened.outcome, .imported, "a sidecar with values is an import")
        checkEqual(opened.importedStems, 2, "both stems are imported")
        let session = opened.session.id

        let first = try decisionRow(store, session, "DSCF0003")
        checkEqual(first?.decision, .keep, "the pre-stamp keep is stored")
        checkEqual(first?.decisionAt, 0, "an unstamped decision keeps stamp 0")
        checkEqual(first?.crop, CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.6), "the crop is stored")
        checkEqual(first?.cropAt, 0, "an unstamped crop keeps stamp 0")
        checkClose(first?.tilt ?? 0, -3.5, 0.001, "a negative pre-stamp tilt survives the import")
        checkEqual(first?.tiltAt, 0, "an unstamped tilt keeps stamp 0")
        checkEqual(first?.rotation, 0, "no rotation means 0")

        let second = try decisionRow(store, session, "DSCF0004")
        checkEqual(second?.decision, .reject, "the pre-stamp reject is stored")
        checkEqual(second?.rotation, 3, "the quarter turn is stored")
        checkEqual(second?.rotationAt, 0, "an unstamped rotation keeps stamp 0")
        checkClose(second?.tilt ?? 0, 1.25, 0.001, "the other tilt is stored")

        // A real edit (any positive stamp) beats a pre-stamp (0) on every field.
        _ = try store.applyChanges(sessionID: session, changes: [
            SessionChange(stem: "DSCF0003", field: .decision, value: .decision(.reject), at: 5),
            SessionChange(stem: "DSCF0003", field: .tilt, value: .tilt(2.0), at: 5),
            SessionChange(stem: "DSCF0003", field: .crop, value: .crop(nil), at: 5),
            SessionChange(stem: "DSCF0004", field: .rotation, value: .rotation(1), at: 5),
        ], now: t0)
        let editedFirst = try decisionRow(store, session, "DSCF0003")
        checkEqual(editedFirst?.decision, .reject, "a stamped edit beats the pre-stamp decision")
        checkEqual(editedFirst?.decisionAt, 5, "the stamped decision's stamp is kept")
        checkClose(editedFirst?.tilt ?? 0, 2.0, 0.001, "a stamped edit beats the pre-stamp tilt")
        checkEqual(editedFirst?.crop, nil, "a stamped clear beats the pre-stamp crop")
        checkEqual(try decisionRow(store, session, "DSCF0004")?.rotation, 1,
                   "a stamped edit beats the pre-stamp rotation")

        // Opening again imports nothing: not the values, not the sidecar bytes.
        let rev = try store.session(id: session)?.rev
        let reopened = try store.openInboxFolder("2026-03-04", now: t0 + 1_000)
        checkEqual(reopened.outcome, .tracked, "a second open is tracked, not imported")
        checkEqual(reopened.session.id, session, "the second open returns the same session")
        checkEqual(reopened.importedStems, 0, "the second open imports nothing")
        checkEqual(try store.session(id: session)?.rev, rev, "the second open does not bump rev")
        checkEqual(try store.decisions(sessionID: session).count, 2, "no decision rows were added")
        checkEqual(try decisionRow(store, session, "DSCF0003")?.decision, .reject,
                   "the second open does not resurrect the sidecar's decision")
        checkEqual(try Data(contentsOf: sidecar), before, "the sidecar is left byte-for-byte")
        check(FileManager.default.fileExists(atPath: sidecar.path), "the sidecar is not deleted")
    }

    // MARK: stamped sidecar values keep their stamps and lose only to newer ones

    do {
        let root = try sidecarRoot("stamped")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-04-05")
        try touch(folder.appendingPathComponent("DSCF0005.JPG"))
        try writeSidecar(folder, """
            {"version":1,
             "decisions":{"DSCF0005":"keep"},
             "rotations":{"DSCF0005":2},
             "stamps":{"DSCF0005":{"decision":111,"rotation":222}}}
            """)
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-04-05", now: t0)
        let session = opened.session.id
        checkEqual(try decisionRow(store, session, "DSCF0005")?.decisionAt, 111,
                   "a stamped decision keeps the sidecar's stamp")
        checkEqual(try decisionRow(store, session, "DSCF0005")?.rotationAt, 222,
                   "a stamped rotation keeps the sidecar's stamp")

        _ = try store.applyChanges(sessionID: session, changes: [
            SessionChange(stem: "DSCF0005", field: .decision, value: .decision(.reject), at: 110),
        ], now: t0)
        checkEqual(try decisionRow(store, session, "DSCF0005")?.decision, .keep,
                   "an older edit loses to the imported stamp")
        _ = try store.applyChanges(sessionID: session, changes: [
            SessionChange(stem: "DSCF0005", field: .decision, value: .decision(.reject), at: 112),
        ], now: t0)
        checkEqual(try decisionRow(store, session, "DSCF0005")?.decision, .reject,
                   "a newer edit beats the imported stamp")
    }

    // MARK: a future stamp is clamped like any other writer's

    do {
        let root = try sidecarRoot("future-stamp")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-05-06")
        try touch(folder.appendingPathComponent("DSCF0006.JPG"))
        let future = t0 + 10 * 24 * 60 * 60 * 1000
        try writeSidecar(folder, """
            {"version":1,"decisions":{"DSCF0006":"keep"},
             "stamps":{"DSCF0006":{"decision":\(future)}}}
            """)
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-05-06", now: t0)
        let stored = try decisionRow(store, opened.session.id, "DSCF0006")
        checkEqual(stored?.decision, .keep, "the future-stamped value is still imported")
        checkEqual(stored?.decisionAt, t0 + LibraryStore.importedStampTolerance,
                   "a future stamp is clamped to now + 60 s")
    }

    // MARK: one unusable value is dropped, the rest of the folder is imported

    do {
        let root = try sidecarRoot("bad-crop")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-06-07")
        try touch(folder.appendingPathComponent("DSCF0007.JPG"))
        try writeSidecar(folder, """
            {"version":1,"decisions":{"DSCF0007":"keep"},
             "crops":{"DSCF0007":{"x":0.9,"y":0.9,"w":0.9,"h":0.9}},
             "rotations":{"DSCF0007":-1}}
            """)
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let opened = try store.openInboxFolder("2026-06-07", now: t0)
        checkEqual(opened.outcome, .imported, "a folder whose crop is unusable still imports")
        let row = try decisionRow(store, opened.session.id, "DSCF0007")
        checkEqual(row?.crop, nil, "the crop outside the frame is dropped")
        checkEqual(row?.decision, .keep, "the decision beside it is imported")
        checkEqual(row?.rotation, 3, "a negative quarter turn reads as three turns")
    }

    // MARK: a folder name that is not a plain date is undated

    do {
        let root = try sidecarRoot("undated")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-07-08_sunset")
        try touch(folder.appendingPathComponent("DSCF0008.JPG"))
        let store = try LibraryStore(root: root)
        defer { store.close() }
        let opened = try store.openInboxFolder("2026-07-08_sunset", now: t0)
        checkEqual(opened.session.date, "undated", "a non-date folder name is undated")
        checkEqual(opened.session.folderName, "2026-07-08_sunset", "the folder name is kept")
    }

    // MARK: a missing folder, or a name that escapes the inbox, is refused

    do {
        let root = try sidecarRoot("refused")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        defer { store.close() }

        var missing = false
        do { _ = try store.openInboxFolder("2026-08-09", now: t0) } catch { missing = true }
        check(missing, "a folder that does not exist is refused")
        for name in ["", ".", "..", "../escape", "a/b", ".hidden"] {
            var refused = false
            do { _ = try store.openInboxFolder(name, now: t0) } catch { refused = true }
            check(refused, "the folder name \(name.debugDescription) is refused")
        }
        checkEqual(try store.sessions().count, 0, "a refused open creates no session")
        check(!FileManager.default.fileExists(atPath: inboxFolder(root, "../escape").path),
              "nothing was created outside the inbox")
    }

    // MARK: a failure inside the import leaves no half session

    do {
        let root = try sidecarRoot("atomic")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-09-10")
        try touch(folder.appendingPathComponent("DSCF0009.JPG"))
        let sidecar = try writeSidecar(folder, """
            {"version":1,"decisions":{"DSCF0009":"keep","ZZBOOM":"reject"}}
            """)
        let before = try Data(contentsOf: sidecar)
        let store = try LibraryStore(root: root)
        defer { store.close() }

        // A trigger aborts the second decision insert, i.e. after a row landed.
        let db = try SQLiteDatabase(path: store.databasePath)
        do {
            try db.execute("""
                CREATE TRIGGER import_boom BEFORE INSERT ON decisions
                WHEN NEW.stem = 'ZZBOOM' BEGIN SELECT RAISE(ABORT, 'injected'); END
                """)
            var threw = false
            do { _ = try store.openInboxFolder("2026-09-10", now: t0) } catch { threw = true }
            check(threw, "a failure inside the import is reported")
            checkEqual(try store.sessions().count, 0, "the failed import left no session")
            checkEqual(try Data(contentsOf: sidecar), before, "the sidecar is untouched")
            try db.execute("DROP TRIGGER import_boom")
        }
        db.close()

        let opened = try store.openInboxFolder("2026-09-10", now: t0)
        checkEqual(opened.outcome, .imported, "the retry imports the whole folder")
        checkEqual(try store.decisions(sessionID: opened.session.id).count, 2,
                   "the retry imported every stem")
        checkEqual(opened.session.rev, 1, "the import is part of creation, not a change on top")
    }

    // MARK: two connections opening the same folder import it once

    do {
        let root = try sidecarRoot("concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-10-11")
        try touch(folder.appendingPathComponent("DSCF0010.JPG"))
        try writeSidecar(folder, """
            {"version":1,"decisions":{"DSCF0010":"keep"},"rotations":{"DSCF0010":2}}
            """)
        let first = ImportStore(try LibraryStore(root: root))
        let second = ImportStore(try LibraryStore(root: root))
        defer { first.store.close() }
        defer { second.store.close() }

        let start = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let results = LockedBox<[String]>([])
        let errors = LockedBox<[String]>([])

        Thread.detachNewThread {
            start.wait()
            do {
                let opened = try first.store.openInboxFolder("2026-10-11", now: t0)
                results.update { $0.append(opened.outcome.rawValue) }
            } catch {
                errors.update { $0.append("first: \(error)") }
            }
            finished.signal()
        }
        start.signal()
        do {
            let opened = try second.store.openInboxFolder("2026-10-11", now: t0)
            results.update { $0.append(opened.outcome.rawValue) }
        } catch {
            errors.update { $0.append("second: \(error)") }
        }
        finished.wait()

        checkEqual(errors.snapshot(), [], "both connections opened the folder without an error")
        let outcomes = results.snapshot().sorted()
        checkEqual(outcomes, ["imported", "tracked"],
                   "one connection imported, the other found the session")
        let sessions = try second.store.sessions()
        checkEqual(sessions.count, 1, "the race produced exactly one session")
        checkEqual(try second.store.decisions(sessionID: sessions[0].id).count, 1,
                   "the decisions were imported exactly once")
        checkEqual(sessions[0].rev, 1, "the second connection did not bump rev")
    }

    // MARK: a folder that reappears after Finalize is a new session

    do {
        let root = try sidecarRoot("refinalize")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-11-12")
        try touch(folder.appendingPathComponent("DSCF0011.JPG"))
        try writeSidecar(folder, """
            {"version":1,"decisions":{"DSCF0011":"keep"}}
            """)
        let store = try LibraryStore(root: root)
        defer { store.close() }

        let first = try store.openInboxFolder("2026-11-12", now: t0)
        try store.beginFinalize(sessionID: first.session.id)
        try store.finalize(sessionID: first.session.id, immich: [], now: t0 + 1)
        checkEqual(try store.session(id: first.session.id)?.status, .finalized,
                   "the first session is finalized")

        // Finalize empties the folder; a re-imported card brings it back.
        try FileManager.default.removeItem(at: folder)
        try touch(folder.appendingPathComponent("DSCF0012.JPG"))
        try writeSidecar(folder, """
            {"version":1,"decisions":{"DSCF0012":"reject"}}
            """)

        let second = try store.openInboxFolder("2026-11-12", now: t0 + 2)
        checkEqual(second.outcome, .created, "the reappeared folder gets a new, empty session")
        check(second.session.id != first.session.id, "the new session has its own id")
        checkEqual(try store.sessions().count, 2, "both sessions are kept")
        // Finalize commits before it deletes the folder, so a sidecar in a
        // folder a finalized session owned may be that session's leftover.
        checkEqual(try decisionRow(store, second.session.id, "DSCF0012"), nil,
                   "a once-finalized folder's sidecar is not imported again")

        // One live owner per folder, however the session is created.
        var duplicate = false
        do {
            try store.createSession(id: "other", date: "2026-11-12", folderName: "2026-11-12")
        } catch { duplicate = true }
        check(duplicate, "a second open session for the same folder is refused")
    }

    // MARK: a stamped clear survives the import

    do {
        let root = try sidecarRoot("stamped-clear")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = inboxFolder(root, "2026-11-13")
        try touch(folder.appendingPathComponent("DSCF0013.JPG"))
        try writeSidecar(folder, """
            {"version":1,"stamps":{"DSCF0013":{"crop":200}}}
            """)
        let store = try LibraryStore(root: root)
        defer { store.close() }
        let opened = try store.openInboxFolder("2026-11-13", now: t0)
        checkEqual(try decisionRow(store, opened.session.id, "DSCF0013")?.cropAt, 200,
                   "the clear's stamp is imported")
        try store.applyChanges(sessionID: opened.session.id, changes: [
            SessionChange(stem: "DSCF0013", field: .crop,
                          value: .crop(CropRect(x: 0, y: 0, w: 0.5, h: 0.5)), at: 100),
        ], now: t0)
        checkEqual(try decisionRow(store, opened.session.id, "DSCF0013")?.crop, nil,
                   "an older crop cannot resurrect over the stamped clear")
    }
}
