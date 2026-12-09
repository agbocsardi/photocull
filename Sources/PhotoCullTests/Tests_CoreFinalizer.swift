import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import PhotoCullCore
import PhotoCullHost
import PhotoCullServer

// Covers the finalize route on the unified store (docs/ARCHITECTURE.md §2.4):
// the request claims the session in SQLite before any file moves, the store's
// decisions/rotation/crop/tilt (not a stale sidecar's) are what Finalize acts
// on, success commits `finalized`, a refusal that moved nothing returns the
// session to `open`, and an undecided photo is counted from the store.
//
// Every root is a throwaway directory under the harness temp root: nothing here
// names a real library path, and nothing outside /tmp is written.

/// One async test block on its own thread, like the culling-API suite: `check`
/// calls inside it run while this thread is parked.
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
    if case .failure(let error)? = outcome.snapshot() {
        check(false, "\(label) threw: \(error)")
    }
}

/// A temp library root with the folders a `PCConfig` points at.
private func tempLibrary(_ tag: String) throws -> (root: URL, cfg: PCConfig) {
    let root = try makeTempDir("finalize-\(tag)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("inbox"),
                                            withIntermediateDirectories: true)
    let cfg = PCConfig(paths: PathsConfig(inbox: root.appendingPathComponent("inbox").path,
                                          archive: root.appendingPathComponent("archive").path,
                                          dump: root.appendingPathComponent("dump").path),
                       files: PCConfig.defaultConfig().files)
    return (root, cfg)
}

private func sessionFolder(_ root: URL, _ folder: String) -> URL {
    root.appendingPathComponent("inbox").appendingPathComponent(folder)
}

private func sessionFile(_ root: URL, _ folder: String, _ name: String) -> URL {
    sessionFolder(root, folder).appendingPathComponent(name)
}

private func writeFile(_ url: URL, _ bytes: Data) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try bytes.write(to: url)
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

