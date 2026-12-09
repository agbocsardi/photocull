import Foundation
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
            check(false, "a recovering session cannot be finalized")
        } catch let error as CullBackendError {
            if case .locked = error { check(true, "recovering is 409") }
            else { check(false, "recovering is 409 (got \(error))") }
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
}