private func archived(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("archive").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func trashed(_ root: URL, _ folder: String, _ name: String) -> URL {
    root.appendingPathComponent("trash").appendingPathComponent(folder)
        .appendingPathComponent(name)
}

private func status(_ root: URL, _ id: String) throws -> LibrarySessionStatus? {
    let store = try LibraryStore(root: root)
    defer { store.close() }
    return try store.session(id: id)?.status
}

func suiteCoreFinalizer() throws {
    // MARK: - the store's decisions decide what moves, not a stale sidecar

    asyncBlock("store-decides") {
        let (root, cfg) = try tempLibrary("store-decides")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-01-02", "DSCF0001.JPG"), Data(repeating: 0x41, count: 8))
        try writeFile(sessionFile(root, "2026-01-02", "DSCF0002.JPG"), Data(repeating: 0x42, count: 8))
        // The legacy sidecar says the exact opposite of the store: the phone's
        // decisions only ever reached state.db, so the store must win.
        try writeFile(sessionFile(root, "2026-01-02", Session.fileName), Data("""
            {"version":1,"decisions":{"DSCF0001":"reject","DSCF0002":"keep"}}
            """.utf8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0001", value: .decision(.keep), at: at),
            SessionChange(stem: "DSCF0002", value: .decision(.reject), at: at),
        ])

        let summary = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
        checkEqual(summary.id, id, "the summary echoes the id it was asked for")
        checkEqual(summary.status, "finalized", "a successful finalize reports finalized")
        checkEqual(summary.total, 2, "both photos count")
        checkEqual(summary.keep, 1, "the store's keeper counts as keep")
        checkEqual(summary.reject, 1, "the store's reject counts as reject")
        checkEqual(summary.undecided, 0, "a finalize leaves nothing undecided")
        check(exists(archived(root, "2026-01-02", "DSCF0001.JPG")),
              "the store's keeper is archived")
        check(!exists(archived(root, "2026-01-02", "DSCF0002.JPG")),
              "the store's reject is not archived")
        check(exists(trashed(root, "2026-01-02", "DSCF0002.JPG")),
              "the store's reject is trashed")
        check(!exists(sessionFolder(root, "2026-01-02")), "the emptied session folder is gone")

        checkEqual(try status(root, id), .finalized, "the store row is finalized")
        let store = try LibraryStore(root: root)
        let finalizedAt = try store.session(id: id)?.finalizedAt
        store.close()
        check(finalizedAt != nil, "finalized_at is recorded")

        // Every route agrees afterwards: not listed, and changes are 410.
        check(!(try await backend.listSessions()).contains { $0.id == id },
              "a finalized session leaves the list")
        do {
            _ = try await backend.sessionDetail(id: id)
            check(false, "a finalized session has no detail to serve")
        } catch let error as CullBackendError {
            if case .gone = error { check(true, "a finalized session's detail is 410") }
            else { check(false, "a finalized session's detail is 410 (got \(error))") }
        }
        do {
            _ = try await backend.applyChanges(id: id, changes: [
                SessionChange(stem: "DSCF0001", value: .decision(.reject), at: at + 1_000),
            ])
            check(false, "a finalized session refuses changes")
        } catch let error as CullBackendError {
            if case .gone = error { check(true, "a finalized session is 410") }
            else { check(false, "a finalized session is 410 (got \(error))") }
        }
    }

    // MARK: - a reviewed revision is checked in the claim

    asyncBlock("expected-rev") {
        let (root, cfg) = try tempLibrary("expected-rev")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-01-03", "DSCF0005.JPG"), Data(repeating: 0x45, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        let reviewed = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0005", value: .decision(.keep), at: at),
        ]).rev
        // Another writer (the phone) after the review.
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0005", value: .decision(.reject), at: at + 1),
        ])
        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id, expectedRev: reviewed)
            check(false, "a finalize for a stale reviewed rev is refused")
        } catch let error as CullBackendError {
            if case .conflict = error { check(true, "a stale reviewed rev is a 409") }
            else { check(false, "a stale reviewed rev is a 409 (got \(error))") }
        }
        checkEqual(try status(root, id), .open, "the refused session stays open")
        check(exists(sessionFile(root, "2026-01-03", "DSCF0005.JPG")), "nothing moved")
        let current = try await backend.sessionDetail(id: id).rev
        let summary = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id, expectedRev: current)
        checkEqual(summary.status, "finalized", "the current reviewed rev finalizes")
        check(exists(trashed(root, "2026-01-03", "DSCF0005.JPG")), "the phone's later reject is what moved")
    }

    // MARK: - an undecided photo is counted from the store

    asyncBlock("undecided-from-store") {
        let (root, cfg) = try tempLibrary("undecided")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-01-04", "DSCF0010.JPG"), Data(repeating: 0x43, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        // A later writer leaves a decided sidecar behind. The store never
        // learned that decision, so it is still undecided there — and the
        // refusal must follow the store, not the file.
        try writeFile(sessionFile(root, "2026-01-04", Session.fileName), Data("""
            {"version":1,"decisions":{"DSCF0010":"keep"}}
            """.utf8))

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "an undecided session is refused")
        } catch let error as CullBackendError {
            if case .conflict(let message) = error {
                check(message.contains("undecided"), "the refusal counts the store's undecided photo")
            } else {
                check(false, "an undecided session is a 409 conflict (got \(error))")
            }
        }
        checkEqual(try status(root, id), .open, "a refused finalize returns the session to open")
        check(exists(sessionFile(root, "2026-01-04", "DSCF0010.JPG")), "nothing moved")
        check(!exists(archived(root, "2026-01-04", "DSCF0010.JPG")), "nothing was archived")
        check(!exists(trashed(root, "2026-01-04", "DSCF0010.JPG")), "nothing was trashed")
        checkEqual(try await backend.sessionDetail(id: id).status, "open",
                   "the detail reports the reopened session")
    }

    // MARK: - a v2 upload must finish arriving before it can be finalized

    asyncBlock("v2-still-arriving") {
        let (root, cfg) = try tempLibrary("v2-arriving")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-03-01"
        let jpgBytes = Data(repeating: 0x60, count: 32)
        let rawBytes = Data(repeating: 0x61, count: 64)
        let jpgMTime: Int64 = 1_770_000_000_123_456_789
        let rawMTime: Int64 = 1_770_000_000_987_654_321
        // A v2 declaration: both files are on their way, and the store records
        // them `missing` until each one lands.
        let declared = UploadManifest(id: "shoot-arriving", date: date, photos: [
            UploadPhoto(stem: "DSCF0200",
                        jpg: UploadFile(name: "DSCF0200.JPG", size: Int64(jpgBytes.count),
                                        sha256: SyncHash.hex(jpgBytes), mtimeNS: jpgMTime),
                        raw: UploadFile(name: "DSCF0200.RAF", size: Int64(rawBytes.count),
                                        sha256: SyncHash.hex(rawBytes), mtimeNS: rawMTime)),
        ])
        let id = declared.id
        do {
            let store = try LibraryStore(root: root)
            _ = try LibraryUploads.declare(declared, in: store, config: cfg)
            let writer = try LibraryUploads.beginWrite(sessionID: id, name: "DSCF0200.JPG",
                                                       offset: 0, in: store)
            try writer.write(jpgBytes)
            checkEqual(try writer.finish().state, .complete,
                       "the JPG lands while the RAW is still on its way")
            store.close()
        }

        // A preview is enough to cull with: the photo can be decided while its
        // declared RAW is still missing.
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0200", value: .decision(.keep), at: at),
        ])

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "a session whose declared RAW is still arriving is refused")
        } catch let error as CullBackendError {
            if case .conflict(let message) = error {
                check(message.contains("1 file(s) still arriving"),
                      "the refusal counts the file that has not landed")
            } else {
                check(false, "a still-arriving upload is a 409 conflict (got \(error))")
            }
        }
        checkEqual(try status(root, id), .open, "the refusal reopens the session")
        check(exists(sessionFile(root, id, "DSCF0200.JPG")), "the landed JPG stays in the inbox")
        check(!exists(archived(root, id, "DSCF0200.JPG")), "nothing was archived")
        check(!exists(trashed(root, id, "DSCF0200.JPG")), "nothing was trashed")

        // Uploads are accepted again once the refusal reopened the session, and
        // the archive takes both files as soon as the last one has landed.
        do {
            let store = try LibraryStore(root: root)
            let writer = try LibraryUploads.beginWrite(sessionID: id, name: "DSCF0200.RAF",
                                                       offset: 0, in: store)
            try writer.write(rawBytes)
            checkEqual(try writer.finish().state, .complete, "the RAW lands on the retry")
            store.close()
        }
        let summary = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
        checkEqual(summary.status, "finalized", "the finished upload finalizes")
        checkEqual(summary.total, 1, "one photo moved")
        checkEqual(summary.keep, 1, "the keeper counts as keep")
        check(exists(archived(root, id, "DSCF0200.JPG")), "the keeper's JPG reached the archive")
        check(exists(archived(root, id, "DSCF0200.RAF")), "and so did its RAW")
        checkEqual(try status(root, id), .finalized, "the store row is finalized")
    }

    // MARK: - a rejected photo's RAW is not waited for

    asyncBlock("v2-rejected-raw") {
        let (root, cfg) = try tempLibrary("v2-rejected-raw")
        defer { try? FileManager.default.removeItem(at: root) }
        let jpgBytes = Data(repeating: 0x62, count: 32)
        let rawBytes = Data(repeating: 0x63, count: 64)
        let declared = UploadManifest(id: "shoot-rejected", date: "2026-03-02", photos: [
            UploadPhoto(stem: "DSCF0210",
                        jpg: UploadFile(name: "DSCF0210.JPG", size: Int64(jpgBytes.count),
                                        sha256: SyncHash.hex(jpgBytes), mtimeNS: 1_770_000_000_000_000_000),
                        raw: UploadFile(name: "DSCF0210.RAF", size: Int64(rawBytes.count),
                                        sha256: SyncHash.hex(rawBytes), mtimeNS: 1_770_000_000_000_000_000)),
        ])
        do {
            let store = try LibraryStore(root: root)
            _ = try LibraryUploads.declare(declared, in: store, config: cfg)
            let writer = try LibraryUploads.beginWrite(sessionID: declared.id, name: "DSCF0210.JPG",
                                                       offset: 0, in: store)
            try writer.write(jpgBytes)
            _ = try writer.finish()
            store.close()
        }
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        _ = try await backend.applyChanges(id: declared.id, changes: [
            SessionChange(stem: "DSCF0210", value: .decision(.reject), at: LibraryStore.nowMilliseconds()),
        ])
        let summary = try await CoreFinalizer(cfg: cfg).finalize(sessionID: declared.id)
        checkEqual(summary.status, "finalized", "a reject whose RAW was never sent still finalizes")
        check(exists(trashed(root, declared.id, "DSCF0210.JPG")), "the rejected JPG is trashed")
    }

    // MARK: - the sidecar is the store's state, and a refusal reopens

    asyncBlock("sidecar-from-store") {
        let (root, cfg) = try tempLibrary("sidecar")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-01-05"
        try writeFile(sessionFile(root, date, "DSCF0020.JPG"), Data(repeating: 0x44, count: 8))
        try writeFile(sessionFile(root, date, "DSCF0020.RAF"), Data(repeating: 0x45, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        let crop = PhotoCullServer.CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.6)
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0020", value: .decision(.keep), at: at),
            SessionChange(stem: "DSCF0020", value: .rotation(1), at: at),
            SessionChange(stem: "DSCF0020", value: .crop(crop), at: at),
            SessionChange(stem: "DSCF0020", value: .tilt(-2.5), at: at),
        ])
        // A taken archive destination is refused in the planning phase: after the
        // sidecar is written from the store, before any photo moves.
        try writeFile(archived(root, date, "DSCF0020.JPG"), Data(repeating: 0x00, count: 4))

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "a taken archive name is refused")
        } catch let error as CullBackendError {
            if case .conflict(let message) = error {
                check(message.contains("already exists"), "the collision is a 409 conflict")
            } else {
                check(false, "a collision is a 409 conflict (got \(error))")
            }
        }
        checkEqual(try status(root, id), .open, "a refused finalize reopens the session")
        check(exists(sessionFile(root, date, "DSCF0020.JPG")), "the refused photo stays in the inbox")

        let sidecar = try Session.load(folder: sessionFolder(root, date))
        checkEqual(sidecar.get("DSCF0020"), .keep, "the sidecar carries the store's decision")
        checkEqual(sidecar.quarterTurns(for: "DSCF0020"), 1,
                   "the sidecar carries the store's rotation")
        checkEqual(sidecar.crop(for: "DSCF0020"), CropRect(x: 0.1, y: 0.2, w: 0.5, h: 0.6),
                   "the sidecar carries the store's crop")
        checkClose(sidecar.tilt(for: "DSCF0020"), -2.5, 0.001,
                   "the sidecar carries the store's tilt")
        checkEqual(sidecar.stamp("DSCF0020", .decision), at,
                   "the sidecar carries the store's decision stamp")
        checkEqual(sidecar.stamp("DSCF0020", .crop), at, "each field keeps its own stamp")
    }

    // MARK: - only an open session can be finalized

    asyncBlock("state-guard") {
        let (root, cfg) = try tempLibrary("state-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-01-06", "DSCF0030.JPG"), Data(repeating: 0x46, count: 8))
        try writeFile(sessionFile(root, "2026-01-07", "DSCF0031.JPG"), Data(repeating: 0x47, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let sessions = try await backend.listSessions()
        let finalizingID = sessions.first { $0.date == "2026-01-06" }!.id
        let recoveringID = sessions.first { $0.date == "2026-01-07" }!.id
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: finalizingID)
        try store.markRecovering(sessionID: recoveringID)
        store.close()
        // Its interrupted moves are not repaired yet: the recovery record is
        // still there, so the route must not resume it.
        try writeFile(sessionFile(root, "2026-01-07", ServerFinalize.recoveryRecordName),
                      Data("{\"invocation\":\"x\"}".utf8))

        let finalizer = CoreFinalizer(cfg: cfg)
        do {
            _ = try await finalizer.finalize(sessionID: finalizingID)
            check(false, "a finalizing session cannot be finalized again")
        } catch let error as CullBackendError {
            if case .locked = error { check(true, "finalizing is 409") }
            else { check(false, "finalizing is 409 (got \(error))") }
        }
        do {
            _ = try await finalizer.finalize(sessionID: recoveringID)
            check(false, "an unrepaired recovering session cannot be finalized")
        } catch let error as CullBackendError {
            if case .conflict(let message) = error {
                check(message.contains("recovering"), "recovering is a 409 that says it is recovering")
            } else {
                check(false, "recovering is a 409 conflict (got \(error))")
            }
        }
        checkEqual(try status(root, finalizingID), .finalizing,
                   "a refused claim leaves the state it found")
        checkEqual(try status(root, recoveringID), .recovering,
                   "a refused claim leaves recovering alone")

        do {
            _ = try await finalizer.finalize(sessionID: "no-such-session")
            check(false, "an unknown id is 404")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "an unknown id is 404") }
            else { check(false, "an unknown id is 404 (got \(error))") }
        }

        // A folder removed in Finder is not finalizable: the claim is not spent
        // on a session that cannot move, and the state it found is left alone.
        try FileManager.default.removeItem(at: sessionFolder(root, "2026-01-06"))
        do {
            _ = try await finalizer.finalize(sessionID: finalizingID)
            check(false, "a session without its folder is 404")
        } catch let error as CullBackendError {
            if case .notFound = error { check(true, "a missing folder is 404") }
            else { check(false, "a missing folder is 404 (got \(error))") }
        }
        checkEqual(try status(root, finalizingID), .finalizing,
                   "a session that cannot move keeps the state it had")
    }

    // MARK: - only a failure that may have moved files needs recovery

    do {
        let (root, cfg) = try tempLibrary("interrupted")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-01-08", "DSCF0040.JPG"), Data(repeating: 0x48, count: 8))
        check(!ServerFinalize.interrupted(cfg: cfg, date: "2026-01-08"),
              "a clean session folder is not interrupted")
        try writeFile(sessionFile(root, "2026-01-08", ".photocull-recovery.json"),
                      Data("{\"invocation\":\"x\"}".utf8))
        check(ServerFinalize.interrupted(cfg: cfg, date: "2026-01-08"),
              "a recovery record means files may have moved")
        try FileManager.default.removeItem(at: sessionFile(root, "2026-01-08", ".photocull-recovery.json"))
        try FileManager.default.createDirectory(
            at: sessionFolder(root, "2026-01-08").appendingPathComponent(".photocull-claims-abc"),
            withIntermediateDirectories: true)
        check(ServerFinalize.interrupted(cfg: cfg, date: "2026-01-08"),
              "a claims folder means files may have moved")
        check(ServerFinalize.interrupted(cfg: cfg, date: "2026-01-09"),
              "a missing folder after a failure counts as interrupted")
    }

    // MARK: - the sidecar and the store are merged per field, both ways

    asyncBlock("sidecar-newer") {
        let (root, cfg) = try tempLibrary("sidecar-newer")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-01"
        try writeFile(sessionFile(root, date, "DSCF0100.JPG"), Data(repeating: 0x51, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0100", value: .decision(.keep), at: at),
        ])
        // The Mac still writes the sidecar: its later reject must not be
        // overwritten by the older store state.
        let mac = Session(version: 1, decisions: [:], lastIndex: 0, crops: [:])
        mac.set("DSCF0100", .reject, at: at + 1_000)
        try mac.save(folder: sessionFolder(root, date))
        // A taken trash name refuses the finalize before any move (the merged
        // decision is `reject`, so the trash is its destination).
        try writeFile(trashed(root, date, "DSCF0100.JPG"), Data(repeating: 0x00, count: 4))

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "a taken archive name is refused")
        } catch let error as CullBackendError {
            if case .conflict(let message) = error {
                check(message.contains("already exists"), "the collision is refused before moving")
            } else {
                check(false, "a collision is a 409 conflict (got \(error))")
            }
        }
        checkEqual(try status(root, id), .open, "a refused finalize reopens the session")

        // Nothing is lost in either direction: the Mac's newer reject reached the
        // store with its own stamp, and the sidecar still holds it.
        let store = try LibraryStore(root: root)
        let decision = try store.decisions(sessionID: id).first { $0.stem == "DSCF0100" }
        store.close()
        checkEqual(decision?.decision, .reject, "the sidecar's newer reject was merged into the store")
        checkEqual(decision?.decisionAt, at + 1_000, "and kept the Mac's own stamp")
        let sidecar = try Session.load(folder: sessionFolder(root, date))
        checkEqual(sidecar.get("DSCF0100"), .reject, "the sidecar still carries the Mac's reject")
        checkEqual(sidecar.stamp("DSCF0100", .decision), at + 1_000,
                   "… with the stamp the Mac gave it")

        // With the collision gone, the merged decision is what moves.
        try FileManager.default.removeItem(at: trashed(root, date, "DSCF0100.JPG"))
        let summary = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
        checkEqual(summary.reject, 1, "the Mac's merged reject is what Finalize moves")
        checkEqual(summary.keep, 0, "… and the phone's older keep is not")
        check(exists(trashed(root, date, "DSCF0100.JPG")), "the merged reject is trashed")
        check(!exists(archived(root, date, "DSCF0100.JPG")), "it is not archived")
    }

    asyncBlock("sidecar-merge-both-ways") {
        let (root, cfg) = try tempLibrary("sidecar-merge")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-02"
        try writeFile(sessionFile(root, date, "DSCF0110.JPG"), Data(repeating: 0x52, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0110", value: .decision(.keep), at: at),
            SessionChange(stem: "DSCF0110", value: .rotation(1), at: at),
            SessionChange(stem: "DSCF0110", value: .tilt(1), at: at),
        ])
        // One mixed sidecar: a rotation the Mac made later (wins), a decision and
        // a tilt it wrote earlier (lose), and the Go app's cursor.
        let mac = Session(version: 1, decisions: [:], lastIndex: 7, crops: [:])
        mac.set("DSCF0110", .reject, at: at - 500)
        mac.setQuarter("DSCF0110", 2, at: at + 500)
        mac.setTilt("DSCF0110", -1.5, at: at - 500)
        try mac.save(folder: sessionFolder(root, date))
        try writeFile(archived(root, date, "DSCF0110.JPG"), Data(repeating: 0x00, count: 4))

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "the taken archive name is refused")
        } catch let error as CullBackendError {
            if case .conflict = error { check(true, "the collision is a 409 conflict") }
            else { check(false, "a collision is a 409 conflict (got \(error))") }
        }
        checkEqual(try status(root, id), .open, "the refusal reopens the session")

        let store = try LibraryStore(root: root)
        let decision = try store.decisions(sessionID: id).first { $0.stem == "DSCF0110" }
        store.close()
        checkEqual(decision?.decision, .keep, "the store's newer decision is not regressed")
        checkEqual(decision?.decisionAt, at, "… and keeps its stamp")
        checkEqual(decision?.rotation, 2, "the sidecar's newer rotation was pushed into the store")
        checkEqual(decision?.rotationAt, at + 500, "… with the Mac's stamp")
        checkClose(decision?.tilt ?? 0, 1.0, 0.001, "the sidecar's older tilt does not win in the store")

        let sidecar = try Session.load(folder: sessionFolder(root, date))
        checkEqual(sidecar.get("DSCF0110"), .keep, "the sidecar takes the store's newer decision")
        checkEqual(sidecar.stamp("DSCF0110", .decision), at, "… with the store's stamp")
        checkEqual(sidecar.quarterTurns(for: "DSCF0110"), 2, "… and keeps the Mac's newer rotation")
        checkEqual(sidecar.stamp("DSCF0110", .rotation), at + 500, "… with its stamp")
        checkClose(sidecar.tilt(for: "DSCF0110"), 1.0, 0.001, "the older sidecar tilt is replaced")
        checkEqual(sidecar.stamp("DSCF0110", .tilt), at, "no stamp is lowered to make that happen")
        checkEqual(sidecar.lastIndex, 7, "the sidecar's own cursor survives the merge")
    }

    // MARK: - a finalize left `finalizing` is settled at startup

    asyncBlock("startup-recovery") {
        let (root, cfg) = try tempLibrary("startup-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-02-03", "DSCF0150.JPG"), Data(repeating: 0x53, count: 8))
        try writeFile(sessionFile(root, "2026-02-04", "DSCF0151.JPG"), Data(repeating: 0x54, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        var ids: [String: String] = [:]
        for summary in try await backend.listSessions() { ids[summary.date] = summary.id }
        guard let interruptedID = ids["2026-02-03"], let cleanID = ids["2026-02-04"] else {
            check(false, "both sessions were opened")
            return
        }
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: interruptedID)
        try store.beginFinalize(sessionID: cleanID)
        store.close()
        check(!(try await backend.listSessions()).contains { $0.id == interruptedID },
              "a finalizing session is hidden from the list")
        try writeFile(sessionFile(root, "2026-02-03", ServerFinalize.recoveryRecordName),
                      Data("{\"invocation\":\"x\"}".utf8))

        let outcome = LibraryCullBackend.recoverInterruptedFinalizes(cfg: cfg)
        checkEqual(outcome.recovering, [interruptedID], "the finalize that may have moved files is held")
        checkEqual(outcome.reopened, [cleanID], "the finalize that moved nothing is reopened")
        checkEqual(try status(root, interruptedID), .recovering, "… as recovering")
        checkEqual(try status(root, cleanID), .open, "… and as open")
        check((try await backend.listSessions()).contains { $0.id == interruptedID },
              "a recovering session is listed again instead of staying hidden")
        check((try await backend.listSessions()).contains { $0.id == cleanID },
              "a reopened session is listed again")

        let again = LibraryCullBackend.recoverInterruptedFinalizes(cfg: cfg)
        check(again.recovering.isEmpty && again.reopened.isEmpty,
              "a second startup pass changes nothing")
    }

    // MARK: - a recovering session resumes once its repair is done

    asyncBlock("recovering-resumes") {
        let (root, cfg) = try tempLibrary("recovering-resumes")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-05"
        try writeFile(sessionFile(root, date, "DSCF0160.JPG"), Data(repeating: 0x55, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0160", value: .decision(.keep), at: at),
        ])
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: id)
        try store.markRecovering(sessionID: id)
        store.close()
        check(!ServerFinalize.interrupted(cfg: cfg, date: date),
              "the folder has no recovery record or claims left")

        let summary = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
        checkEqual(summary.status, "finalized", "a repaired recovering session resumes and finalizes")
        checkEqual(summary.keep, 1, "its keeper is what moved")
        checkEqual(try status(root, id), .finalized, "and the store row is finalized")
        check(exists(archived(root, date, "DSCF0160.JPG")), "the keeper is archived")
    }

    asyncBlock("recovering-unrepaired") {
        let (root, cfg) = try tempLibrary("recovering-unrepaired")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-06"
        try writeFile(sessionFile(root, date, "DSCF0170.JPG"), Data(repeating: 0x56, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0170", value: .decision(.keep), at: at),
        ])
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: id)
        try store.markRecovering(sessionID: id)
        store.close()
        try writeFile(sessionFile(root, date, ServerFinalize.recoveryRecordName),
                      Data("{\"invocation\":\"x\"}".utf8))

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "Finalize does not resume an interrupted run by itself")
        } catch let error as CullBackendError {
            if case .conflict(let message) = error {
                check(message.contains("recovering"), "the 409 says the session is recovering")
                check(message.contains(ServerFinalize.recoveryRecordName),
                      "the 409 names the recovery record to inspect")
                check(message.contains("finalize again"), "the 409 says how to retry")
            } else {
                check(false, "an unrepaired recovering session is a 409 conflict (got \(error))")
            }
        }
        checkEqual(try status(root, id), .recovering, "the session is left recovering, not guessed")
        check(exists(sessionFile(root, date, "DSCF0170.JPG")), "nothing moved")
        check(!exists(archived(root, date, "DSCF0170.JPG")), "nothing was archived")
    }

    // MARK: - only a failure after the moves may have started needs recovery

    asyncBlock("nothing-moved-reopens") {
        let (root, cfg) = try tempLibrary("nothing-moved")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-07"
        try writeFile(sessionFile(root, date, "DSCF0180.JPG"), Data(repeating: 0x57, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0180", value: .decision(.keep), at: at),
        ])
        // The archive's day folder is a file: Finalize fails before it takes the
        // lock, so nothing moved and the session must be writable again.
        try writeFile(root.appendingPathComponent("archive").appendingPathComponent(date),
                      Data(repeating: 0x00, count: 4))

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "an unusable archive folder fails the finalize")
        } catch let error as CullBackendError {
            if case .failure = error { check(true, "the failure is a 500") }
            else { check(false, "the failure is a 500 (got \(error))") }
        }
        checkEqual(try status(root, id), .open, "a failure that moved nothing reopens the session")
        check(exists(sessionFile(root, date, "DSCF0180.JPG")), "the photo is still in the inbox")
    }

    asyncBlock("moves-may-have-started-recovers") {
        // Running as root an unwritable destination would still be written, so
        // the failure below could not be provoked.
        if geteuid() == 0 {
            check(true, "skipped: an unwritable archive does not stop root")
            return
        }
        let (root, cfg) = try tempLibrary("moved")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-08"
        try writeFile(sessionFile(root, date, "DSCF0190.JPG"), Data(repeating: 0x58, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0190", value: .decision(.keep), at: at),
        ])
        // An existing, unwritable archive day folder: the move itself fails,
        // after the lock and the last refusal check.
        let day = root.appendingPathComponent("archive").appendingPathComponent(date)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        guard chmod(day.path, 0o555) == 0 else {
            check(false, "could not make the archive day folder unwritable")
            return
        }

        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
            check(false, "the unwritable archive fails the finalize")
        } catch let error as CullBackendError {
            if case .failure = error { check(true, "the move failure is a 500") }
            else { check(false, "the move failure is a 500 (got \(error))") }
        }
        _ = chmod(day.path, 0o755)
        check(ServerFinalize.interrupted(cfg: cfg, date: date),
              "the failed move left its recovery record or claims")
        checkEqual(try status(root, id), .recovering,
                   "a failure after the moves may have started is held recovering")
    }

    // MARK: - a finalize running elsewhere is not settled at startup

    asyncBlock("startup-live") {
        let (root, cfg) = try tempLibrary("startup-live")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-02-05", "DSCF0160.JPG"), Data(repeating: 0x55, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: id)
        store.close()
        // Another process's Finalize holds the session folder lock for its run.
        // flock is per open file description, so a second open in this process
        // contends like another process would.
        let folder = sessionFolder(root, "2026-02-05")
        let held = open(folder.path, O_RDONLY | O_DIRECTORY)
        check(held >= 0, "the folder opens")
        check(flock(held, LOCK_EX | LOCK_NB) == 0, "the stand-in finalize takes the lock")
        let outcome = LibraryCullBackend.recoverInterruptedFinalizes(cfg: cfg)
        check(outcome.recovering.isEmpty && outcome.reopened.isEmpty,
              "a session whose folder is locked by a live finalize is left alone")
        checkEqual(try status(root, id), .finalizing, "it stays finalizing")
        _ = flock(held, LOCK_UN)
        close(held)
        let later = LibraryCullBackend.recoverInterruptedFinalizes(cfg: cfg)
        checkEqual(later.reopened, [id], "once the lock is free it is settled")
    }

    // MARK: - an unstamped legacy sidecar value survives the merge

    asyncBlock("legacy-crop") {
        let (root, cfg) = try tempLibrary("legacy-crop")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile(sessionFile(root, "2026-02-06", "DSCF0170.JPG"), Data(repeating: 0x56, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        let at = LibraryStore.nowMilliseconds()
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0170", value: .decision(.keep), at: at),
        ])
        // An older Mac build writes a crop with no stamp after the import.
        let sidecarURL = sessionFile(root, "2026-02-06", Session.fileName)
        let legacy = try Session.load(folder: sessionFolder(root, "2026-02-06"))
        legacy.setCrop("DSCF0170", CropRect(x: 0.1, y: 0.1, w: 0.5, h: 0.5), at: 0)
        try legacy.save(folder: sessionFolder(root, "2026-02-06"))
        check(exists(sidecarURL), "the legacy sidecar is on disk")

        // A collision makes Finalize refuse after the sidecar is written, so the
        // written sidecar can be inspected.
        try writeFile(trashed(root, "2026-02-06", "DSCF0170.JPG"), Data([1]))
        try writeFile(archived(root, "2026-02-06", "DSCF0170.JPG"), Data([1]))
        do {
            _ = try await CoreFinalizer(cfg: cfg).finalize(sessionID: id)
        } catch {}
        let written = try Session.load(folder: sessionFolder(root, "2026-02-06"))
        checkEqual(written.crop(for: "DSCF0170"), CropRect(x: 0.1, y: 0.1, w: 0.5, h: 0.5),
                   "the unstamped crop the store never saw is kept")
        checkEqual(written.get("DSCF0170"), .keep, "the store's stamped decision is written")
    }

    // MARK: - a Mac save after the merge read is not overwritten

    do {
        let (root, cfg) = try tempLibrary("sidecar-race")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = sessionFolder(root, "2026-02-07")
        try writeFile(sessionFile(root, "2026-02-07", "DSCF0180.JPG"), Data(repeating: 0x57, count: 8))
        // What a finalize built from an older read: the store's keep at 100.
        let built = Session(version: 1, decisions: [:], lastIndex: 0, crops: [:])
        built.set("DSCF0180", .keep, at: 100)
        // Meanwhile the Mac saved a newer reject at 200.
        let mac = Session(version: 1, decisions: [:], lastIndex: 3, crops: [:])
        mac.set("DSCF0180", .reject, at: 200)
        try mac.save(folder: folder)
        try ServerFinalize.writeSidecar(built, cfg: cfg, date: "2026-02-07")
        let onDisk = try Session.load(folder: folder)
        checkEqual(onDisk.get("DSCF0180"), .reject, "the Mac's newer reject is kept")
        checkEqual(onDisk.stamp("DSCF0180", .decision), 200, "with its stamp")
    }

    // MARK: - a resumed session's refusal goes back to recovering, rows kept

    asyncBlock("resumed-refusal") {
        let (root, cfg) = try tempLibrary("resumed-refusal")
        defer { try? FileManager.default.removeItem(at: root) }
        let date = "2026-02-08"
        try writeFile(sessionFile(root, date, "DSCF0190.JPG"), Data(repeating: 0x58, count: 8))
        let backend = LibraryCullBackend(cfg: cfg, hostName: "test-host")
        let id = try await backend.listSessions()[0].id
        _ = try await backend.applyChanges(id: id, changes: [
            SessionChange(stem: "DSCF0190", value: .decision(.keep), at: LibraryStore.nowMilliseconds()),
        ])
        let store = try LibraryStore(root: root)
        try store.beginFinalize(sessionID: id)
        // The interrupted run had already archived and staged another keeper.
        try store.stageImmichRows(sessionID: id, entries: [
            ImmichQueueEntry(stem: "DSCF0001", kind: .jpg, archivePath: "DSCF0001.JPG", captureMTime: 1),
        ])
        try store.markRecovering(sessionID: id)
        store.close()
        // The retry hits a collision before moving anything.
        try writeFile(archived(root, date, "DSCF0190.JPG"), Data([1]))
        do {
            _ = try await CoreFinalizer(cfg: cfg, immichConfigured: true).finalize(sessionID: id)
            check(false, "the collision refuses the retry")
        } catch {}
        checkEqual(try status(root, id), .recovering,
                   "a resumed session's refusal returns it to recovering, not open")
        let after = try LibraryStore(root: root)
        defer { after.close() }
        checkEqual(try after.immichQueue(sessionID: id).map(\.stem), ["DSCF0001"],
                   "the earlier run's staged row survives the refusal")
    }

    // MARK: - trash retention sweeps date folders and finalized sessions only

    asyncBlock("trash-retention") {
        let (root, cfg) = try tempLibrary("trash-retention")
        defer { try? FileManager.default.removeItem(at: root) }
        let trashRoot = root.appendingPathComponent("trash")

        func makeFolder(_ name: String, ageDays: Int) throws {
            let folder = trashRoot.appendingPathComponent(name)
            try writeFile(folder.appendingPathComponent("DSCF0001.JPG"), Data([1]))
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -Double(ageDays) * 86_400)],
                ofItemAtPath: folder.path)
        }

        // A library without `state.db` keeps expiring its legacy date folders
        // and is never given a database by the sweep.
        try makeFolder("2026-01-02", ageDays: 60)
        TrashRetention.sweep(cfg: cfg, days: 30)
        check(!exists(trashRoot.appendingPathComponent("2026-01-02")),
              "an old date folder is swept without a state.db")
        check(!exists(root.appendingPathComponent(".photocull/state.db")),
              "the sweep never creates state.db")

        try makeFolder("2026-01-03", ageDays: 60)
        try makeFolder("2026-01-04", ageDays: 3)
        let store = try LibraryStore(root: root)
        try store.createSession(id: "done-session", date: "2026-01-05",
                                folderName: "done-session")
        try store.beginFinalize(sessionID: "done-session")
        try store.finalize(sessionID: "done-session")
        try store.createSession(id: "open-session", date: "2026-01-06",
                                folderName: "open-session")
        store.close()
        try makeFolder("done-session", ageDays: 60)
        try makeFolder("open-session", ageDays: 60)
        try makeFolder("not-a-session", ageDays: 60)
        // A symlinked entry is never followed, whatever its name.
        let outside = try makeTempDir("trash-outside")
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: trashRoot.appendingPathComponent("2026-01-07"), withDestinationURL: outside)

        var logs: [String] = []
        TrashRetention.sweep(cfg: cfg, days: 30, log: { logs.append($0) })
        check(!exists(trashRoot.appendingPathComponent("2026-01-03")), "a date folder still sweeps")
        check(exists(trashRoot.appendingPathComponent("2026-01-04")), "a recent date folder stays")
        check(!exists(trashRoot.appendingPathComponent("done-session")),
              "a finalized session's old trash folder is swept")
        check(exists(trashRoot.appendingPathComponent("open-session")),
              "an open session's trash folder is kept")
        check(exists(trashRoot.appendingPathComponent("not-a-session")),
              "a name no session owns is never touched")
        check(exists(trashRoot.appendingPathComponent("2026-01-07")), "a symlinked entry is kept")
        check(exists(outside), "a symlink target outside the trash is never touched")
        check(logs.contains { $0.contains("done-session") }, "the sweep logs what it removed")

        // A finalized name reused by a newer session that is still recovering
        // (its rejects are what a repair needs), and a date name a live session
        // owns, are kept.
        let reuse = try LibraryStore(root: root)
        try reuse.createSession(id: "old-x", date: "2026-01-08", folderName: "reused")
        try reuse.beginFinalize(sessionID: "old-x")
        try reuse.finalize(sessionID: "old-x")
        try reuse.createSession(id: "new-x", date: "2026-01-09", folderName: "reused")
        try reuse.beginFinalize(sessionID: "new-x")
        try reuse.markRecovering(sessionID: "new-x")
        try reuse.createSession(id: "dated", date: "2026-01-10", folderName: "2026-01-10")
        reuse.close()
        try makeFolder("reused", ageDays: 60)
        try makeFolder("2026-01-10", ageDays: 60)
        // A WAL reader may create SQLite's -shm/-wal sidecars; what must not
        // change is the database itself (no migration, no write).
        let dbPath = root.appendingPathComponent(".photocull/state.db")
        let before = try Data(contentsOf: dbPath)
        TrashRetention.sweep(cfg: cfg, days: 30)
        check(exists(trashRoot.appendingPathComponent("reused")),
              "a finalized name now owned by a recovering session is kept")
        check(exists(trashRoot.appendingPathComponent("2026-01-10")),
              "a date folder a live session owns is kept")
        check(try Data(contentsOf: dbPath) == before, "the read-only sweep does not write the database")
    }
}
